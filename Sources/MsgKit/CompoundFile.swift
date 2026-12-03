import Foundation

/// A reader for Microsoft's Compound File Binary format (MS-CFB): the container of Outlook's `.msg`, and of `.doc`,
/// `.xls` and `.ppt` before 2007. A file system in a file: storages (folders) holding streams (files).
///
/// Every chain of sectors is bounded by the sectors the file has, and every tree by the entries it has, so a damaged or
/// hostile file whose chains loop, or whose storages share entries, is read in proportion to its size.
public struct CompoundFile: Sendable {
    public struct Entry: Sendable, Hashable {
        public enum Kind: Sendable, Hashable { case storage, stream, root, unknown }

        public let index: Int
        public let name: String
        public let kind: Kind
        /// The stream's size in bytes (for the root, the mini stream's).
        public let size: Int
        /// The storage's class id, as `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}`, or nil when it's all zeros.
        public let classID: String?

        let left: UInt32, right: UInt32, child: UInt32
        let start: UInt32

        public var isStream: Bool { kind == .stream }
        public var isStorage: Bool { kind == .storage || kind == .root }
    }

    static let noStream: UInt32 = 0xFFFF_FFFF
    /// Sector numbers at or above this are markers (end of chain, free, FAT, DIFAT), not sectors.
    static let firstMarker: UInt32 = 0xFFFF_FFFA
    /// Streams smaller than this are kept in the mini stream. The spec fixes it at 4096, and the header's own figure isn't
    /// taken: a bigger one would send streams of any size through mini sectors, gigabytes from a file of megabytes.
    static let miniCutoff = 4096
    static let signature: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]

    let bytes: [UInt8]
    let sectorSize: Int
    let miniSectorSize: Int
    let fat: [UInt32]
    let miniFAT: [UInt32]
    let miniStream: [UInt8]
    /// Every directory entry, in the order the directory lists them. Entry 0 is the root.
    public let entries: [Entry]

    /// Whether `data` starts as a compound file does.
    public static func isCompoundFile(_ data: Data) -> Bool {
        data.count >= 8 && data.prefix(8).elementsEqual(signature)
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        bytes = [UInt8](data)
        guard bytes.count >= 512, bytes[0..<8].elementsEqual(Self.signature)
        else { throw MsgError.unreadable("not a compound file") }
        let sectorShift = Int(Self.uint16(bytes, 0x1E)), miniShift = Int(Self.uint16(bytes, 0x20))
        // 512-byte sectors (version 3) or 4096 (version 4); mini sectors are 64 bytes in the spec and every file written.
        guard sectorShift == 9 || sectorShift == 12, miniShift == 6
        else { throw MsgError.unreadable("damaged compound file: unknown sector size") }
        sectorSize = 1 << sectorShift
        miniSectorSize = 1 << miniShift

        let sectors = max(bytes.count / sectorSize - 1, 0)   // after the header, which takes a sector's room
        let perSector = sectorSize / 4
        let fatSectorsNeeded = (sectors + perSector - 1) / perSector

        // The FAT's own sectors: 109 listed in the header, the rest in a chain of DIFAT sectors. Each once, in range.
        var fatSectors: [UInt32] = []
        var listed = Set<UInt32>()
        func list(_ sector: UInt32) {
            guard sector < Self.firstMarker, Int(sector) < sectors, fatSectors.count < fatSectorsNeeded,
                  listed.insert(sector).inserted else { return }
            fatSectors.append(sector)
        }
        for i in 0..<109 { list(Self.uint32(bytes, 0x4C + i * 4)) }
        var difat = Self.uint32(bytes, 0x44)
        var visited = Set<UInt32>()
        while difat < Self.firstMarker, fatSectors.count < fatSectorsNeeded, visited.insert(difat).inserted {
            let offset = (Int(difat) + 1) * sectorSize
            guard offset + sectorSize <= bytes.count else { break }
            for i in 0..<(perSector - 1) { list(Self.uint32(bytes, offset + i * 4)) }
            difat = Self.uint32(bytes, offset + (perSector - 1) * 4)
        }
        var fat: [UInt32] = []
        fat.reserveCapacity(fatSectors.count * perSector)
        for sector in fatSectors {
            let offset = (Int(sector) + 1) * sectorSize
            guard offset + sectorSize <= bytes.count else { continue }
            for i in 0..<perSector { fat.append(Self.uint32(bytes, offset + i * 4)) }
        }
        self.fat = fat

        let directory = Self.chain(bytes, fat: fat, start: Self.uint32(bytes, 0x30), sectorSize: sectorSize,
                                   limit: Int.max)
        var entries: [Entry] = []
        var offset = 0
        while offset + 128 <= directory.count {
            let nameLength = min(Int(Self.uint16(directory, offset + 0x40)), 64)
            let units = stride(from: 0, to: max(nameLength - 2, 0) - 1, by: 2).map {
                UInt16(directory[offset + $0]) | UInt16(directory[offset + $0 + 1]) << 8
            }
            let kind: Entry.Kind = switch directory[offset + 0x42] {
            case 1: .storage
            case 2: .stream
            case 5: .root
            default: .unknown
            }
            let clsid = Array(directory[offset + 0x50..<offset + 0x60])
            entries.append(Entry(index: entries.count, name: String(decoding: units, as: UTF16.self), kind: kind,
                                 // The high half of the size is unused in version 3 and small in version 4.
                                 size: Int(Self.uint32(directory, offset + 0x78)),
                                 classID: clsid.allSatisfy { $0 == 0 } ? nil : Self.guidString(clsid),
                                 left: Self.uint32(directory, offset + 0x44),
                                 right: Self.uint32(directory, offset + 0x48),
                                 child: Self.uint32(directory, offset + 0x4C),
                                 start: Self.uint32(directory, offset + 0x74)))
            offset += 128
        }
        guard let root = entries.first, root.kind == .root
        else { throw MsgError.unreadable("damaged compound file: no root") }
        self.entries = entries
        miniStream = Self.chain(bytes, fat: fat, start: root.start, sectorSize: sectorSize, limit: root.size)
        let miniFATBytes = Self.chain(bytes, fat: fat, start: Self.uint32(bytes, 0x3C), sectorSize: sectorSize,
                                      limit: Int.max)
        miniFAT = stride(from: 0, to: miniFATBytes.count - 3, by: 4).map { Self.uint32(miniFATBytes, $0) }
    }

    public var root: Entry { entries[0] }

    /// The entries directly inside `storage`, in the order of its tree (an in-order walk of the red-black tree, which
    /// is the order of names by length and then case-insensitively). Iterative, each entry at most once: a damaged tree
    /// can be one long branch, or loop.
    public func children(of storage: Entry) -> [Entry] {
        var listed = Set<UInt32>()
        return children(of: storage.index, listed: &listed)
    }

    /// The same, leaving out entries in `listed` and adding those it lists: an entry belongs to one storage, and a file
    /// whose storages share a tree (each pointing at the root's, say) has it listed once, not once for each.
    func children(of index: Int, listed visited: inout Set<UInt32>) -> [Entry] {
        guard index < entries.count, entries[index].isStorage else { return [] }
        var out: [Entry] = []
        var stack: [Entry] = []
        var next = entries[index].child
        while true {
            while next != Self.noStream, Int(next) < entries.count, visited.insert(next).inserted {
                let entry = entries[Int(next)]
                stack.append(entry)
                next = entry.left
            }
            guard let entry = stack.popLast() else { return out }
            out.append(entry)
            next = entry.right
        }
    }

    /// The entry at a path of names from the root, such as `__attach_version1.0_#00000000/__substg1.0_3707001F`.
    /// Names are matched case-insensitively, as the format compares them.
    public func entry(at path: String) -> Entry? {
        var current = root
        for name in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard let next = children(of: current).first(where: {
                $0.name.caseInsensitiveCompare(String(name)) == .orderedSame
            }) else { return nil }
            current = next
        }
        return current
    }

    /// The bytes of the stream at `path`, or nil if there's no stream there.
    public func stream(at path: String) -> Data? {
        guard let entry = entry(at: path), entry.isStream else { return nil }
        return read(entry)
    }

    /// A stream's bytes: no more than it says it has, nor than the whole file.
    public func read(_ entry: Entry) -> Data {
        guard entry.isStream else { return Data() }
        let size = min(entry.size, bytes.count)
        if entry.size < Self.miniCutoff {
            // Each mini sector at most once, so a chain that loops stops within the mini stream.
            var out: [UInt8] = []
            var sector = entry.start
            var visited = Set<UInt32>()
            while sector < Self.firstMarker, out.count < size, visited.insert(sector).inserted {
                let offset = Int(sector) * miniSectorSize
                guard offset + miniSectorSize <= miniStream.count else { break }
                out += miniStream[offset..<offset + miniSectorSize]
                guard Int(sector) < miniFAT.count else { break }
                sector = miniFAT[Int(sector)]
            }
            return Data(out.prefix(size))
        }
        return Data(Self.chain(bytes, fat: fat, start: entry.start, sectorSize: sectorSize, limit: size))
    }

    /// The bytes of a chain of sectors from `start`, cut at `limit`. Never more steps than the file has sectors, so a
    /// chain that loops gives at most the file's size.
    static func chain(_ bytes: [UInt8], fat: [UInt32], start: UInt32, sectorSize: Int, limit: Int) -> [UInt8] {
        var out: [UInt8] = []
        var sector = start
        var steps = 0
        let sectors = bytes.count / sectorSize
        while sector < firstMarker, out.count < limit, steps < sectors {
            let offset = (Int(sector) + 1) * sectorSize
            guard offset + sectorSize <= bytes.count else { break }
            out += bytes[offset..<offset + sectorSize]
            guard Int(sector) < fat.count else { break }
            sector = fat[Int(sector)]
            steps += 1
        }
        return limit == Int.max ? out : Array(out.prefix(limit))
    }

    static func uint16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    /// A GUID's 16 bytes (the first three groups little-endian) as `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}`.
    static func guidString(_ b: [UInt8]) -> String {
        guard b.count >= 16 else { return "" }
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined() }
        return "{\(hex(b[0..<4].reversed()))-\(hex(b[4..<6].reversed()))-\(hex(b[6..<8].reversed()))-"
            + "\(hex(Array(b[8..<10])))-\(hex(Array(b[10..<16])))}"
    }
}
