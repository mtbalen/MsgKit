import Foundation
import Testing
@testable import MsgKit

struct CompoundFileTests {
    @Test func readsStreamsByPathBothMiniAndBig() throws {
        let small = Data("small".utf8), big = Data((0..<10_000).map { UInt8($0 % 251) })
        let data = CFBWriter.write([
            .stream("a", small),
            .storage("folder", [.stream("big", big), .storage("inner", [.stream("x", Data([1, 2, 3]))])],
                     classID: Array(0..<16)),
        ])
        let file = try CompoundFile(data: data)
        #expect(file.stream(at: "a") == small)
        #expect(file.stream(at: "FOLDER/big") == big)
        #expect(file.stream(at: "folder/inner/x") == Data([1, 2, 3]))
        #expect(file.stream(at: "folder") == nil)
        #expect(file.stream(at: "nothing") == nil)
        #expect(file.children(of: file.root).map(\.name) == ["a", "folder"])
        #expect(file.entry(at: "folder")?.classID == "{03020100-0504-0706-0809-0A0B0C0D0E0F}")
    }

    @Test func refusesWhatIsntOne() {
        #expect(throws: MsgError.self) { try CompoundFile(data: Data("not a compound file".utf8)) }
        #expect(throws: MsgError.self) { try CompoundFile(data: Data(count: 600)) }
        #expect(throws: MsgError.self) { try MsgReader.read(CFBWriter.write([.stream("WordDocument", Data([1]))])) }
    }
}

struct MsgReaderTests {
    static let sent = Date(timeIntervalSince1970: 1_796_000_000)

    @Test func readsAMessage() throws {
        let headers = """
            Received: from mx.example.com
            From: "Smith, Jane" <jane@example.com>
            To: Bob Jones <bob@example.org>, "Carol, Q" <carol@example.net>
            Message-ID: <abc@example.com>
            Date: Tue, 3 Dec 2026 09:26:00 +0000
            """
        let data = MsgFixture.msg([
            .unicode(PropID.messageClass, "IPM.Note"),
            .unicode(PropID.subject, "RE: Delay to completion"),
            .unicode(PropID.conversationTopic, "Delay to completion"),
            .unicode(PropID.senderName, "Smith, Jane"),
            .unicode(PropID.senderAddressType, "EX"),
            .unicode(PropID.senderEmail, "/O=EXCHANGELABS/OU=EXCHANGE ADMINISTRATIVE GROUP/CN=RECIPIENTS/CN=JSMITH"),
            .unicode(PropID.transportHeaders, headers),
            .time(PropID.submitTime, Self.sent),
            .time(PropID.deliveryTime, Self.sent.addingTimeInterval(60)),
            .int32(PropID.importance, 2),
            .unicode(PropID.body, "The programme slipped.\r\n"),
            .binary(PropID.html, Data("<p>The programme slipp\u{E9}d.</p>".utf8)),
            .int32(PropID.internetCodepage, 65001),
        ], extra: [
            MsgFixture.recipient(0, [.int32(PropID.recipientType, 1), .unicode(PropID.displayName, "Bob Jones"),
                                     .unicode(PropID.addressType, "EX"), .unicode(PropID.emailAddress, "/O=X/CN=BOB")]),
            MsgFixture.recipient(1, [.int32(PropID.recipientType, 1), .unicode(PropID.displayName, "Carol, Q"),
                                     .unicode(PropID.addressType, "SMTP"),
                                     .unicode(PropID.emailAddress, "carol@example.net")]),
            MsgFixture.recipient(2, [.int32(PropID.recipientType, 2), .unicode(PropID.displayName, "Dan"),
                                     .unicode(PropID.addressType, "EX"), .unicode(PropID.emailAddress, "/O=X/CN=DAN"),
                                     .unicode(PropID.smtpAddress, "dan@example.org")]),
            MsgFixture.recipient(3, [.int32(PropID.recipientType, 3), .unicode(PropID.displayName, "Eve"),
                                     .unicode(PropID.addressType, "EX"), .unicode(PropID.emailAddress, "/O=X/CN=EVE")]),
        ])
        let message = try MsgReader.read(data)
        #expect(message.messageClass == "IPM.Note")
        #expect(message.subject == "RE: Delay to completion")
        #expect(message.conversationTopic == "Delay to completion")
        // An Exchange sender, its SMTP address found in the From header by name.
        #expect(message.sender == MsgAddress(name: "Smith, Jane", email: "jane@example.com", addressType: "EX",
                                             rawAddress: "/O=EXCHANGELABS/OU=EXCHANGE ADMINISTRATIVE GROUP/CN=RECIPIENTS/CN=JSMITH"))
        #expect(message.recipients.map(\.kind) == [.to, .to, .cc, .bcc])
        #expect(message.recipients.map(\.address.email) == ["bob@example.org", "carol@example.net", "dan@example.org", nil])
        #expect(message.sentDate == Self.sent)
        #expect(message.receivedDate == Self.sent.addingTimeInterval(60))
        #expect(message.importance == 2)
        #expect(message.messageID == "<abc@example.com>")
        #expect(message.headers.first?.name == "Received")
        #expect(message.body == "The programme slipped.\r\n")
        #expect(message.html == "<p>The programme slipp\u{E9}d.</p>")
    }

    @Test func dateFromHeadersWhenNoSubmitTime() throws {
        let message = try MsgReader.read(MsgFixture.msg([
            .unicode(PropID.transportHeaders, "Date: Tue, 3 Dec 2026 09:26:00 +0100 (CET)\r\n"),
        ]))
        #expect(message.sentDate == Date(timeIntervalSince1970: 1_796_286_360))
    }

    @Test func eightBitStringsInTheMessageCodepage() throws {
        let message = try MsgReader.read(MsgFixture.msg([
            .int32(PropID.messageCodepage, 1251),
            .string8(PropID.subject, Data([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2])),   // "Привет" in Windows-1251
        ]))
        #expect(message.subject == "Привет")
    }

    @Test func readsAttachments() throws {
        let pdf = Data("%PDF-1.7 ...".utf8) + Data(count: 5000)
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let data = MsgFixture.msg([.unicode(PropID.subject, "Outer"),
                                   .binary(PropID.html, Data("<img src=\"cid:logo@1\">".utf8))], extra: [
            MsgFixture.attachment(0, [.int32(PropID.attachMethod, 1), .unicode(PropID.attachLongFilename, "Claim.pdf"),
                                      .unicode(PropID.attachFilename, "CLAIM~1.PDF"),
                                      .unicode(PropID.attachMimeTag, "application/pdf"), .binary(PropID.attachData, pdf)]),
            MsgFixture.attachment(1, [.int32(PropID.attachMethod, 1), .unicode(PropID.attachLongFilename, "logo.png"),
                                      .unicode(PropID.attachContentID, "<logo@1>"), .bool(PropID.attachmentHidden, true),
                                      .binary(PropID.attachData, png)]),
            MsgFixture.embedded(2, [.unicode(PropID.displayName, "Forwarded")], message: [
                .unicode(PropID.subject, "Inner"), .unicode(PropID.body, "inner body"),
            ], extra: [
                MsgFixture.attachment(0, [.unicode(PropID.attachLongFilename, "deep.txt"),
                                          .binary(PropID.attachData, Data("deep".utf8))]),
            ]),
            MsgFixture.attachment(3, [.int32(PropID.attachMethod, 2), .unicode(PropID.attachLongFilename, "link.docx")]),
        ])
        let message = try MsgReader.read(data)
        #expect(message.attachments.map(\.fileName) == ["Claim.pdf", "logo.png", "Forwarded", "link.docx"])
        #expect(message.attachments[0].data == pdf)
        #expect(message.attachments[0].mimeType == "application/pdf")
        #expect(message.attachments[1].contentID == "logo@1")
        #expect(message.attachments[1].isInline)
        let inner = try #require(message.attachments[2].message)
        #expect(inner.subject == "Inner")
        #expect(inner.body == "inner body")
        #expect(inner.attachments.first?.data == Data("deep".utf8))
        if case .none = message.attachments[3].content {} else { Issue.record("a link has no bytes") }
        #expect(message.visibleAttachments.count == 3)
    }

    @Test func readsAnOLEPackagedFile() throws {
        var native = Data()
        native += TnefFixture.le32(0) + Data([2, 0]) + Data("report.xlsx\0".utf8) + Data("C:\\Temp\\report.xlsx\0".utf8)
        native += TnefFixture.le32(0x0003_0000) + TnefFixture.le32(5) + Data("C:\\x\0".utf8)
        native += TnefFixture.le32(4) + Data("PK\u{3}\u{4}".utf8)
        let data = MsgFixture.msg([], extra: [
            MsgFixture.attachment(0, [.int32(PropID.attachMethod, 6), .unicode(PropID.displayName, "Package")], extra: [
                .storage("__substg1.0_3701000D", [.stream("\u{1}Ole10Native", native), .stream("\u{1}CompObj", Data([0]))],
                         classID: Self.packagerClassID),
            ]),
        ])
        let message = try MsgReader.read(data)
        guard case .ole(let object) = message.attachments.first?.content else { Issue.record("not OLE"); return }
        #expect(object.classID == "{0003000C-0000-0000-C000-000000000046}")
        #expect(object.file?.name == "report.xlsx")
        #expect(object.file?.data == Data("PK\u{3}\u{4}".utf8))
        // Exported, the packaged file is what's attached.
        let eml = String(decoding: message.emlData(), as: UTF8.self)
        #expect(eml.contains("filename=\"report.xlsx\""))
    }

    static let packagerClassID: [UInt8] = [0x0C, 0x00, 0x03, 0x00, 0, 0, 0, 0, 0xC0, 0, 0, 0, 0, 0, 0, 0x46]

    /// A real Outlook message from the MSGReader project (MIT License, see THIRD_PARTY_NOTICES.md).
    @Test func readsSampleMessage() throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/EmailWithAttachments", withExtension: "msg"))
        let message = try MsgReader.read(url)
        #expect(message.subject == "This is the subject")
        #expect(message.sender?.formatted == "Kees <peterpan@neverland.com>")
        #expect(message.recipients.map(\.address.email) == ["crocodile@neverland.com", "tinkerbel@neverland.com",
                                                                 "wendy@neverland.com"])
        #expect(message.recipients.map(\.kind) == [.to, .cc, .bcc])
        #expect(message.textBody?.contains("Hello Neverland text") == true)
        #expect(message.attachments.map(\.fileName) == ["peterpan.jpg", "tinkerbell.jpg"])
        #expect(message.attachments.allSatisfy { $0.data?.prefix(2) == Data([0xFF, 0xD8]) })   // JPEGs
        #expect(message.sentDate != nil)
    }
}

struct RTFTests {
    /// The example in MS-OXRTFCP section 3.1.3.1 ("hello world").
    @Test func decompresses() throws {
        let bytes: [UInt8] = [0x2D, 0x00, 0x00, 0x00, 0x2B, 0x00, 0x00, 0x00, 0x4C, 0x5A, 0x46, 0x75, 0xF1, 0xC5, 0xC7,
                              0xA7, 0x03, 0x00, 0x0A, 0x00, 0x72, 0x63, 0x70, 0x67, 0x31, 0x32, 0x35, 0x42, 0x32, 0x0A,
                              0xF3, 0x20, 0x68, 0x65, 0x6C, 0x09, 0x00, 0x20, 0x62, 0x77, 0x05, 0xB0, 0x6C, 0x64, 0x7D,
                              0x0A, 0x80, 0x0F, 0xA0]
        let out = try #require(RTF.decompress(Data(bytes)))
        #expect(String(decoding: out, as: UTF8.self) == "{\\rtf1\\ansi\\ansicpg1252\\pard hello world}\r\n")
        #expect(RTF.text(out) == "hello world")
        #expect(RTF.encapsulatedHTML(out) == nil)
    }

    @Test func takesOutWrappedHTML() throws {
        let rtf = #"""
            {\rtf1\ansi\ansicpg1252\fromhtml1 \deff0{\fonttbl{\f0\fswiss Arial;}}
            {\*\htmltag19 <html>}{\*\htmltag34 <head>}{\*\htmltag41 </head>}
            {\*\htmltag50 <body>}\htmlrtf {\htmlrtf0
            {\*\htmltag64 <p>}\htmlrtf {\htmlrtf0 Caf\'e9 \u8216?quoted\u8217?\htmlrtf\par\htmlrtf0
            {\*\htmltag72 </p>}{\*\htmltag84 &nbsp;}\htmlrtf }\htmlrtf0
            {\*\htmltag58 </body>}{\*\htmltag27 </html>}}
            """#
        let html = try #require(RTF.encapsulatedHTML(Data(rtf.utf8)))
        #expect(html == "<html><head></head><body><p>Café ‘quoted’</p>&nbsp;</body></html>")
    }

    @Test func plainText() throws {
        let rtf = #"{\rtf1\ansi{\fonttbl{\f0 Times;}}{\colortbl;\red0\green0\blue0;}{\*\generator x;}Line one\par Line \b two\b0\tab end\par {\pict 0102}}"#
        #expect(RTF.text(Data(rtf.utf8)) == "Line one\nLine two\tend")
    }

    @Test func htmlToText() {
        #expect(HTMLText.text("<html><style>p{}</style><p>One &amp; two</p><div>three&nbsp;&#8217;s</div></html>")
            == "One & two\nthree ’s")
    }
}

struct TnefTests {
    static func winmail() -> Data {
        let messageProps = TnefFixture.list([
            .unicode(PropID.subject, "Defects list"),
            .unicode(PropID.senderName, "Jane"), .unicode(PropID.senderSMTPAddress, "jane@example.com"),
            .binary(PropID.html, Data("<p>See attached</p>".utf8)),
        ])
        let attachmentProps = TnefFixture.list([
            .unicode(PropID.attachLongFilename, "Defects schedule.xlsx"), .int32(PropID.attachMethod, 1),
        ])
        let inner = TnefFixture.stream([
            TnefFixture.attribute(level: 1, id: 0x8004, type: 0x0001, Data("Inner\0".utf8)),
        ])
        let embeddedProps = TnefFixture.list([
            .int32(PropID.attachMethod, 5),
        ]) // plus the object, added by hand below
        var embedded = embeddedProps
        // One more property: PR_ATTACH_DATA_OBJ, IID_IMessage then the inner stream.
        embedded.replaceSubrange(0..<4, with: TnefFixture.le32(2))
        let object = Data(count: 16) + inner
        embedded += Data([0x0D, 0x00, 0x01, 0x37]) + TnefFixture.le32(1) + TnefFixture.le32(UInt32(object.count)) + object
        embedded += Data(count: (4 - object.count % 4) % 4)
        let recipients = TnefFixture.le32(1) + TnefFixture.list([
            .int32(PropID.recipientType, 1), .unicode(PropID.displayName, "Bob"),
            .unicode(PropID.addressType, "SMTP"), .unicode(PropID.emailAddress, "bob@example.org"),
        ])
        return TnefFixture.stream([
            TnefFixture.attribute(level: 1, id: 0x9006, Data([1, 0, 0, 0])),
            TnefFixture.attribute(level: 1, id: 0x8008, type: 0x0007, Data("IPM.Microsoft Mail.Note\0".utf8)),
            TnefFixture.attribute(level: 1, id: 0x9003, messageProps),
            TnefFixture.attribute(level: 1, id: 0x9004, recipients),
            TnefFixture.attribute(level: 2, id: 0x9002, Data(count: 14)),
            TnefFixture.attribute(level: 2, id: 0x8010, type: 0x0001, Data("DEFECT~1.XLS\0".utf8)),
            TnefFixture.attribute(level: 2, id: 0x800F, Data("PK".utf8)),
            TnefFixture.attribute(level: 2, id: 0x9005, attachmentProps),
            TnefFixture.attribute(level: 2, id: 0x9002, Data(count: 14)),
            TnefFixture.attribute(level: 2, id: 0x9005, embedded),
        ])
    }

    @Test func readsWinmail() throws {
        let message = try TnefReader.read(Self.winmail())
        #expect(message.subject == "Defects list")
        #expect(message.sender?.formatted == "Jane <jane@example.com>")
        #expect(message.recipients.map(\.address.formatted) == ["Bob <bob@example.org>"])
        #expect(message.html == "<p>See attached</p>")
        #expect(message.textBody == "See attached")
        #expect(message.messageClass == "IPM.Microsoft Mail.Note")
        #expect(message.attachments.first?.fileName == "Defects schedule.xlsx")
        #expect(message.attachments.first?.data == Data("PK".utf8))
        #expect(message.attachments.last?.message?.subject == "Inner")
    }

    @Test func foundInsideAMsg() throws {
        let data = MsgFixture.msg([.unicode(PropID.subject, "Outer")], extra: [
            MsgFixture.attachment(0, [.unicode(PropID.attachLongFilename, "winmail.dat"),
                                      .unicode(PropID.attachMimeTag, "application/ms-tnef"),
                                      .binary(PropID.attachData, Self.winmail())]),
        ])
        let message = try MsgReader.read(data)
        #expect(message.attachments.first?.isTNEF == true)
        #expect(message.attachments.first?.tnef?.attachments.first?.fileName == "Defects schedule.xlsx")
    }

    @Test func refusesWhatIsntOne() {
        #expect(throws: MsgError.self) { try TnefReader.read(Data("hello".utf8)) }
    }
}

struct EMLTests {
    @Test func exportsAsMIME() throws {
        let data = MsgFixture.msg([
            .unicode(PropID.subject, "Réunion"),
            .unicode(PropID.senderName, "Jane \"JJ\" Smith"), .unicode(PropID.senderSMTPAddress, "jane@example.com"),
            .time(PropID.submitTime, MsgReaderTests.sent),
            .unicode(PropID.body, "Hello"),
            .binary(PropID.html, Data("<p>Hello <img src=\"cid:a@b\"></p>".utf8)),
        ], extra: [
            MsgFixture.recipient(0, [.int32(PropID.recipientType, 1), .unicode(PropID.displayName, "Bob"),
                                     .unicode(PropID.smtpAddress, "bob@example.org")]),
            MsgFixture.attachment(0, [.unicode(PropID.attachLongFilename, "a.png"), .unicode(PropID.attachContentID, "a@b"),
                                      .bool(PropID.attachmentHidden, true), .binary(PropID.attachData, Data([1, 2]))]),
            MsgFixture.attachment(1, [.unicode(PropID.attachLongFilename, "notes.txt"),
                                      .binary(PropID.attachData, Data("notes".utf8))]),
            MsgFixture.embedded(2, [], message: [.unicode(PropID.subject, "Earlier"), .unicode(PropID.body, "before")]),
        ])
        let eml = String(decoding: try MsgReader.read(data).emlData(), as: UTF8.self)
        #expect(eml.contains("From: \"Jane \\\"JJ\\\" Smith\" <jane@example.com>\r\n"))
        #expect(eml.contains("To: \"Bob\" <bob@example.org>\r\n"))
        #expect(eml.contains("Subject: =?UTF-8?B?\(Data("Réunion".utf8).base64EncodedString())?=\r\n"))
        #expect(eml.contains("Content-Type: multipart/mixed"))
        #expect(eml.contains("Content-Type: multipart/related"))
        #expect(eml.contains("Content-Type: multipart/alternative"))
        #expect(eml.contains("Content-ID: <a@b>"))
        #expect(eml.contains("filename=\"notes.txt\""))
        #expect(eml.contains("Content-Type: message/rfc822"))
        #expect(eml.contains("Subject: Earlier"))
        #expect(eml.contains(Data("notes".utf8).base64EncodedString()))
    }
}

struct HeaderTests {
    @Test func addresses() {
        let list = Headers.addresses("\"Smith, Jane\" <jane@x.com>, bob@y.org; team: c@z.net, =?UTF-8?B?Sm9zw6k=?= <j@w.es>;")
        #expect(list.map(\.email) == ["jane@x.com", "bob@y.org", "c@z.net", "j@w.es"])
        #expect(list.map(\.name) == ["Smith, Jane", "", "", "José"])
    }

    @Test func unfolds() {
        let headers = Headers.parse("Subject: one\r\n two\r\nX: y\r\n\r\nbody: no")
        #expect(headers.map(\.name) == ["Subject", "X"])
        #expect(headers[0].value == "one two")
    }
}
