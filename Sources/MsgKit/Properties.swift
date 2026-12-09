import Foundation

/// MAPI property ids (MS-OXPROPS) MsgKit reads.
enum PropID {
    static let messageClass: UInt16 = 0x001A, subject: UInt16 = 0x0037, importance: UInt16 = 0x0017,
               submitTime: UInt16 = 0x0039, sentRepresentingName: UInt16 = 0x0042,
               sentRepresentingAddressType: UInt16 = 0x0064, sentRepresentingEmail: UInt16 = 0x0065,
               conversationTopic: UInt16 = 0x0070, transportHeaders: UInt16 = 0x007D,
               senderName: UInt16 = 0x0C1A, senderAddressType: UInt16 = 0x0C1E, senderEmail: UInt16 = 0x0C1F,
               recipientType: UInt16 = 0x0C15, displayBcc: UInt16 = 0x0E02, displayCc: UInt16 = 0x0E03,
               displayTo: UInt16 = 0x0E04, deliveryTime: UInt16 = 0x0E06, body: UInt16 = 0x1000,
               compressedRTF: UInt16 = 0x1009, html: UInt16 = 0x1013, internetMessageID: UInt16 = 0x1035,
               references: UInt16 = 0x1039, inReplyTo: UInt16 = 0x1042,
               displayName: UInt16 = 0x3001, addressType: UInt16 = 0x3002, emailAddress: UInt16 = 0x3003,
               creationTime: UInt16 = 0x3007, lastModificationTime: UInt16 = 0x3008,
               attachData: UInt16 = 0x3701, attachExtension: UInt16 = 0x3703, attachFilename: UInt16 = 0x3704,
               attachMethod: UInt16 = 0x3705, attachLongFilename: UInt16 = 0x3707, attachSize: UInt16 = 0x0E20,
               attachMimeTag: UInt16 = 0x370E, attachContentID: UInt16 = 0x3712,
               attachContentLocation: UInt16 = 0x3713, attachFlags: UInt16 = 0x3714,
               smtpAddress: UInt16 = 0x39FE, internetCodepage: UInt16 = 0x3FDE, messageCodepage: UInt16 = 0x3FFD,
               senderSMTPAddress: UInt16 = 0x5D01, sentRepresentingSMTPAddress: UInt16 = 0x5D02,
               recipientDisplayName: UInt16 = 0x5FF6, attachmentHidden: UInt16 = 0x7FFE,
               givenName: UInt16 = 0x3A06, businessPhone: UInt16 = 0x3A08, homePhone: UInt16 = 0x3A09,
               surname: UInt16 = 0x3A11, companyName: UInt16 = 0x3A16, jobTitle: UInt16 = 0x3A17,
               department: UInt16 = 0x3A18, mobilePhone: UInt16 = 0x3A1C, otherPhone: UInt16 = 0x3A1F,
               businessFax: UInt16 = 0x3A24, assistantPhone: UInt16 = 0x3A2E, middleName: UInt16 = 0x3A44
}

/// MAPI property types (MS-OXCDATA 2.11.1).
enum PropType {
    static let int16: UInt16 = 0x0002, int32: UInt16 = 0x0003, float: UInt16 = 0x0004, double: UInt16 = 0x0005,
               currency: UInt16 = 0x0006, appTime: UInt16 = 0x0007, error: UInt16 = 0x000A, boolean: UInt16 = 0x000B,
               object: UInt16 = 0x000D, int64: UInt16 = 0x0014, string8: UInt16 = 0x001E, unicode: UInt16 = 0x001F,
               systime: UInt16 = 0x0040, guid: UInt16 = 0x0048, binary: UInt16 = 0x0102,
               multiple: UInt16 = 0x1000

    static func isVariable(_ type: UInt16) -> Bool {
        type == string8 || type == unicode || type == binary || type == object
    }
}

/// One object's MAPI properties, whether from a `.msg` storage or a TNEF property list: fixed-size values (integers,
/// times, flags) by id, and variable ones (strings, binary) fetched by id and type when wanted.
struct Properties {
    var fixed: [UInt16: UInt64] = [:]
    var variable: (UInt16, UInt16) -> Data? = { _, _ in nil }
    /// The codepage of 8-bit strings (PR_MESSAGE_CODEPAGE), or nil for Windows-1252.
    var codepage: Int?
    /// Named properties' values (ids 0x8000 and up, resolved to their names).
    var named: [MsgNamedProperty: MsgValue] = [:]

    func data(_ id: UInt16, _ type: UInt16) -> Data? { variable(id, type) }

    func string(_ id: UInt16) -> String? {
        if let data = data(id, PropType.unicode) { return Text.utf16(data) }
        if let data = data(id, PropType.string8) { return Text.decode(data, codepage: codepage) }
        return nil
    }

    /// The string, or nil if it's missing or empty.
    func nonEmpty(_ id: UInt16) -> String? {
        string(id).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    func binary(_ id: UInt16) -> Data? { data(id, PropType.binary) }

    func int(_ id: UInt16) -> Int? { fixed[id].map { Int(Int32(truncatingIfNeeded: $0)) } }

    func bool(_ id: UInt16) -> Bool? { fixed[id].map { $0 & 0xFFFF != 0 } }

    /// A FILETIME (100-nanosecond intervals since 1601) as a date; nil for zero and for times past the year 30828.
    func date(_ id: UInt16) -> Date? {
        guard let filetime = fixed[id], filetime > 0, filetime < 0x7FFF_FFFF_FFFF_FFFF else { return nil }
        return Date(timeIntervalSince1970: Double(filetime) / 10_000_000 - 11_644_473_600)
    }
}

/// Decoding the text Outlook keeps.
enum Text {
    /// UTF-16 little-endian, with its trailing nulls trimmed: a lone half of a surrogate pair costs one character.
    static func utf16(_ data: Data) -> String {
        let bytes = [UInt8](data)
        let units = stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
        return String(decoding: units, as: UTF16.self).trimmingCharacters(in: CharacterSet(["\0"]))
    }

    /// 8-bit text in a Windows codepage, nulls trimmed. Latin-1 (28591) and an unknown codepage are read as
    /// Windows-1252, its superset, as browsers do; bytes that aren't valid in the codepage fall back to Windows-1252.
    static func decode(_ data: Data, codepage: Int?) -> String {
        let text = encoding(ofCodepage: codepage).flatMap { String(data: data, encoding: $0) } ?? windows1252(data)
        return text.trimmingCharacters(in: CharacterSet(["\0"]))
    }

    static func encoding(ofCodepage codepage: Int?) -> String.Encoding? {
        guard let codepage, codepage > 0, codepage != 28591 else { return .windowsCP1252 }
        if codepage == 65001 { return .utf8 }
        guard let cp = UInt32(exactly: codepage) else { return nil }
        let cf = CFStringConvertWindowsCodepageToEncoding(cp)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// Windows-1252, its five undefined bytes kept as the C1 controls they'd be in Latin-1: never fails.
    static func windows1252(_ data: Data) -> String {
        if let text = String(data: data, encoding: .windowsCP1252) { return text }
        return String(data.map { byte -> Character in
            let one = Data([byte])
            return String(data: one, encoding: .windowsCP1252)?.first ?? Character(Unicode.Scalar(byte))
        })
    }

    /// An IANA charset name ("utf-8", "windows-1252") as an encoding.
    static func encoding(ofCharset name: String) -> String.Encoding? {
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// HTML bytes as text: in `codepage` if given, else the charset the page declares in its first few kilobytes,
    /// else UTF-8 if they're valid UTF-8, else Windows-1252.
    static func html(_ data: Data, codepage: Int?) -> String {
        if let encoding = encoding(ofCodepage: codepage ?? 0), codepage != nil,
           let text = String(data: data, encoding: encoding) {
            return text.trimmingCharacters(in: CharacterSet(["\0"]))
        }
        let head = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        if let range = head.range(of: "charset=") {
            let name = head[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                .prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            if let encoding = encoding(ofCharset: String(name)), let text = String(data: data, encoding: encoding) {
                return text.trimmingCharacters(in: CharacterSet(["\0"]))
            }
        }
        return (String(data: data, encoding: .utf8) ?? windows1252(data))
            .trimmingCharacters(in: CharacterSet(["\0"]))
    }
}
