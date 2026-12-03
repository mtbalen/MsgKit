import Foundation
@testable import MsgKit

/// A compound file written in code: version 3 (512-byte sectors), streams under 4096 bytes in the mini stream. Each
/// storage's children are chained through their right siblings, which is a valid (if unbalanced) tree.
indirect enum Node {
    case stream(String, Data)
    case storage(String, [Node], classID: [UInt8]? = nil)

    var name: String {
        switch self {
        case .stream(let name, _), .storage(let name, _, _): name
        }
    }
}

enum CFBWriter {
    static let end: UInt32 = 0xFFFF_FFFE, free: UInt32 = 0xFFFF_FFFF, fatSector: UInt32 = 0xFFFF_FFFD

    static func write(_ children: [Node]) -> Data {
        struct Entry {
            var name: String
            var type: UInt8
            var right: UInt32 = 0xFFFF_FFFF
            var child: UInt32 = 0xFFFF_FFFF
            var start: UInt32 = 0xFFFF_FFFE
            var size = 0
            var data: Data?
            var classID: [UInt8]?
        }
        var entries = [Entry(name: "Root Entry", type: 5)]
        func add(_ nodes: [Node], parent: Int) {
            var previous: Int?
            for node in nodes {
                let index = entries.count
                switch node {
                case .stream(let name, let data):
                    entries.append(Entry(name: name, type: 2, size: data.count, data: data))
                case .storage(let name, _, let classID):
                    entries.append(Entry(name: name, type: 1, classID: classID))
                }
                if let previous { entries[previous].right = UInt32(index) } else { entries[parent].child = UInt32(index) }
                previous = index
                if case .storage(_, let inner, _) = node { add(inner, parent: index) }
            }
        }
        add(children, parent: 0)

        // The mini stream and its FAT.
        var mini = Data(), miniFAT: [UInt32] = []
        for i in entries.indices where entries[i].type == 2 && entries[i].size < 4096 {
            let data = entries[i].data!
            guard !data.isEmpty else { continue }
            let count = (data.count + 63) / 64
            entries[i].start = UInt32(miniFAT.count)
            for j in 0..<count { miniFAT.append(j == count - 1 ? end : UInt32(miniFAT.count + 1)) }
            mini += data + Data(count: count * 64 - data.count)
        }

        func sectors(_ data: Data) -> [Data] {
            let padded = data + Data(count: (512 - data.count % 512) % 512)
            return stride(from: 0, to: padded.count, by: 512).map { padded.subdata(in: $0..<$0 + 512) }
        }
        func words(_ values: [UInt32]) -> Data {
            var data = Data()
            for v in values { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
            return data
        }

        // Chains after the FAT: the directory, the mini FAT, the mini stream, then big streams.
        var chains: [[Data]] = []
        let miniFATChain = miniFAT.isEmpty ? nil : chains.count
        if !miniFAT.isEmpty { chains.append(sectors(words(miniFAT))) }
        let miniChain = mini.isEmpty ? nil : chains.count
        if !mini.isEmpty { chains.append(sectors(mini)) }
        var bigChains: [Int: Int] = [:]
        for i in entries.indices where entries[i].type == 2 && entries[i].size >= 4096 {
            bigChains[i] = chains.count
            chains.append(sectors(entries[i].data!))
        }
        let directorySectors = (entries.count * 128 + 511) / 512
        let total = chains.reduce(0) { $0 + $1.count } + directorySectors
        var fatCount = 1
        while fatCount * 128 < fatCount + total { fatCount += 1 }

        var fat = [UInt32](repeating: fatSector, count: fatCount)
        func chain(_ length: Int) -> UInt32 {
            guard length > 0 else { return end }
            let first = UInt32(fat.count)
            for i in 0..<length { fat.append(i == length - 1 ? end : first + UInt32(i) + 1) }
            return first
        }
        let starts = chains.map { chain($0.count) }
        let directoryStart = chain(directorySectors)
        if let miniChain {
            entries[0].start = starts[miniChain]
            entries[0].size = mini.count
        }
        for (i, c) in bigChains { entries[i].start = starts[c] }

        var directory = Data()
        for entry in entries {
            var bytes = [UInt8](repeating: 0, count: 128)
            let units = Array(entry.name.utf16.prefix(31))
            for (i, unit) in units.enumerated() { bytes[i * 2] = UInt8(unit & 0xFF); bytes[i * 2 + 1] = UInt8(unit >> 8) }
            bytes[0x40] = UInt8((units.count + 1) * 2)
            bytes[0x42] = entry.type
            bytes[0x43] = 1   // black
            func put(_ value: UInt32, _ at: Int) { for i in 0..<4 { bytes[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) } }
            put(0xFFFF_FFFF, 0x44)
            put(entry.right, 0x48)
            put(entry.child, 0x4C)
            if let classID = entry.classID { bytes.replaceSubrange(0x50..<0x60, with: classID.prefix(16)) }
            put(entry.type == 1 ? 0 : entry.start, 0x74)
            put(UInt32(entry.size), 0x78)
            directory.append(contentsOf: bytes)
        }
        while directory.count < directorySectors * 512 {
            var empty = [UInt8](repeating: 0, count: 128)
            for i in 0x44..<0x50 { empty[i] = 0xFF }
            directory.append(contentsOf: empty)
        }

        fat += [UInt32](repeating: free, count: fatCount * 128 - fat.count)
        var header = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) + Data(count: 16)
        header += words([0x0003_003E]).prefix(4)           // minor 0x3E, major 3
        header += Data([0xFE, 0xFF, 0x09, 0x00, 0x06, 0x00]) + Data(count: 6)
        header += words([0, UInt32(fatCount), directoryStart, 0, 4096,
                         miniFATChain.map { starts[$0] } ?? end, miniFATChain.map { UInt32(chains[$0].count) } ?? 0,
                         end, 0])
        header += words((0..<109).map { $0 < fatCount ? UInt32($0) : free })
        precondition(header.count == 512)
        return header + sectors(words(fat)).reduce(Data(), +) + chains.flatMap { $0 }.reduce(Data(), +) + directory
    }
}

/// MAPI properties for a fixture: written as a `.msg` storage's streams, or as a TNEF list.
enum Prop {
    case unicode(UInt16, String)
    case string8(UInt16, Data)
    case binary(UInt16, Data)
    case int32(UInt16, Int32)
    case bool(UInt16, Bool)
    case time(UInt16, Date)
    case double(UInt16, Double)
    case strings(UInt16, [String])

    var id: UInt16 {
        switch self {
        case .unicode(let id, _), .string8(let id, _), .binary(let id, _), .int32(let id, _), .bool(let id, _),
             .time(let id, _), .double(let id, _), .strings(let id, _): id
        }
    }

    var type: UInt16 {
        switch self {
        case .unicode: 0x001F
        case .string8: 0x001E
        case .binary: 0x0102
        case .int32: 0x0003
        case .bool: 0x000B
        case .time: 0x0040
        case .double: 0x0005
        case .strings: 0x101F
        }
    }

    /// A variable property's bytes (strings null-terminated), or a fixed one's eight.
    var value: Data {
        switch self {
        case .unicode(_, let s): Data(s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } + [0, 0])
        case .string8(_, let d): d + Data([0])
        case .binary(_, let d): d
        case .int32(_, let v): le(UInt64(UInt32(bitPattern: v)))
        case .bool(_, let v): le(v ? 1 : 0)
        case .time(_, let date): le(UInt64((date.timeIntervalSince1970 + 11_644_473_600) * 10_000_000))
        case .double(_, let v): le(v.bitPattern)
        case .strings(_, let values): values.map { Data(UInt32(($0.utf16.count + 1) * 2).littleEndianBytes) }.reduce(Data(), +)
        }
    }

    var isFixed: Bool { [0x0003, 0x000B, 0x0040, 0x0005].contains(type) }

    static func utf16z(_ s: String) -> Data { Data(s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } + [0, 0]) }

    func le(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}

enum MsgFixture {
    /// A message storage's children: its property stream (after a header of `headerSize` bytes), a stream for each
    /// variable property, and `extra` (recipients, attachments).
    static func object(_ props: [Prop], headerSize: Int, extra: [Node] = []) -> [Node] {
        var stream = Data(count: headerSize)
        var nodes: [Node] = []
        for prop in props {
            let tag = UInt32(prop.id) << 16 | UInt32(prop.type)
            stream += prop.le(UInt64(tag) | UInt64(prop.isFixed ? 0 : 6) << 32).prefix(8)
            if prop.isFixed {
                stream += prop.value
            } else {
                stream += prop.le(UInt64(prop.value.count))
                nodes.append(.stream(String(format: "__substg1.0_%04X%04X", prop.id, prop.type), prop.value))
                if case .strings(_, let values) = prop {
                    for (i, value) in values.enumerated() {
                        nodes.append(.stream(String(format: "__substg1.0_%04X%04X-%08X", prop.id, prop.type, i),
                                             Prop.utf16z(value)))
                    }
                }
            }
        }
        return [.stream("__properties_version1.0", stream)] + nodes + extra
    }

    static func recipient(_ n: Int, _ props: [Prop]) -> Node {
        .storage(String(format: "__recip_version1.0_#%08X", n), object(props, headerSize: 8))
    }

    static func attachment(_ n: Int, _ props: [Prop], extra: [Node] = []) -> Node {
        .storage(String(format: "__attach_version1.0_#%08X", n), object(props, headerSize: 8, extra: extra))
    }

    /// An attached Outlook item: the attachment's storage holding the item's in `__substg1.0_3701000D`.
    static func embedded(_ n: Int, _ props: [Prop], message: [Prop], extra: [Node] = []) -> Node {
        attachment(n, props + [.int32(PropID.attachMethod, 5)],
                   extra: [.storage("__substg1.0_3701000D", object(message, headerSize: 24, extra: extra))])
    }

    /// The map of named properties: each id from 0x8000 in order, to a set (a GUID string) and a number or name.
    static func names(_ names: [(set: String, name: MsgNamedProperty.Name)]) -> Node {
        var guids: [String] = [], entries = Data(), strings = Data()
        for (index, entry) in names.enumerated() {
            let guidIndex: Int
            switch entry.set {
            case MsgPropertySet.mapi: guidIndex = 1
            case MsgPropertySet.publicStrings: guidIndex = 2
            default:
                if !guids.contains(entry.set) { guids.append(entry.set) }
                guidIndex = 3 + guids.firstIndex(of: entry.set)!
            }
            switch entry.name {
            case .id(let id):
                entries += Data(UInt32(id).littleEndianBytes) + Data(UInt32(index << 16 | guidIndex << 1).littleEndianBytes)
            case .string(let name):
                entries += Data(UInt32(strings.count).littleEndianBytes)
                    + Data(UInt32(index << 16 | guidIndex << 1 | 1).littleEndianBytes)
                let bytes = Prop.utf16z(name).dropLast(2)
                strings += Data(UInt32(bytes.count).littleEndianBytes) + bytes + Data(count: (4 - bytes.count % 4) % 4)
            }
        }
        let guidBytes = guids.map(guidData).reduce(Data(), +)
        return .storage("__nameid_version1.0", [
            .stream("__substg1.0_00020102", guidBytes), .stream("__substg1.0_00030102", entries),
            .stream("__substg1.0_00040102", strings),
        ])
    }

    /// A GUID string's 16 bytes, the first three groups little-endian.
    static func guidData(_ guid: String) -> Data {
        let hex = guid.filter(\.isHexDigit)
        var bytes = stride(from: 0, to: 32, by: 2).map { i -> UInt8 in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
        bytes[0..<4].reverse(); bytes[4..<6].reverse(); bytes[6..<8].reverse()
        return Data(bytes)
    }

    static func msg(_ props: [Prop], extra: [Node] = []) -> Data {
        CFBWriter.write(object(props, headerSize: 32, extra: extra))
    }
}

extension FixedWidthInteger {
    var littleEndianBytes: [UInt8] { withUnsafeBytes(of: littleEndian) { Array($0) } }
}

enum TnefFixture {
    static func attribute(level: UInt8, id: UInt32, type: UInt32 = 0x0006, _ payload: Data) -> Data {
        var out = Data([level])
        out += le32(type << 16 | id) + le32(UInt32(payload.count)) + payload
        let sum = payload.reduce(0) { ($0 + Int($1)) & 0xFFFF }
        out += Data([UInt8(sum & 0xFF), UInt8(sum >> 8)])
        return out
    }

    static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    /// A TNEF property list.
    static func list(_ props: [Prop]) -> Data {
        var out = le32(UInt32(props.count))
        for prop in props {
            out += Data([UInt8(prop.type & 0xFF), UInt8(prop.type >> 8), UInt8(prop.id & 0xFF), UInt8(prop.id >> 8)])
            if prop.isFixed {
                out += prop.type == 0x0040 ? prop.value : prop.value.prefix(4)
            } else {
                let value = prop.value
                out += le32(1) + le32(UInt32(value.count)) + value + Data(count: (4 - value.count % 4) % 4)
            }
        }
        return out
    }

    static func stream(_ attributes: [Data]) -> Data {
        le32(0x223E_9F78) + Data([0x01, 0x00]) + attributes.reduce(Data(), +)
    }
}
