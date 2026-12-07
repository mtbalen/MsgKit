@_spi(MsgKit) import CfbKit
import Foundation

/// Reads TNEF (MS-OXTNEF), the `winmail.dat` Outlook and Exchange send in place of a message's own attachments: a
/// stream of attributes, the message's and each attachment's MAPI properties among them. The message comes back as a
/// `MsgMessage`, its attachments as `MsgAttachment`s, as from a `.msg`.
public enum TnefReader {
    static let signature: UInt32 = 0x223E_9F78
    /// Items attached to items are read this many levels deep.
    public static let maxDepth = 10
    public static let maxAttachments = 1000

    /// Whether `data` starts as a TNEF stream does.
    public static func isTNEF(_ data: Data) -> Bool {
        data.count >= 6 && data.prefix(4).elementsEqual([0x78, 0x9F, 0x3E, 0x22])
    }

    public static func read(_ url: URL) throws -> MsgMessage {
        try read(try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public static func read(_ data: Data) throws -> MsgMessage {
        guard isTNEF(data) else { throw MsgError.unreadable("not a TNEF stream (winmail.dat)") }
        var count = 0
        return read(Bytes([UInt8](data)), depth: 0, attachmentCount: &count)
    }

    // Attribute ids (the low 16 bits of an attribute's tag).
    enum Attribute {
        static let subject: UInt32 = 0x8004, dateSent: UInt32 = 0x8005, dateReceived: UInt32 = 0x8006,
                   messageClass: UInt32 = 0x8008, body: UInt32 = 0x800C, attachData: UInt32 = 0x800F,
                   attachTitle: UInt32 = 0x8010, transportFilename: UInt32 = 0x9001, attachRendData: UInt32 = 0x9002,
                   mapiProperties: UInt32 = 0x9003, recipientTable: UInt32 = 0x9004, attachment: UInt32 = 0x9005,
                   oemCodepage: UInt32 = 0x9007
    }

    /// Little-endian reading within bounds: every read past the end gives zero and marks the reader as overrun.
    struct Bytes {
        let bytes: [UInt8]
        var offset = 0
        var overrun = false

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        var left: Int { max(bytes.count - offset, 0) }

        mutating func u16() -> UInt16 {
            guard left >= 2 else { overrun = true; offset = bytes.count; return 0 }
            defer { offset += 2 }
            return CompoundFile.uint16(bytes, offset)
        }

        mutating func u32() -> UInt32 {
            guard left >= 4 else { overrun = true; offset = bytes.count; return 0 }
            defer { offset += 4 }
            return CompoundFile.uint32(bytes, offset)
        }

        mutating func take(_ count: Int) -> [UInt8] {
            guard count >= 0, left >= count else { overrun = true; offset = bytes.count; return [] }
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }

        mutating func skip(_ count: Int) { _ = take(count) }
    }

    /// One object's properties as a TNEF list gives them.
    struct PropertyList {
        var fixed: [UInt16: UInt64] = [:]
        var variable: [UInt32: Data] = [:]
        var named: [MsgNamedProperty: MsgValue] = [:]

        mutating func merge(_ other: PropertyList) {
            fixed.merge(other.fixed) { $1 }
            variable.merge(other.variable) { $1 }
            named.merge(other.named) { $1 }
        }

        func properties(codepage: Int?) -> Properties {
            var properties = Properties()
            properties.fixed = fixed
            let variable = self.variable
            properties.variable = { id, type in variable[UInt32(id) << 16 | UInt32(type)] }
            properties.codepage = properties.int(PropID.messageCodepage) ?? codepage
            properties.named = named
            return properties
        }
    }

    /// A list of MAPI properties: a count, then each property's type, id (and name, for a named one) and value or
    /// values. Named properties are kept by their set and name (their ids are the file's own). Reading stops at a type it
    /// doesn't know.
    static func propertyList(_ reader: inout Bytes) -> PropertyList {
        var list = PropertyList()
        let count = Int(reader.u32())
        var read = 0
        while read < count, reader.left >= 4, !reader.overrun {
            read += 1
            let type = reader.u16(), id = reader.u16()
            var key: MsgNamedProperty?
            if id >= 0x8000 {
                let set = CompoundFile.guidString(reader.take(16))
                if reader.u32() == 0 {
                    key = MsgNamedProperty(set: set, id: Int(reader.u32()))
                } else {
                    let length = Int(reader.u32())
                    guard length >= 0, length <= reader.left else { return list }
                    let name = reader.take(length)
                    reader.skip(padded(length) - length)
                    key = MsgNamedProperty(set: set, name: Text.utf16(Data(name)))
                }
            }
            var namedValues: [MsgValue] = []
            let base = type & ~PropType.multiple, multiple = type & PropType.multiple != 0
            let values = multiple || PropType.isVariable(base) ? Int(reader.u32()) : 1
            guard values >= 0, values <= reader.left / 4 + 1 else { return list }
            for index in 0..<values {
                if PropType.isVariable(base) {
                    let length = Int(reader.u32())
                    guard length <= reader.left else { return list }
                    let value = reader.take(length)
                    reader.skip(padded(length) - length)
                    if index == 0, !multiple, id < 0x8000 { list.variable[UInt32(id) << 16 | UInt32(base)] = Data(value) }
                    if key != nil, let v = Named.value(type: base, bytes: value, codepage: nil) { namedValues.append(v) }
                } else {
                    guard let size = fixedSize(base) else { return list }
                    let value = reader.take(size)
                    if index == 0, !multiple, id < 0x8000, !value.isEmpty {
                        var number: UInt64 = 0
                        for (i, byte) in value.prefix(8).enumerated() { number |= UInt64(byte) << (8 * UInt64(i)) }
                        list.fixed[id] = number
                    }
                    if key != nil, let v = Named.value(type: base, bytes: value, codepage: nil) { namedValues.append(v) }
                }
            }
            if let key {
                if multiple { list.named[key] = .list(namedValues) } else if let first = namedValues.first { list.named[key] = first }
            }
        }
        return list
    }

    static func padded(_ length: Int) -> Int { length < 0 ? length : (length + 3) & ~3 }

    /// The bytes a fixed-size value takes in a TNEF list, padded to four.
    static func fixedSize(_ type: UInt16) -> Int? {
        switch type {
        case 0x0001, PropType.int16, PropType.int32, PropType.float, PropType.error, PropType.boolean: 4
        case PropType.double, PropType.currency, PropType.appTime, PropType.int64, PropType.systime: 8
        case PropType.guid: 16
        default: nil
        }
    }

    /// A TNEF date (year, month, day, hour, minute, second, weekday as 16-bit numbers), taken as UTC.
    static func date(_ bytes: [UInt8]) -> Date? {
        guard bytes.count >= 12 else { return nil }
        let n = (0..<6).map { Int(CompoundFile.uint16(bytes, $0 * 2)) }
        var components = DateComponents(year: n[0], month: n[1], day: n[2], hour: n[3], minute: n[4], second: n[5])
        components.timeZone = TimeZone(identifier: "UTC")
        guard n[0] > 1600, (1...12).contains(n[1]) else { return nil }
        return Calendar(identifier: .gregorian).date(from: components)
    }

    static func read(_ input: Bytes, depth: Int, attachmentCount: inout Int) -> MsgMessage {
        var reader = input
        _ = reader.u32()   // the signature
        _ = reader.u16()   // the legacy key

        var message = PropertyList()
        var recipients: [PropertyList] = []
        struct Attachment { var properties = PropertyList(); var title: [UInt8]?; var data: [UInt8]? }
        var attachments: [Attachment] = []
        var subject: [UInt8]?, body: [UInt8]?, messageClass: [UInt8]?, sent: Date?, received: Date?
        var oemCodepage: Int?

        while reader.left >= 9 {
            let level = reader.bytes[reader.offset]
            reader.skip(1)
            let tag = reader.u32()
            let length = Int(reader.u32())
            guard length <= reader.left else { break }    // cut short: what came before stands
            let payload = reader.take(length)
            reader.skip(min(2, reader.left))              // the checksum, not checked
            let id = tag & 0xFFFF

            if id == Attribute.attachRendData {
                guard attachments.count < maxAttachments, attachmentCount < maxAttachments else { continue }
                attachmentCount += 1
                attachments.append(Attachment())
                continue
            }
            if level == 2 {
                guard !attachments.isEmpty else { continue }
                switch id {
                case Attribute.attachTitle: attachments[attachments.count - 1].title = payload
                case Attribute.attachData: attachments[attachments.count - 1].data = payload
                case Attribute.attachment:
                    var list = Bytes(payload)
                    attachments[attachments.count - 1].properties.merge(propertyList(&list))
                default: break
                }
                continue
            }
            switch id {
            case Attribute.mapiProperties:
                var list = Bytes(payload)
                message.merge(propertyList(&list))
            case Attribute.recipientTable:
                var table = Bytes(payload)
                let rows = Int(table.u32())
                var row = 0
                while row < rows, table.left >= 4, !table.overrun {
                    recipients.append(propertyList(&table))
                    row += 1
                }
            case Attribute.subject: subject = payload
            case Attribute.body: body = payload
            case Attribute.messageClass: messageClass = payload
            case Attribute.dateSent: sent = date(payload)
            case Attribute.dateReceived: received = date(payload)
            case Attribute.oemCodepage:
                if payload.count >= 4 { oemCodepage = Int(CompoundFile.uint32(payload, 0)) }
            default: break
            }
        }

        let properties = message.properties(codepage: oemCodepage)
        let codepage = properties.codepage
        func text(_ bytes: [UInt8]?) -> String? {
            bytes.map { Text.decode(Data($0), codepage: codepage) }.flatMap { $0.isEmpty ? nil : $0 }
        }

        let built = attachments.map { attachment -> MsgAttachment in
            let p = attachment.properties.properties(codepage: codepage)
            var content = MsgAttachment.Content.none
            let method = p.int(PropID.attachMethod)
            if let object = p.data(PropID.attachData, PropType.object), object.count > 16,
               isTNEF(object.dropFirst(16)), depth < maxDepth {
                content = .message(read(Bytes([UInt8](object.dropFirst(16))), depth: depth + 1,
                                        attachmentCount: &attachmentCount))
            } else if let data = attachment.data.map({ Data($0) }) ?? p.binary(PropID.attachData) {
                if method == 6, CompoundFile.isCompoundFile(data), let file = try? CompoundFile(data: data) {
                    content = .ole(MsgReader.oleObject(in: MsgReader.Reading(file), storage: file.root))
                } else {
                    content = .file(data)
                }
            }
            var result = Build.attachment(p, content: content)
            if p.nonEmpty(PropID.attachLongFilename) == nil, p.nonEmpty(PropID.attachFilename) == nil {
                result.fileName = text(attachment.title) ?? result.fileName
            }
            return result
        }

        var result = Build.message(properties, recipients: recipients.map { $0.properties(codepage: codepage) },
                                   attachments: built)
        if result.subject.isEmpty { result.subject = text(subject) ?? "" }
        if result.body == nil { result.body = text(body) }
        if result.messageClass == nil, let kind = text(messageClass) {
            result.messageClass = kind
            result.appointment = Named.appointment(properties.named, messageClass: kind)
            result.task = Named.task(properties.named, messageClass: kind)
            result.contact = Named.contact(properties.named, properties: properties, messageClass: kind)
        }
        if result.sentDate == nil { result.sentDate = sent }
        if result.receivedDate == nil { result.receivedDate = received }
        return result
    }
}

/// OLE 1.0's packaged files (`\u{1}Ole10Native`), as Packager wraps a file shown as an icon.
enum OLE {
    /// The packaged file's name and bytes: after the stream's size, a label, the original path, a temporary path and
    /// then the data with its length. Nil if the stream isn't laid out so.
    static func packagedFile(_ data: Data) -> (name: String?, data: Data)? {
        var reader = TnefReader.Bytes([UInt8](data))
        _ = reader.u32()   // the size of what follows
        _ = reader.u16()   // the format (2)
        func cString() -> String {
            let start = reader.offset
            while reader.offset < reader.bytes.count, reader.bytes[reader.offset] != 0 { reader.offset += 1 }
            let text = Text.decode(Data(reader.bytes[start..<reader.offset]), codepage: nil)
            reader.skip(1)
            return text
        }
        let label = cString()
        let path = cString()
        _ = reader.u32()   // flags (0x00030000)
        let tempLength = Int(reader.u32())
        reader.skip(tempLength)
        let length = Int(reader.u32())
        guard !reader.overrun, length >= 0, length <= reader.left else { return nil }
        let bytes = reader.take(length)
        let fromPath = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init)
        let name = label.isEmpty ? fromPath : label
        return (name, Data(bytes))
    }
}
