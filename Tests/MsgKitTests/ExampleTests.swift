import Foundation
import Testing
@testable import MsgKit

/// `docs/Example.msg`, the file the README offers to try: a meeting request with an inline image, a file, a forwarded
/// email and a `winmail.dat`, made by the tests' own writer. The file in `docs` must be what this makes, so the two
/// can't drift apart; `MSGKIT_WRITE_EXAMPLE=1 swift test --filter ExampleTests` writes it again.
@Suite(.serialized) struct ExampleTests {
    static let start = Date(timeIntervalSince1970: 1_796_029_200)   // 2026-11-30 09:00 UTC
    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../docs/Example.msg").standardizedFileURL

    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    static func example() -> Data {
        let names = MsgFixture.names([
            (MsgPropertySet.appointment, .id(0x820D)), (MsgPropertySet.appointment, .id(0x820E)),
            (MsgPropertySet.appointment, .id(0x8208)), (MsgPropertySet.appointment, .id(0x8215)),
            (MsgPropertySet.appointment, .id(0x8217)), (MsgPropertySet.publicStrings, .string("Keywords")),
        ])
        let html = """
            <html><body><p>Dear all,</p><p>Please join the case management conference. The agenda is attached, \
            with the earlier correspondence and the defects list.</p><p><img src="cid:crest@example"></p>\
            <p>Jane</p></body></html>
            """
        return MsgFixture.msg([
            .unicode(PropID.messageClass, "IPM.Schedule.Meeting.Request"),
            .unicode(PropID.subject, "Case management conference"),
            .unicode(PropID.senderName, "Jane Example"), .unicode(PropID.senderSMTPAddress, "jane@example.com"),
            .unicode(PropID.internetMessageID, "<cmc-2026@example.com>"),
            .time(PropID.submitTime, start.addingTimeInterval(-7 * 86_400)),
            .unicode(PropID.body, "Dear all,\n\nPlease join the case management conference. The agenda is attached, "
                + "with the earlier correspondence and the defects list.\n\nJane"),
            .binary(PropID.html, Data(html.utf8)),
            .time(0x8000, start), .time(0x8001, start.addingTimeInterval(2 * 3600)),
            .unicode(0x8002, "Court 5, Rolls Building"), .bool(0x8003, false), .int32(0x8004, 1),
            .strings(0x8005, ["Hearing"]),
        ], extra: [
            names,
            MsgFixture.recipient(0, [.int32(PropID.recipientType, 1), .unicode(PropID.displayName, "Bob Example"),
                                     .unicode(PropID.addressType, "SMTP"), .unicode(PropID.emailAddress, "bob@example.org")]),
            MsgFixture.recipient(1, [.int32(PropID.recipientType, 2), .unicode(PropID.displayName, "Carol Example"),
                                     .unicode(PropID.addressType, "SMTP"),
                                     .unicode(PropID.emailAddress, "carol@example.org")]),
            MsgFixture.attachment(0, [.int32(PropID.attachMethod, 1), .unicode(PropID.attachLongFilename, "crest.png"),
                                      .unicode(PropID.attachMimeTag, "image/png"),
                                      .unicode(PropID.attachContentID, "<crest@example>"),
                                      .bool(PropID.attachmentHidden, true), .binary(PropID.attachData, png)]),
            MsgFixture.attachment(1, [.int32(PropID.attachMethod, 1), .unicode(PropID.attachLongFilename, "Agenda.txt"),
                                      .unicode(PropID.attachMimeTag, "text/plain"),
                                      .binary(PropID.attachData, Data("1. Directions\n2. Experts\n3. Trial date\n".utf8))]),
            MsgFixture.embedded(2, [.unicode(PropID.displayName, "Re: Directions")], message: [
                .unicode(PropID.subject, "Re: Directions"),
                .unicode(PropID.senderName, "Bob Example"), .unicode(PropID.senderSMTPAddress, "bob@example.org"),
                .unicode(PropID.body, "Agreed, subject to the experts' availability."),
            ]),
            MsgFixture.attachment(3, [.int32(PropID.attachMethod, 1), .unicode(PropID.attachLongFilename, "winmail.dat"),
                                      .unicode(PropID.attachMimeTag, "application/ms-tnef"),
                                      .binary(PropID.attachData, TnefTests.winmail())]),
        ])
    }

    @Test func theExampleInDocsIsWhatTheTestsMake() throws {
        let made = Self.example()
        if ProcessInfo.processInfo.environment["MSGKIT_WRITE_EXAMPLE"] == "1" { try made.write(to: Self.url) }
        #expect(try Data(contentsOf: Self.url) == made)
    }

    @Test func theExampleReadsAsTheReadmeSays() throws {
        let message = try MailReader.read(Self.url)
        #expect(message.subject == "Case management conference")
        #expect(message.sender?.formatted == "Jane Example <jane@example.com>")
        #expect(message.recipients.map(\.kind) == [.to, .cc])
        let meeting = try #require(message.appointment)
        #expect(meeting.start == Self.start)
        #expect(meeting.location == "Court 5, Rolls Building")
        #expect(message.categories == ["Hearing"])
        #expect(message.visibleAttachments.map(\.fileName) == ["Agenda.txt", "Re: Directions", "winmail.dat"])
        #expect(message.attachments[2].message?.subject == "Re: Directions")
        #expect(message.attachments[3].tnef?.attachments.first?.fileName == "Defects schedule.xlsx")
        #expect(message.htmlBodyWithInlineImages()?.contains("data:image/png;base64,") == true)
        #expect(try MailReader.read(message.emlData()).subject == "Case management conference")
    }
}
