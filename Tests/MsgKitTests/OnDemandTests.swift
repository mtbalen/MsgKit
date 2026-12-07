@_spi(MsgKit) import CfbKit
import Foundation
import Testing
@testable import MsgKit

/// Attachments left in the file till they're asked for (`MsgAttachmentLoading.onDemand`): the message reads the same,
/// and each attachment, once loaded, is what reading it all at once gives.
struct OnDemandTests {
    static let pdf = Data("%PDF-1.7 ...".utf8) + Data((0..<9000).map { UInt8($0 % 251) })   // in sectors of its own
    static let png = Data([0x89, 0x50, 0x4E, 0x47])

    static let msg = MsgFixture.msg([.unicode(PropID.subject, "Outer"), .unicode(PropID.body, "outer body"),
                                     .binary(PropID.html, Data("<img src=\"cid:logo@1\">".utf8))], extra: [
        MsgFixture.attachment(0, [.int32(PropID.attachMethod, 1), .unicode(PropID.attachLongFilename, "Claim.pdf"),
                                  .binary(PropID.attachData, pdf)]),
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

    @Test func msgHeadersAndBodyFirst() throws {
        let message = try MsgReader.read(Self.msg, attachments: .onDemand)
        #expect(message.subject == "Outer")
        #expect(message.body == "outer body")
        #expect(message.attachments.map(\.fileName) == ["Claim.pdf", "logo.png", "Forwarded", "link.docx"])
        #expect(!message.attachments[0].isLoaded)
        #expect(message.attachments[0].data == nil)
        #expect(message.attachments[0].size == Self.pdf.count)
        #expect(message.attachments[1].size == Self.png.count)
        // An attached item is read as a message, its own attachments left in the file too.
        let inner = try #require(message.attachments[2].message)
        #expect(inner.subject == "Inner")
        #expect(inner.attachments.first?.isLoaded == false)
        if case .none = message.attachments[3].content {} else { Issue.record("a link has nothing to load") }
    }

    @Test func msgAttachmentsLoadWhenAsked() throws {
        let message = try MsgReader.read(Self.msg, attachments: .onDemand)
        #expect(message.attachments[0].loaded().data == Self.pdf)
        #expect(message.attachments[1].loaded().data == Self.png)
        #expect(message.attachments[2].message?.attachments.first?.loaded().data == Data("deep".utf8))
        let all = message.loaded()
        #expect(all.attachments.allSatisfy { $0.isLoaded })
        #expect(all.attachments[2].message?.attachments.first?.data == Data("deep".utf8))
        // The inline image is read for the HTML, and the export reads what it needs.
        #expect(message.htmlBodyWithInlineImages()?.contains("data:image/png;base64,") == true)
        let eager = try MsgReader.read(Self.msg)
        #expect(String(decoding: message.emlData(), as: UTF8.self).count
            == String(decoding: eager.emlData(), as: UTF8.self).count)
    }

    @Test func msgFromAFileOnDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".msg")
        try Self.msg.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let message = try MailReader.read(url, attachments: .onDemand)
        #expect(!message.attachments[0].isLoaded)
        #expect(message.attachments[0].loaded().data == Self.pdf)
    }

    @Test func emlAttachmentsDecodedWhenAsked() throws {
        let message = try EmlReader.read(EmlReaderTests.sample, attachments: .onDemand)
        let eager = try EmlReader.read(EmlReaderTests.sample)
        #expect(message.subject == eager.subject)
        #expect(message.body == eager.body)
        #expect(message.attachments.map(\.fileName) == eager.attachments.map(\.fileName))
        #expect(!message.attachments[1].isLoaded)
        let size = try #require(message.attachments[1].size), exact = try #require(eager.attachments[1].data?.count)
        #expect(abs(size - exact) <= 3)
        #expect(message.attachments[1].loaded().data == eager.attachments[1].data)
        #expect(message.attachments[2].message?.body == "Earlier body")
        #expect(message.attachments[3].tnef == nil)   // not read yet
        #expect(message.attachments[3].loaded().tnef?.attachments.first?.fileName == "Defects schedule.xlsx")
        #expect(message.emlData().count == eager.emlData().count)   // each with a boundary of its own
    }

    /// A stream in sectors of its own reads the same whether its sectors are in order or scattered.
    @Test func sampleMessageReadsTheSameEitherWay() throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/EmailWithAttachments", withExtension: "msg"))
        let eager = try MsgReader.read(url)
        let lazy = try MsgReader.read(url, attachments: .onDemand).loaded()
        #expect(lazy.attachments.map(\.data) == eager.attachments.map(\.data))
        #expect(lazy.attachments.map(\.fileName) == eager.attachments.map(\.fileName))
    }
}

extension OnDemandTests {
    /// Attachments whose streams all point at the same sectors: loaded one by one, they're held to the file's budget
    /// (twice its size), as they are when read with the message; one opened again costs nothing more.
    @Test func loadsShareTheFilesBudget() throws {
        let pdf = Data(repeating: 0x25, count: 20_000)
        var data = MsgFixture.msg([], extra: [
            MsgFixture.attachment(0, [.unicode(PropID.attachLongFilename, "x.pdf"), .binary(PropID.attachData, pdf)]),
        ] + (1..<200).map {
            MsgFixture.attachment($0, [.unicode(PropID.attachLongFilename, "x\($0).pdf"),
                                       .binary(PropID.attachData, Data([0]))])
        })
        // Every other attachment's one byte made to claim the first's 20,000, from the same sectors.
        let file = try CompoundFile(data: data)
        let streams = file.entries.filter { $0.name.uppercased() == "__SUBSTG1.0_37010102" }
        let big = try #require(streams.first { $0.size == pdf.count })
        let directory = CompoundFile.chainOffsets(data, fat: file.fat,
                                                  start: CompoundFile.uint32([UInt8](data.prefix(512)), 0x30),
                                                  sectorSize: 512, limit: Int.max)
        for stream in streams where stream.index != big.index {
            let at = directory[stream.index * 128 / 512] + stream.index * 128 % 512
            withUnsafeBytes(of: big.start.littleEndian) { data.replaceSubrange(at + 0x74..<at + 0x78, with: $0) }
            withUnsafeBytes(of: UInt32(pdf.count).littleEndian) { data.replaceSubrange(at + 0x78..<at + 0x7C, with: $0) }
        }
        let message = try MsgReader.read(data, attachments: .onDemand)
        #expect(message.attachments.count == 200)
        let loaded = message.attachments.compactMap { $0.loaded().data }
        #expect(loaded.allSatisfy { $0 == pdf })
        #expect(loaded.count > 1 && loaded.count * pdf.count <= data.count * 2)
        // One already read reads again.
        #expect(message.attachments[0].loaded().data == pdf)
    }
}
