import Foundation
import Testing
@testable import MsgKit

struct EmlReaderTests {
    static let crlf = "\r\n"

    static func eml(_ lines: [String]) -> Data { Data(lines.joined(separator: crlf).utf8) }

    static let sample = eml([
        "Received: from mx.example.com by mail.example.org; Tue, 3 Dec 2026 09:27:00 +0000",
        "From: =?UTF-8?B?Sm9zw6k=?= Garc\u{ED}a <jose@example.com>",
        "Sender: Assistant <pa@example.com>",
        "To: \"Smith, Jane\" <jane@example.org>, bob@example.org",
        "Cc: Carol <carol@example.net>",
        "Subject: =?UTF-8?Q?R=C3=A9union?= on site",
        "Date: Tue, 3 Dec 2026 09:26:00 +0000",
        "Message-ID: <m1@example.com>",
        "In-Reply-To: <m0@example.com>",
        "Importance: high",
        "Keywords: Travel, Follow up",
        "MIME-Version: 1.0",
        "Content-Type: multipart/mixed; boundary=\"outer\"",
        "",
        "--outer",
        "Content-Type: multipart/related; boundary=\"rel\"",
        "",
        "--rel",
        "Content-Type: multipart/alternative; boundary=\"alt\"",
        "",
        "--alt",
        "Content-Type: text/plain; charset=utf-8",
        "Content-Transfer-Encoding: quoted-printable",
        "",
        "Caf=C3=A9 plan attached.",
        "--alt",
        "Content-Type: text/html; charset=utf-8",
        "",
        "<p>Caf\u{E9} plan <img src=\"cid:logo@x\"></p>",
        "--alt--",
        "--rel",
        "Content-Type: image/png",
        "Content-ID: <logo@x>",
        "Content-Transfer-Encoding: base64",
        "",
        "iVBORw==",
        "--rel--",
        "--outer",
        "Content-Type: application/pdf; name=\"x.pdf\"",
        "Content-Disposition: attachment; filename*=UTF-8''Witness%20statement%20%E2%80%93%20draft.pdf",
        "Content-Transfer-Encoding: base64",
        "",
        Data("%PDF".utf8).base64EncodedString(),
        "--outer",
        "Content-Type: message/rfc822",
        "",
        "From: old@example.com",
        "Subject: Earlier",
        "",
        "Earlier body",
        "--outer",
        "Content-Type: application/ms-tnef; name=\"winmail.dat\"",
        "Content-Transfer-Encoding: base64",
        "",
        TnefTests.winmail().base64EncodedString(options: .lineLength76Characters),
        "--outer--",
        "",
    ])

    @Test func readsAnEml() throws {
        let message = try EmlReader.read(Self.sample)
        #expect(message.subject == "Réunion on site")
        #expect(message.sender?.formatted == "Assistant <pa@example.com>")
        #expect(message.sentRepresenting?.formatted == "José García <jose@example.com>")
        #expect(message.recipients.map(\.address.formatted)
            == ["Smith, Jane <jane@example.org>", "bob@example.org", "Carol <carol@example.net>"])
        #expect(message.recipients.map(\.kind) == [.to, .to, .cc])
        #expect(message.sentDate == Date(timeIntervalSince1970: 1_796_289_960))
        #expect(message.receivedDate == Date(timeIntervalSince1970: 1_796_290_020))
        #expect(message.messageID == "<m1@example.com>")
        #expect(message.inReplyTo == "<m0@example.com>")
        #expect(message.importance == 2)
        #expect(message.categories == ["Travel", "Follow up"])
        #expect(message.body == "Café plan attached.")
        #expect(message.html == "<p>Café plan <img src=\"cid:logo@x\"></p>")

        #expect(message.attachments.map(\.fileName)
            == [nil, "Witness statement – draft.pdf", "Earlier", "winmail.dat"])
        #expect(message.attachments[0].isInline)
        #expect(message.attachments[0].contentID == "logo@x")
        #expect(message.visibleAttachments.count == 3)
        #expect(message.attachments[1].data == Data("%PDF".utf8))
        #expect(message.attachments[2].message?.body == "Earlier body")
        // A winmail.dat in an .eml, read as any other.
        #expect(message.attachments[3].tnef?.attachments.first?.fileName == "Defects schedule.xlsx")

        let shown = try #require(message.htmlBodyWithInlineImages())
        #expect(shown.contains("src=\"data:image/png;base64,iVBORw==\""))
    }

    @Test func readsEmlxAndDispatchesByContent() throws {
        let message = Data("Subject: hi\r\n\r\nbody".utf8)
        let emlx = Data("\(message.count)\n".utf8) + message + Data("<?xml version=\"1.0\"?><plist/>".utf8)
        #expect(try EmlReader.read(EmlReader.emlxPayload(emlx)).body == "body")
        #expect(try MailReader.read(emlx).body == "body")
        #expect(try MailReader.read(TnefTests.winmail()).subject == "Defects list")
        #expect(try MailReader.read(MsgFixture.msg([.unicode(PropID.subject, "M")])).subject == "M")
        #expect(throws: MsgError.self) { try EmlReader.read(Data("\r\n\r\njust text".utf8)) }
    }

    /// Round trip: a .msg exported and read back as an .eml keeps what matters.
    @Test func exportReadsBack() throws {
        let data = MsgFixture.msg([
            .unicode(PropID.subject, "Réunion"), .unicode(PropID.senderName, "Jane"),
            .unicode(PropID.senderSMTPAddress, "jane@example.com"), .unicode(PropID.body, "Hello"),
            .binary(PropID.html, Data("<p>Hello</p>".utf8)),
        ], extra: [
            MsgFixture.recipient(0, [.int32(PropID.recipientType, 2), .unicode(PropID.displayName, "Bob"),
                                     .unicode(PropID.smtpAddress, "bob@example.org")]),
            MsgFixture.attachment(0, [.unicode(PropID.attachLongFilename, "notes – v2.txt"),
                                      .binary(PropID.attachData, Data("notes".utf8))]),
        ])
        let back = try EmlReader.read(try MsgReader.read(data).emlData())
        #expect(back.subject == "Réunion")
        #expect(back.sender?.formatted == "Jane <jane@example.com>")
        #expect(back.recipients.map(\.kind) == [.cc])
        #expect(back.body == "Hello")
        #expect(back.html == "<p>Hello</p>")
        #expect(back.attachments.first?.fileName == "notes – v2.txt")
        #expect(back.attachments.first?.data == Data("notes".utf8))
    }
}

struct NamedPropertyTests {
    static let start = Date(timeIntervalSince1970: 1_796_000_000)

    @Test func readsAMeeting() throws {
        let names = MsgFixture.names([
            (MsgPropertySet.appointment, .id(0x820D)), (MsgPropertySet.appointment, .id(0x820E)),
            (MsgPropertySet.appointment, .id(0x8208)), (MsgPropertySet.appointment, .id(0x8215)),
            (MsgPropertySet.appointment, .id(0x8217)), (MsgPropertySet.publicStrings, .string("Keywords")),
            ("{11111111-2222-3333-4444-555555555555}", .string("Custom")),
        ])
        let message = try MsgReader.read(MsgFixture.msg([
            .unicode(PropID.messageClass, "IPM.Schedule.Meeting.Request"),
            .time(0x8000, Self.start), .time(0x8001, Self.start.addingTimeInterval(3600)),
            .unicode(0x8002, "Court 5, Rolls Building"), .bool(0x8003, false), .int32(0x8004, 1),
            .strings(0x8005, ["Hearing", "Urgent"]), .unicode(0x8006, "x"),
        ], extra: [names]))
        let appointment = try #require(message.appointment)
        #expect(appointment.start == Self.start)
        #expect(appointment.end == Self.start.addingTimeInterval(3600))
        #expect(appointment.location == "Court 5, Rolls Building")
        #expect(appointment.isMeeting)
        #expect(!appointment.isAllDay)
        #expect(message.categories == ["Hearing", "Urgent"])
        #expect(message.namedProperties[MsgNamedProperty(set: "{11111111-2222-3333-4444-555555555555}", name: "Custom")]
            == .string("x"))
        #expect(message.task == nil && message.contact == nil)
    }

    @Test func readsATaskAndAContact() throws {
        let names = MsgFixture.names([
            (MsgPropertySet.task, .id(0x8105)), (MsgPropertySet.task, .id(0x8101)), (MsgPropertySet.task, .id(0x8102)),
        ])
        let task = try MsgReader.read(MsgFixture.msg([
            .unicode(PropID.messageClass, "IPM.Task"), .time(0x8000, Self.start), .int32(0x8001, 1),
            .double(0x8002, 0.5),
        ], extra: [names]))
        #expect(task.task?.due == Self.start)
        #expect(task.task?.status == 1)
        #expect(task.task?.percentComplete == 0.5)

        let contactNames = MsgFixture.names([
            (MsgPropertySet.address, .id(0x8080)), (MsgPropertySet.address, .id(0x8082)),
            (MsgPropertySet.address, .id(0x8083)), (MsgPropertySet.address, .id(0x801B)),
        ])
        let contact = try MsgReader.read(MsgFixture.msg([
            .unicode(PropID.messageClass, "IPM.Contact"), .unicode(PropID.displayName, "Jane Smith"),
            .unicode(PropID.givenName, "Jane"), .unicode(PropID.surname, "Smith"),
            .unicode(PropID.companyName, "Smith & Co"), .unicode(PropID.mobilePhone, "07700 900000"),
            .unicode(0x8000, "Jane Smith (jane@example.com)"), .unicode(0x8001, "SMTP"),
            .unicode(0x8002, "jane@example.com"), .unicode(0x8003, "1 Fleet Street\r\nLondon"),
        ], extra: [contactNames])).contact
        #expect(contact?.givenName == "Jane")
        #expect(contact?.company == "Smith & Co")
        #expect(contact?.emails.map(\.email) == ["jane@example.com"])
        #expect(contact?.phones.map(\.number) == ["07700 900000"])
        #expect(contact?.businessAddress == "1 Fleet Street\r\nLondon")
    }

    /// Attached items use their file's map of names.
    @Test func attachedItemsShareTheNames() throws {
        let names = MsgFixture.names([(MsgPropertySet.appointment, .id(0x8208))])
        let message = try MsgReader.read(MsgFixture.msg([], extra: [
            MsgFixture.embedded(0, [], message: [.unicode(PropID.messageClass, "IPM.Appointment"),
                                                 .unicode(0x8000, "Meeting room")]),
            names,
        ]))
        #expect(message.attachments.first?.message?.appointment?.location == "Meeting room")
    }

    @Test func tnefNamedProperties() throws {
        var list = TnefFixture.le32(2)
        // PidLidLocation, by number, in the appointment set.
        list += Data([0x1F, 0x00, 0x00, 0x80]) + MsgFixture.guidData(MsgPropertySet.appointment)
        list += TnefFixture.le32(0) + TnefFixture.le32(0x8208)
        let location = Prop.utf16z("Meeting room")
        list += TnefFixture.le32(1) + TnefFixture.le32(UInt32(location.count)) + location
        list += Data(count: (4 - location.count % 4) % 4)
        // Keywords, by name, multi-valued.
        list += Data([0x1F, 0x10, 0x01, 0x80]) + MsgFixture.guidData(MsgPropertySet.publicStrings)
        let name = Prop.utf16z("Keywords")
        list += TnefFixture.le32(1) + TnefFixture.le32(UInt32(name.count)) + name + Data(count: (4 - name.count % 4) % 4)
        list += TnefFixture.le32(2)
        for value in ["A", "B"] {
            let bytes = Prop.utf16z(value)
            list += TnefFixture.le32(UInt32(bytes.count)) + bytes + Data(count: (4 - bytes.count % 4) % 4)
        }
        let message = try TnefReader.read(TnefFixture.stream([
            TnefFixture.attribute(level: 1, id: 0x8008, type: 0x0007, Data("IPM.Appointment\0".utf8)),
            TnefFixture.attribute(level: 1, id: 0x9003, list),
        ]))
        #expect(message.appointment?.location == "Meeting room")
        #expect(message.categories == ["A", "B"])
    }
}

struct RTFToHTMLTests {
    @Test func convertsFormatting() throws {
        let rtf = #"""
            {\rtf1\ansi\ansicpg1252\deff0{\fonttbl{\f0 Calibri;}}{\colortbl ;\red255\green0\blue0;}
            \pard\qc\b Title\b0\par
            \pard Plain, \i italic\i0 , \ul under\ulnone , \cf1 red\cf0  & <done>.\par
            \par
            See {\field{\*\fldinst{HYPERLINK "https://example.com/a?b=1&c=2"}}{\fldrslt{\ul link}}} and
            {\field{\*\fldinst HYPERLINK "javascript:alert(1)"}{\fldrslt bad}}.\par
            \trowd\cellx1000\cellx2000\pard\intbl A\cell B\cell\row
            \pard After\line next\par}
            """#
        let html = try #require(RTF.html(Data(rtf.utf8)))
        #expect(html.contains("<p style=\"text-align:center\"><b>Title</b></p>"))
        #expect(html.contains("<p>Plain, <i>italic</i>, <u>under</u>, <span style=\"color:#ff0000\">red</span> &amp; &lt;done&gt;.</p>"))
        #expect(html.contains("<p><br></p>"))
        #expect(html.contains("<a href=\"https://example.com/a?b=1&amp;c=2\"><u>link</u></a>"))
        #expect(!html.contains("javascript"))
        #expect(html.contains("bad"))
        #expect(html.contains("<table border=\"1\" cellspacing=\"0\" cellpadding=\"4\"><tr><td>A</td><td>B</td></tr></table>"))
        #expect(html.contains("<p>After<br>next</p>"))
    }

    @Test func wrappedHTMLWins() throws {
        let rtf = #"{\rtf1\ansi\fromhtml1 {\*\htmltag <p>}hi{\*\htmltag </p>}}"#
        #expect(RTF.html(Data(rtf.utf8)) == "<p>hi</p>")
    }

    /// A plain RTF body becomes the message's HTML; its text stays its text.
    @Test func messageWithOnlyRTF() throws {
        let rtf = Data(#"{\rtf1\ansi \b Bold\b0  words\par}"#.utf8)
        let mela = Data(UInt32(rtf.count + 12).littleEndianBytes + UInt32(rtf.count).littleEndianBytes
                        + Array("MELA".utf8) + [0, 0, 0, 0]) + rtf
        let message = try MsgReader.read(MsgFixture.msg([.binary(PropID.compressedRTF, mela)]))
        #expect(message.htmlBody?.contains("<b>Bold</b> words") == true)
        #expect(message.textBody == "Bold words")
    }
}
