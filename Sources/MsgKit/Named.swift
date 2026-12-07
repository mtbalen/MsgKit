@_spi(MsgKit) import CfbKit
import Foundation

/// A MAPI property's value, as read.
public enum MsgValue: Sendable, Hashable {
    case int(Int)
    case bool(Bool)
    case double(Double)
    case date(Date)
    case string(String)
    case binary(Data)
    /// A GUID, as `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}`.
    case guid(String)
    /// A multi-valued property's values.
    case list([MsgValue])

    public var int: Int? { if case .int(let v) = self { v } else { nil } }
    public var bool: Bool? {
        switch self {
        case .bool(let v): v
        case .int(let v): v != 0
        default: nil
        }
    }
    public var double: Double? {
        switch self {
        case .double(let v): v
        case .int(let v): Double(v)
        default: nil
        }
    }
    public var date: Date? { if case .date(let v) = self { v } else { nil } }
    public var string: String? { if case .string(let v) = self { v } else { nil } }
    public var binary: Data? { if case .binary(let v) = self { v } else { nil } }
    public var strings: [String] {
        switch self {
        case .list(let values): values.compactMap(\.string)
        case .string(let v): [v]
        default: []
        }
    }
}

/// A named property (MS-OXPROPS): one of Outlook's own fields that has no fixed tag, known by its property set and
/// either a number or a name. Meetings, tasks, contacts and categories keep their details in them.
public struct MsgNamedProperty: Sendable, Hashable, CustomStringConvertible {
    public enum Name: Sendable, Hashable {
        case id(Int)
        case string(String)
    }

    /// The property set's GUID, as `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}` in capitals.
    public var set: String
    public var name: Name

    public init(set: String, name: Name) {
        self.set = set.uppercased()
        self.name = name
    }

    public init(set: String, id: Int) { self.init(set: set, name: .id(id)) }
    public init(set: String, name: String) { self.init(set: set, name: .string(name)) }

    public var description: String {
        switch name {
        case .id(let id): "\(set) 0x\(String(id, radix: 16, uppercase: true))"
        case .string(let name): "\(set) \"\(name)\""
        }
    }
}

/// The property sets Outlook's named properties belong to.
public enum MsgPropertySet {
    public static let mapi = "{00020328-0000-0000-C000-000000000046}"
    public static let publicStrings = "{00020329-0000-0000-C000-000000000046}"
    public static let internetHeaders = "{00020386-0000-0000-C000-000000000046}"
    public static let common = "{00062008-0000-0000-C000-000000000046}"
    public static let appointment = "{00062002-0000-0000-C000-000000000046}"
    public static let task = "{00062003-0000-0000-C000-000000000046}"
    public static let address = "{00062004-0000-0000-C000-000000000046}"
    public static let meeting = "{6ED8DA90-450B-101B-98DA-00AA003F1305}"
}

/// A meeting or appointment's details.
public struct MsgAppointment: Sendable, Hashable {
    public var start: Date?
    public var end: Date?
    public var location: String?
    public var isAllDay: Bool
    public var isRecurring: Bool
    /// How it recurs, as Outlook describes it ("every Monday from 09:00 to 10:00").
    public var recurrence: String?
    /// Whether it's a meeting (with attendees, the recipients) rather than an appointment.
    public var isMeeting: Bool
    /// How it shows the time: 0 free, 1 tentative, 2 busy, 3 out of office, 4 working elsewhere.
    public var busyStatus: Int?
}

/// A task's details.
public struct MsgTask: Sendable, Hashable {
    public var start: Date?
    public var due: Date?
    public var completed: Date?
    /// 0 not started, 1 in progress, 2 complete, 3 waiting on someone else, 4 deferred.
    public var status: Int?
    /// From 0 to 1.
    public var percentComplete: Double?
    public var isComplete: Bool
}

/// A contact's details.
public struct MsgContact: Sendable, Hashable {
    public var displayName: String?
    public var givenName: String?
    public var middleName: String?
    public var surname: String?
    public var fileAs: String?
    public var company: String?
    public var department: String?
    public var jobTitle: String?
    /// Up to three email addresses, as Outlook keeps them.
    public var emails: [MsgAddress]
    /// Phone numbers by kind: "business", "home", "mobile", "business fax", "assistant", "other".
    public var phones: [(kind: String, number: String)]
    public var businessAddress: String?
    public var homeAddress: String?

    public static func == (a: Self, b: Self) -> Bool {
        a.displayName == b.displayName && a.givenName == b.givenName && a.middleName == b.middleName
            && a.surname == b.surname && a.fileAs == b.fileAs && a.company == b.company && a.department == b.department
            && a.jobTitle == b.jobTitle && a.emails == b.emails && a.businessAddress == b.businessAddress
            && a.homeAddress == b.homeAddress && a.phones.map(\.kind) == b.phones.map(\.kind)
            && a.phones.map(\.number) == b.phones.map(\.number)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(displayName)
        hasher.combine(emails)
        hasher.combine(phones.map(\.number))
    }
}

enum Named {
    static func appointment(_ id: Int) -> MsgNamedProperty { MsgNamedProperty(set: MsgPropertySet.appointment, id: id) }
    static func task(_ id: Int) -> MsgNamedProperty { MsgNamedProperty(set: MsgPropertySet.task, id: id) }
    static func address(_ id: Int) -> MsgNamedProperty { MsgNamedProperty(set: MsgPropertySet.address, id: id) }
    static let keywords = MsgNamedProperty(set: MsgPropertySet.publicStrings, name: "Keywords")

    /// A value from its type and bytes: a fixed one's (as stored, little-endian) or a variable one's.
    static func value(type: UInt16, bytes: [UInt8], codepage: Int?) -> MsgValue? {
        func number(_ count: Int) -> UInt64 {
            var value: UInt64 = 0
            for (i, byte) in bytes.prefix(count).enumerated() { value |= UInt64(byte) << (8 * UInt64(i)) }
            return value
        }
        switch type {
        case PropType.int16: return bytes.count >= 2 ? .int(Int(Int16(truncatingIfNeeded: number(2)))) : nil
        case PropType.int32: return bytes.count >= 4 ? .int(Int(Int32(truncatingIfNeeded: number(4)))) : nil
        case PropType.int64: return bytes.count >= 8 ? .int(Int(Int64(bitPattern: number(8)))) : nil
        case PropType.boolean: return bytes.isEmpty ? nil : .bool(number(2) != 0)
        case PropType.float: return bytes.count >= 4 ? .double(Double(Float(bitPattern: UInt32(number(4))))) : nil
        case PropType.double, PropType.appTime: return bytes.count >= 8 ? .double(Double(bitPattern: number(8))) : nil
        case PropType.currency: return bytes.count >= 8 ? .double(Double(Int64(bitPattern: number(8))) / 10_000) : nil
        case PropType.systime:
            let filetime = number(8)
            guard bytes.count >= 8, filetime > 0, filetime < 0x7FFF_FFFF_FFFF_FFFF else { return nil }
            return .date(Date(timeIntervalSince1970: Double(filetime) / 10_000_000 - 11_644_473_600))
        case PropType.guid: return bytes.count >= 16 ? .guid(CompoundFile.guidString(Array(bytes.prefix(16)))) : nil
        case PropType.unicode: return .string(Text.utf16(Data(bytes)))
        case PropType.string8: return .string(Text.decode(Data(bytes), codepage: codepage))
        case PropType.binary, PropType.object: return .binary(Data(bytes))
        default: return nil
        }
    }

    /// The size of one value of a fixed type, as `.msg` keeps multi-valued ones packed in a stream.
    static func packedSize(_ type: UInt16) -> Int? {
        switch type {
        case PropType.int16: 2
        case PropType.int32, PropType.float, PropType.error, PropType.boolean: 4
        case PropType.double, PropType.currency, PropType.appTime, PropType.int64, PropType.systime: 8
        case PropType.guid: 16
        default: nil
        }
    }

    static func appointment(_ p: [MsgNamedProperty: MsgValue], messageClass: String?) -> MsgAppointment? {
        let kind = messageClass?.lowercased() ?? ""
        let start = p[appointment(0x820D)]?.date, end = p[appointment(0x820E)]?.date
        guard kind.hasPrefix("ipm.appointment") || kind.hasPrefix("ipm.schedule.meeting") || start != nil
        else { return nil }
        let state = p[appointment(0x8217)]?.int ?? 0
        return MsgAppointment(start: start, end: end,
                              location: p[appointment(0x8208)]?.string.flatMap { $0.isEmpty ? nil : $0 },
                              isAllDay: p[appointment(0x8215)]?.bool ?? false,
                              isRecurring: p[appointment(0x8223)]?.bool ?? false,
                              recurrence: p[appointment(0x8232)]?.string.flatMap { $0.isEmpty ? nil : $0 },
                              isMeeting: state & 1 != 0 || kind.hasPrefix("ipm.schedule.meeting"),
                              busyStatus: p[appointment(0x8205)]?.int)
    }

    static func task(_ p: [MsgNamedProperty: MsgValue], messageClass: String?) -> MsgTask? {
        guard messageClass?.lowercased().hasPrefix("ipm.task") == true || p[task(0x8105)] != nil else { return nil }
        return MsgTask(start: p[task(0x8104)]?.date, due: p[task(0x8105)]?.date, completed: p[task(0x810F)]?.date,
                       status: p[task(0x8101)]?.int, percentComplete: p[task(0x8102)]?.double,
                       isComplete: p[task(0x811C)]?.bool ?? false)
    }

    static func contact(_ p: [MsgNamedProperty: MsgValue], properties q: Properties, messageClass: String?) -> MsgContact? {
        guard messageClass?.lowercased().hasPrefix("ipm.contact") == true else { return nil }
        var emails: [MsgAddress] = []
        for base in [0x8080, 0x8090, 0x80A0] {
            guard let email = p[address(base + 3)]?.string, !email.isEmpty else { continue }
            let type = p[address(base + 2)]?.string
            let original = p[address(base + 4)]?.string
            let name = p[address(base)]?.string ?? ""
            let smtp = type?.uppercased() == "EX" ? original.flatMap { $0.contains("@") ? $0 : nil } : email
            emails.append(MsgAddress(name: name, email: smtp, addressType: type, rawAddress: email))
        }
        var phones: [(kind: String, number: String)] = []
        for (id, kind) in [(PropID.businessPhone, "business"), (PropID.homePhone, "home"), (PropID.mobilePhone, "mobile"),
                           (PropID.businessFax, "business fax"), (PropID.assistantPhone, "assistant"),
                           (PropID.otherPhone, "other")] {
            if let number = q.nonEmpty(id) { phones.append((kind, number)) }
        }
        return MsgContact(displayName: q.nonEmpty(PropID.displayName), givenName: q.nonEmpty(PropID.givenName),
                          middleName: q.nonEmpty(PropID.middleName), surname: q.nonEmpty(PropID.surname),
                          fileAs: p[address(0x8005)]?.string, company: q.nonEmpty(PropID.companyName),
                          department: q.nonEmpty(PropID.department), jobTitle: q.nonEmpty(PropID.jobTitle),
                          emails: emails, phones: phones,
                          businessAddress: p[address(0x801B)]?.string.flatMap { $0.isEmpty ? nil : $0 },
                          homeAddress: p[address(0x801A)]?.string.flatMap { $0.isEmpty ? nil : $0 })
    }
}
