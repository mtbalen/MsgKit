@_spi(MsgKit) import CfbKit
import Foundation
import Testing
@testable import MsgKit

/// Damaged or hostile files, made here: each must be read (or refused) quickly, in bounded memory, without running out
/// of stack. Several are carried over from Inkling, where they were found.
struct HostileTests {
    /// A compound file of 512-byte sectors: the header, then `sectors`.
    static func compoundFile(sectors: [[UInt8]], directoryStart: UInt32, difatStart: UInt32 = 0xFFFF_FFFE,
                             fatSectors: [UInt32]) -> Data {
        var header = [UInt8](repeating: 0, count: 512)
        header.replaceSubrange(0..<8, with: CompoundFile.signature)
        func put16(_ value: UInt16, _ offset: Int) { header[offset] = UInt8(value & 0xFF); header[offset + 1] = UInt8(value >> 8) }
        func put32(_ value: UInt32, _ offset: Int) {
            for i in 0..<4 { header[offset + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        put16(0x3E, 0x18); put16(3, 0x1A); put16(0xFFFE, 0x1C); put16(9, 0x1E); put16(6, 0x20)
        put32(UInt32(fatSectors.count), 0x2C)
        put32(directoryStart, 0x30)
        put32(4096, 0x38)
        put32(0xFFFF_FFFE, 0x3C)
        put32(difatStart, 0x44)
        put32(difatStart == 0xFFFF_FFFE ? 0 : 1, 0x48)
        for i in 0..<109 { put32(i < fatSectors.count ? fatSectors[i] : 0xFFFF_FFFF, 0x4C + i * 4) }
        return Data(header + sectors.flatMap { $0 })
    }

    static func entry(_ name: String, type: UInt8, left: UInt32 = 0xFFFF_FFFF, right: UInt32 = 0xFFFF_FFFF,
                      child: UInt32 = 0xFFFF_FFFF) -> [UInt8] {
        var entry = [UInt8](repeating: 0, count: 128)
        let utf16 = Array(name.utf16.prefix(31))
        for (i, unit) in utf16.enumerated() { entry[i * 2] = UInt8(unit & 0xFF); entry[i * 2 + 1] = UInt8(unit >> 8) }
        entry[0x40] = UInt8((utf16.count + 1) * 2)
        entry[0x42] = type
        for (offset, value) in [(0x44, left), (0x48, right), (0x4C, child), (0x74, UInt32(0xFFFF_FFFE))] {
            for i in 0..<4 { entry[offset + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        return entry
    }

    static func sector(_ values: [UInt32]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 512)
        for (index, value) in values.prefix(128).enumerated() {
            for i in 0..<4 { out[index * 4 + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        return out
    }

    /// A DIFAT sector that lists FAT sector 0 over and over and points at itself as the next: each sector once.
    @Test func codepageTooLargeForWindowsIsReadAsWindows1252() {
        #expect(Text.encoding(ofCodepage: Int(UInt32.max) + 1) == nil)
        #expect(Text.decode(Data("caf\u{E9}".utf8.dropLast(2) + [0xE9]), codepage: 1 << 40) == "caf\u{E9}")
    }

    @Test func cyclicDIFATStaysTheSizeOfTheFile() throws {
        let difat = Self.sector(Array(repeating: 0, count: 127) + [0])
        let directory = Self.entry("Root Entry", type: 5) + [UInt8](repeating: 0, count: 384)
        let data = Self.compoundFile(sectors: [difat, directory, Self.sector([]), Self.sector([])],
                                     directoryStart: 1, difatStart: 0, fatSectors: [0])
        let started = Date()
        _ = try? CompoundFile(data: data)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    /// A tree whose entries point back at themselves: each listed once.
    @Test func loopingTreeIsWalkedOnce() throws {
        let fat = Self.sector([0xFFFF_FFFD, 0xFFFF_FFFE])
        let directory = Self.entry("Root Entry", type: 5, child: 1) + Self.entry("a", type: 2, left: 1, right: 2)
            + Self.entry("b", type: 2, left: 1, right: 1) + Self.entry("c", type: 1, child: 0)
        let file = try CompoundFile(data: Self.compoundFile(sectors: [fat, directory], directoryStart: 1, fatSectors: [0]))
        #expect(file.children(of: file.root).map(\.name) == ["a", "b"])
    }

    /// Attachments that are each an item whose tree is the root's own: once 1 + n + n² messages read and n³ trees
    /// walked; now each entry is listed once.
    @Test func storagesSharingATreeAreReadOnce() throws {
        let n: UInt32 = 200
        var entries = [Self.entry("Root Entry", type: 5, child: 1)]
        for i in 1...n {
            entries.append(Self.entry("__attach_version1.0_#\(i)", type: 1, right: i < n ? i + 1 : 0xFFFF_FFFF, child: n + i))
        }
        for _ in 1...n { entries.append(Self.entry("__substg1.0_3701000D", type: 1, child: 1)) }
        entries.append(Self.entry("__properties_version1.0", type: 2))
        // The properties stream must be a child of the root for it to be a message: hang it on the last attachment's
        // right.
        entries[Int(n)] = Self.entry("__attach_version1.0_#\(n)", type: 1, right: 2 * n + 1, child: 2 * n)
        let directory = entries.flatMap { $0 }
        let directorySectors = (directory.count + 511) / 512
        var fat: [UInt32] = [0xFFFF_FFFD]
        for i in 0..<directorySectors { fat.append(i == directorySectors - 1 ? 0xFFFF_FFFE : UInt32(i + 2)) }
        var sectors = [Self.sector(fat)]
        let padded = directory + [UInt8](repeating: 0, count: directorySectors * 512 - directory.count)
        sectors += stride(from: 0, to: padded.count, by: 512).map { Array(padded[$0..<$0 + 512]) }
        let data = Self.compoundFile(sectors: sectors, directoryStart: 1, fatSectors: [0])
        let started = Date()
        let message = try MsgReader.read(data)
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(message.attachments.count == Int(n))
    }

    @Test func attachmentsAreCapped() throws {
        let attachments = (0..<(MsgReader.maxAttachments + 20)).map {
            MsgFixture.attachment($0, [.unicode(PropID.attachLongFilename, "\($0).txt")])
        }
        let message = try MsgReader.read(MsgFixture.msg([], extra: attachments))
        #expect(message.attachments.count == MsgReader.maxAttachments)
    }

    /// Items attached to items, deeper than read: the deepest are left out, not followed.
    @Test func deepNestingStops() throws {
        var node: [Prop] = [.unicode(PropID.subject, "bottom")]
        var extra: [Node] = []
        for depth in 0..<(MsgReader.maxDepth + 5) {
            extra = [MsgFixture.embedded(0, [], message: node, extra: extra)]
            node = [.unicode(PropID.subject, "level \(depth)")]
        }
        var message: MsgMessage? = try MsgReader.read(MsgFixture.msg(node, extra: extra))
        var levels = 0
        while let current = message, let next = current.attachments.first?.message { message = next; levels += 1 }
        #expect(levels == MsgReader.maxDepth)
    }

    /// TNEF whose counts and lengths are far past its end.
    @Test func tnefLiesAboutLengths() throws {
        let huge = TnefFixture.le32(0xFFFF_FFF0)
        let streams = [
            TnefFixture.stream([TnefFixture.attribute(level: 1, id: 0x9003, huge + Data(count: 8))]),
            TnefFixture.stream([TnefFixture.attribute(level: 1, id: 0x9004, huge)]),
            TnefFixture.stream([TnefFixture.attribute(level: 1, id: 0x9003,
                                                      TnefFixture.le32(1) + Data([0x02, 0x01, 0x37, 0x00]) + huge)]),
            TnefFixture.le32(0x223E_9F78) + Data([1, 0, 1]) + TnefFixture.le32(0x0006_9003) + huge,
        ]
        for data in streams { _ = try TnefReader.read(data) }
    }

    @Test func deeplyNestedRTFUsesNoStack() {
        let rtf = "{\\rtf1 " + String(repeating: "{", count: 200_000) + "x" + String(repeating: "}", count: 200_000) + "}"
        #expect(RTF.text(Data(rtf.utf8)) == "x")
        #expect(RTF.html(Data(rtf.utf8))?.contains("<p>x</p>") == true)
    }

    /// Multiparts and attached messages nested far past any real mail's depth: followed only so far.
    @Test func deeplyNestedEmlStops() throws {
        var lines: [String] = ["Subject: deep"]
        for i in 0..<5_000 { lines += ["Content-Type: multipart/mixed; boundary=\"b\(i)\"", "", "--b\(i)"] }
        lines += ["Content-Type: text/plain", "", "bottom"]
        let started = Date()
        _ = try EmlReader.read(Data(lines.joined(separator: "\r\n").utf8))
        var nested = "Subject: inner\r\n\r\nbody"
        for _ in 0..<200 { nested = "Subject: x\r\nContent-Type: message/rfc822\r\n\r\n" + nested }
        var message: MsgMessage? = try EmlReader.read(Data(nested.utf8))
        var levels = 0
        while let next = message?.attachments.first?.message { message = next; levels += 1 }
        #expect(levels == EmlReader.maxDepth)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// Random damage to good files: each read finishes, whatever it makes of them. Seeded, so a failure repeats.
    @Test func fuzzedFilesAreReadOrRefused() throws {
        let sample = try Data(contentsOf: try #require(Bundle.module.url(forResource: "Fixtures/EmailWithAttachments",
                                                                         withExtension: "msg")))
        let made = MsgFixture.msg([.unicode(PropID.subject, "x"), .binary(PropID.html, Data("<p>y</p>".utf8))], extra: [
            MsgFixture.recipient(0, [.unicode(PropID.displayName, "Bob")]),
            MsgFixture.attachment(0, [.unicode(PropID.attachLongFilename, "a.txt"), .binary(PropID.attachData, Data(count: 5000))]),
            MsgFixture.embedded(1, [], message: [.unicode(PropID.subject, "inner")]),
            MsgFixture.attachment(2, [.binary(PropID.attachData, TnefTests.winmail())]),
        ])
        var rng = SeededGenerator(seed: 2026)
        let started = Date()
        for round in 0..<600 {
            var bytes = [UInt8](round % 2 == 0 ? sample : made)
            for _ in 0..<Int.random(in: 1...40, using: &rng) {
                let at = Int.random(in: 0..<bytes.count, using: &rng)
                switch Int.random(in: 0..<4, using: &rng) {
                case 0: bytes[at] = UInt8.random(in: 0...255, using: &rng)
                case 1: bytes[at] = 0xFF
                case 2: bytes[at] = 0
                default: bytes = Array(bytes.prefix(max(512, at)))
                }
            }
            if let message = try? MsgReader.read(Data(bytes)) {
                _ = message.textBody
                _ = message.emlData()
                _ = message.attachments.map(\.tnef)
            }
        }
        let eml = [UInt8](EmlReaderTests.sample)
        for _ in 0..<600 {
            var bytes = eml
            for _ in 0..<Int.random(in: 1...20, using: &rng) {
                bytes[Int.random(in: 0..<bytes.count, using: &rng)] = [0x0A, 0x2D, 0x3D, 0x22, 0x3B, 0x00,
                                                                        UInt8.random(in: 0...255, using: &rng)]
                    .randomElement(using: &rng)!
            }
            if let message = try? MailReader.read(Data(bytes)) {
                _ = message.htmlBodyWithInlineImages()
                _ = message.emlData()
                _ = message.attachments.map(\.tnef)
            }
        }
        let rtf = [UInt8](#"{\rtf1\ansi{\colortbl;\red1\green2\blue3;}\b x\cf1 y{\field{\*\fldinst HYPERLINK "http://a"}{\fldrslt z}}\trowd\intbl a\cell\row\u8216?\'e9\par}"#.utf8)
        for _ in 0..<600 {
            var bytes = rtf
            for _ in 0..<Int.random(in: 1...8, using: &rng) {
                bytes[Int.random(in: 0..<bytes.count, using: &rng)] = [0x7B, 0x7D, 0x5C, 0x27, 0x2A, 0x30,
                                                                        UInt8.random(in: 0...255, using: &rng)]
                    .randomElement(using: &rng)!
            }
            _ = RTF.html(Data(bytes))
            _ = RTF.text(Data(bytes))
        }
        let winmail = [UInt8](TnefTests.winmail())
        for _ in 0..<600 {
            var bytes = winmail
            for _ in 0..<Int.random(in: 1...10, using: &rng) {
                bytes[Int.random(in: 6..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
            }
            _ = (try? TnefReader.read(Data(bytes)))?.emlData()
        }
        #expect(Date().timeIntervalSince(started) < 60)
    }
}

/// SplitMix64, for repeatable fuzzing.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
