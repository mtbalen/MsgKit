@_spi(MsgKit) import CfbKit
import Foundation

/// Reads Outlook's `.msg` (MS-OXMSG): a compound file whose storages are the message, its recipients and its
/// attachments, each holding its MAPI properties.
public enum MsgReader {
    /// At most this many attachments are read from one file, those of the items attached to it included.
    public static let maxAttachments = 1000
    /// Items attached to items are read this many levels deep.
    public static let maxDepth = 10

    /// The message in the file. With `.onDemand`, attachments' bytes are left in the file (mapped, not read) till
    /// they're asked for.
    public static func read(_ url: URL, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        try read(try Data(contentsOf: url, options: .mappedIfSafe), attachments: attachments)
    }

    public static func read(_ data: Data, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        try read(try CompoundFile(data: data), attachments: attachments)
    }

    /// The message in a compound file already opened. Throws if the file isn't an Outlook message (a `.doc`, say).
    public static func read(_ file: CompoundFile, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        let reading = Reading(file, onDemand: attachments == .onDemand)
        guard reading.file.children(of: file.root).contains(where: { $0.isStream && $0.name == propertiesStream })
        else { throw MsgError.unreadable("a compound file, but not an Outlook message") }
        return message(in: reading, storage: 0, headerSize: 32, depth: 0, codepage: nil, names: nil)
    }

    static let propertiesStream = "__properties_version1.0"
    static let embeddedObject = String(format: "__substg1.0_%04X%04X", PropID.attachData, PropType.object)

    /// What may be read from one file: twice its size (its streams, each in sectors of their own, come to less). Shared
    /// by the message's reading and every attachment loaded from it later, so many streams pointed at the same sectors
    /// can't be read over and over, whenever they're asked for. A stream is counted once: one attachment opened again
    /// costs nothing more.
    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        private var counted = Set<Int>()

        init(_ bytes: Int) { left = bytes }

        /// Whether the stream may be read: already counted, or `size` is left (and is taken).
        func take(_ entry: CompoundFile.Entry, size: Int) -> Bool {
            lock.withLock {
                if counted.contains(entry.index) { return true }
                guard size <= left else { return false }
                left -= size
                counted.insert(entry.index)
                return true
            }
        }
    }

    /// One file's reading, shared by the items attached to it. A damaged or hostile file can point many storages at the
    /// same entries, or many streams at the same sectors: each entry is listed once in the whole file, and all that's
    /// read from it is held to its budget, so the work stays in proportion to the file however its parts are shared.
    final class Reading {
        let file: CompoundFile
        var listed = Set<UInt32>()
        let budget: Budget
        var attachments = 0
        /// Whether attachments' bytes are left in the file (`MsgAttachmentLoading.onDemand`).
        let onDemand: Bool

        init(_ file: CompoundFile, onDemand: Bool = false, budget: Budget? = nil) {
            self.file = file
            self.onDemand = onDemand
            self.budget = budget ?? Budget(file.size * 2)
        }

        func children(of storage: Int) -> [CompoundFile.Entry] { file.children(of: storage, listed: &listed) }

        /// A stream's bytes, or nil once they'd come to more than is left: a stream is read whole or not at all.
        func read(_ entry: CompoundFile.Entry) -> Data? {
            guard entry.isStream, budget.take(entry, size: min(entry.size, file.size)) else { return nil }
            return file.read(entry)
        }

        /// The properties of the object in a storage whose entries are `children`: fixed ones from its property stream
        /// (after a header of `headerSize` bytes), variable ones from their streams when asked for.
        func properties(_ children: [CompoundFile.Entry], headerSize: Int, codepage inherited: Int?,
                        names: [UInt16: MsgNamedProperty] = [:]) -> Properties {
            var streams: [String: CompoundFile.Entry] = [:]
            for entry in children where entry.isStream { streams[entry.name.uppercased()] = entry }
            var properties = Properties()
            var tags: [(id: UInt16, type: UInt16, value: [UInt8])] = []
            if let entry = streams[MsgReader.propertiesStream.uppercased()], let data = read(entry) {
                tags = MsgReader.propertyTags(data, headerSize: headerSize)
                for tag in tags where !PropType.isVariable(tag.type) && tag.type & PropType.multiple == 0 {
                    var value: UInt64 = 0
                    for (i, byte) in tag.value.enumerated() { value |= UInt64(byte) << (8 * UInt64(i)) }
                    properties.fixed[tag.id] = value
                }
            }
            func stream(_ id: UInt16, _ type: UInt16, _ suffix: String = "") -> Data? {
                streams[String(format: "__SUBSTG1.0_%04X%04X", id, type) + suffix].flatMap(self.read)
            }
            properties.variable = { id, type in stream(id, type) }
            properties.codepage = properties.int(PropID.messageCodepage) ?? inherited

            // Named properties are read now, all of them: they're few and small, and the message keeps them.
            for tag in tags where tag.id >= 0x8000 {
                guard let name = names[tag.id] else { continue }
                let base = tag.type & ~PropType.multiple
                var value: MsgValue?
                if tag.type & PropType.multiple == 0 {
                    if PropType.isVariable(base) {
                        value = stream(tag.id, base).flatMap {
                            Named.value(type: base, bytes: [UInt8]($0), codepage: properties.codepage)
                        }
                    } else {
                        value = Named.value(type: base, bytes: tag.value, codepage: properties.codepage)
                    }
                } else if let packed = stream(tag.id, tag.type) {
                    let bytes = [UInt8](packed)
                    var values: [MsgValue] = []
                    if let size = Named.packedSize(base) {
                        for start in stride(from: 0, to: bytes.count - size + 1, by: size) {
                            if let v = Named.value(type: base, bytes: Array(bytes[start..<start + size]),
                                                   codepage: properties.codepage) { values.append(v) }
                        }
                    } else if PropType.isVariable(base) {
                        // A stream of lengths (4 bytes each for strings, 8 for binary), and a stream for each value.
                        let count = min(bytes.count / (base == PropType.binary ? 8 : 4), 10_000)
                        for index in 0..<count {
                            guard let data = stream(tag.id, tag.type, String(format: "-%08X", index)) else { break }
                            if let v = Named.value(type: base, bytes: [UInt8](data), codepage: properties.codepage) {
                                values.append(v)
                            }
                        }
                    }
                    value = .list(values)
                }
                if let value { properties.named[name] = value }
            }
            return properties
        }
    }

    /// The properties a property stream lists: after its header, 16 bytes a property (tag, flags, and the value's
    /// eight bytes, which for a variable or multi-valued property are its size).
    static func propertyTags(_ data: Data, headerSize: Int) -> [(id: UInt16, type: UInt16, value: [UInt8])] {
        let bytes = [UInt8](data)
        var out: [(id: UInt16, type: UInt16, value: [UInt8])] = []
        var offset = headerSize
        while offset + 16 <= bytes.count {
            let tag = CompoundFile.uint32(bytes, offset)
            out.append((UInt16(tag >> 16), UInt16(tag & 0xFFFF), Array(bytes[offset + 8..<offset + 16])))
            offset += 16
        }
        return out
    }

    static let nameStorage = "__nameid_version1.0"

    /// The file's named properties (MS-OXMSG 2.2.3): ids from 0x8000 to their property sets and names. One map for the
    /// whole file, attached items included.
    static func names(in reading: Reading, storage: CompoundFile.Entry) -> [UInt16: MsgNamedProperty] {
        var streams: [String: CompoundFile.Entry] = [:]
        for entry in reading.children(of: storage.index) where entry.isStream { streams[entry.name.uppercased()] = entry }
        func stream(_ name: String) -> [UInt8] { streams[name].flatMap(reading.read).map { [UInt8]($0) } ?? [] }
        let guids = stream("__SUBSTG1.0_00020102"), entries = stream("__SUBSTG1.0_00030102")
        let strings = stream("__SUBSTG1.0_00040102")
        var out: [UInt16: MsgNamedProperty] = [:]
        for offset in stride(from: 0, to: entries.count - 7, by: 8) {
            let key = CompoundFile.uint32(entries, offset), info = CompoundFile.uint32(entries, offset + 4)
            let guidIndex = Int((info >> 1) & 0x7FFF), index = Int(info >> 16)
            guard index < 0x7FFF else { continue }
            let set: String
            switch guidIndex {
            case 1: set = MsgPropertySet.mapi
            case 2: set = MsgPropertySet.publicStrings
            default:
                let start = (guidIndex - 3) * 16
                guard start >= 0, start + 16 <= guids.count else { continue }
                set = CompoundFile.guidString(Array(guids[start..<start + 16]))
            }
            let name: MsgNamedProperty.Name
            if info & 1 == 0 {
                name = .id(Int(key))
            } else {
                let start = Int(key), length = Int(CompoundFile.uint32(strings, start))
                guard start + 4 + length <= strings.count, length >= 0 else { continue }
                name = .string(Text.utf16(Data(strings[start + 4..<start + 4 + length])))
            }
            out[UInt16(0x8000 + index)] = MsgNamedProperty(set: set, name: name)
        }
        return out
    }

    /// The message in `storage`: the file's root (a property header of 32 bytes), or an item attached to one (24).
    static func message(in reading: Reading, storage: Int, headerSize: Int, depth: Int, codepage: Int?,
                        names inherited: [UInt16: MsgNamedProperty]?) -> MsgMessage {
        let top = reading.children(of: storage)
        // The root holds the map of named properties; attached items use their file's.
        let names = inherited ?? top.first { $0.isStorage && $0.name.caseInsensitiveCompare(nameStorage) == .orderedSame }
            .map { Self.names(in: reading, storage: $0) } ?? [:]
        let properties = reading.properties(top, headerSize: headerSize, codepage: codepage, names: names)

        var recipients: [Properties] = []
        for entry in top where entry.isStorage && entry.name.hasPrefix("__recip_version1.0_") {
            recipients.append(reading.properties(reading.children(of: entry.index), headerSize: 8,
                                                 codepage: properties.codepage))
        }

        var attachments: [MsgAttachment] = []
        for entry in top where entry.isStorage && entry.name.hasPrefix("__attach_version1.0_") {
            guard reading.attachments < maxAttachments else { break }
            reading.attachments += 1
            let children = reading.children(of: entry.index)
            let attachment = reading.properties(children, headerSize: 8, codepage: properties.codepage)
            let method = attachment.int(PropID.attachMethod)
            var content = MsgAttachment.Content.none
            let file = reading.file, budget = reading.budget
            if let object = children.first(where: { $0.isStorage && $0.name.uppercased() == embeddedObject.uppercased() }) {
                if method == 6, reading.onDemand {
                    // Read when asked for, within what's left of the file's budget.
                    content = .deferred(MsgDeferredContent(size: attachment.int(PropID.attachSize)) {
                        .ole(oleObject(in: Reading(file, budget: budget), storage: object))
                    })
                } else if method == 6 {
                    content = .ole(oleObject(in: reading, storage: object))
                } else if depth < maxDepth {
                    content = .message(message(in: reading, storage: object.index, headerSize: 24, depth: depth + 1,
                                                codepage: properties.codepage, names: names))
                }
            } else if reading.onDemand, let stream = children.first(where: { $0.isStream && $0.name.uppercased()
                        == String(format: "__SUBSTG1.0_%04X%04X", PropID.attachData, PropType.binary) }) {
                content = .deferred(MsgDeferredContent(size: min(stream.size, file.size)) {
                    guard budget.take(stream, size: min(stream.size, file.size)) else { return .none }
                    return fileContent(file.read(stream), method: method)
                })
            } else if let data = attachment.binary(PropID.attachData) {
                content = fileContent(data, method: method)
            }
            attachments.append(Build.attachment(attachment, content: content))
        }
        return Build.message(properties, recipients: recipients, attachments: attachments)
    }

    /// An attachment's bytes: a file, or an OLE object when they're a compound file attached as one.
    static func fileContent(_ data: Data, method: Int?) -> MsgAttachment.Content {
        if method == 6, CompoundFile.isCompoundFile(data), let file = try? CompoundFile(data: data) {
            return .ole(oleObject(in: Reading(file), storage: file.root))
        }
        return .file(data)
    }

    /// Every stream in an OLE object's storage, by path, within the file's bounds.
    static func oleObject(in reading: Reading, storage: CompoundFile.Entry) -> MsgOLEObject {
        var streams: [String: Data] = [:]
        var queue: [(CompoundFile.Entry, String)] = [(storage, "")]
        while let (entry, path) = queue.popLast() {
            for child in reading.children(of: entry.index) {
                let childPath = path.isEmpty ? child.name : path + "/" + child.name
                if child.isStream {
                    if let data = reading.read(child) { streams[childPath] = data }
                } else if child.isStorage, childPath.split(separator: "/").count < 8 {
                    queue.append((child, childPath))
                }
            }
        }
        return MsgOLEObject(classID: storage.classID, streams: streams)
    }
}

/// Messages and attachments made from their MAPI properties: the same for `.msg` and TNEF.
enum Build {
    static func message(_ p: Properties, recipients: [Properties], attachments: [MsgAttachment]) -> MsgMessage {
        var message = MsgMessage()
        message.messageClass = p.nonEmpty(PropID.messageClass)
        message.subject = p.string(PropID.subject) ?? ""
        message.conversationTopic = p.nonEmpty(PropID.conversationTopic)
        message.transportHeaders = p.nonEmpty(PropID.transportHeaders)
        let headers = Headers.parse(message.transportHeaders ?? "")
        let fromHeader = Headers.value("From", in: headers).map(Headers.addresses) ?? []

        message.sentRepresenting = address(name: p.nonEmpty(PropID.sentRepresentingName),
                                           raw: p.nonEmpty(PropID.sentRepresentingEmail),
                                           type: p.nonEmpty(PropID.sentRepresentingAddressType),
                                           smtp: p.nonEmpty(PropID.sentRepresentingSMTPAddress),
                                           candidates: fromHeader)
        // The From header names whom it was sent for: when that's someone else, the sender is found in it only by name.
        let senderName = p.nonEmpty(PropID.senderName)
        let onBehalf = message.sentRepresenting.map { $0.name.caseInsensitiveCompare(senderName ?? "") != .orderedSame }
        message.sender = address(name: senderName, raw: p.nonEmpty(PropID.senderEmail),
                                 type: p.nonEmpty(PropID.senderAddressType), smtp: p.nonEmpty(PropID.senderSMTPAddress),
                                 candidates: fromHeader, onlyByName: onBehalf ?? false)

        var headerAddresses: [MsgRecipient.Kind: [(name: String, email: String)]] = [:]
        for (kind, name) in [(MsgRecipient.Kind.to, "To"), (.cc, "Cc"), (.bcc, "Bcc")] {
            headerAddresses[kind] = Headers.value(name, in: headers).map(Headers.addresses) ?? []
        }
        message.recipients = recipients.compactMap { r in
            let kind: MsgRecipient.Kind = switch r.int(PropID.recipientType).map({ $0 & 0xF }) {
            case 1: .to
            case 2: .cc
            case 3: .bcc
            case let other?: .other(other)
            case nil: .to
            }
            let candidates = headerAddresses[kind] ?? []
            guard let address = address(name: r.nonEmpty(PropID.recipientDisplayName) ?? r.nonEmpty(PropID.displayName),
                                        raw: r.nonEmpty(PropID.emailAddress), type: r.nonEmpty(PropID.addressType),
                                        smtp: r.nonEmpty(PropID.smtpAddress), candidates: candidates,
                                        onlyByName: candidates.count > 1 || recipients.count > 1)
            else { return nil }
            return MsgRecipient(kind: kind, address: address)
        }
        message.displayTo = p.nonEmpty(PropID.displayTo)
        message.displayCc = p.nonEmpty(PropID.displayCc)
        message.displayBcc = p.nonEmpty(PropID.displayBcc)

        message.sentDate = p.date(PropID.submitTime) ?? Headers.value("Date", in: headers).flatMap(Headers.date)
        message.receivedDate = p.date(PropID.deliveryTime)
        message.creationDate = p.date(PropID.creationTime)
        message.modificationDate = p.date(PropID.lastModificationTime)
        message.importance = p.int(PropID.importance)
        message.messageID = p.nonEmpty(PropID.internetMessageID) ?? Headers.value("Message-ID", in: headers)
        message.inReplyTo = p.nonEmpty(PropID.inReplyTo) ?? Headers.value("In-Reply-To", in: headers)
        message.references = p.nonEmpty(PropID.references) ?? Headers.value("References", in: headers)

        message.body = p.string(PropID.body)
        if let data = p.binary(PropID.html) {
            message.html = Text.html(data, codepage: p.int(PropID.internetCodepage))
        } else {
            message.html = p.string(PropID.html)
        }
        message.rtf = p.binary(PropID.compressedRTF).flatMap(RTF.decompress)
        message.attachments = attachments
        message.namedProperties = p.named
        message.categories = p.named[Named.keywords]?.strings ?? []
        message.appointment = Named.appointment(p.named, messageClass: message.messageClass)
        message.task = Named.task(p.named, messageClass: message.messageClass)
        message.contact = Named.contact(p.named, properties: p, messageClass: message.messageClass)
        return message
    }

    /// An address from its properties: the SMTP address if there is one, or the address itself when it's an internet
    /// one, or else one from the headers with the same name (or the only one there is, unless `onlyByName`).
    static func address(name: String?, raw: String?, type: String?, smtp: String?,
                        candidates: [(name: String, email: String)], onlyByName: Bool = false) -> MsgAddress? {
        guard name != nil || raw != nil || smtp != nil else { return nil }
        let isInternet = type?.uppercased() == "SMTP" || (type == nil && raw?.contains("@") == true
                                                           && raw?.hasPrefix("/") == false)
        var email = smtp ?? (isInternet ? raw : nil)
        if email == nil {
            let byName = candidates.first { !$0.name.isEmpty && $0.name.caseInsensitiveCompare(name ?? "") == .orderedSame }
            email = byName?.email ?? (onlyByName || candidates.count != 1 ? nil : candidates[0].email)
        }
        var displayName = name ?? ""
        if displayName.hasPrefix("'"), displayName.hasSuffix("'"), displayName.count >= 2 {
            displayName = String(displayName.dropFirst().dropLast())   // Outlook's quotes round an address used as a name
        }
        return MsgAddress(name: displayName, email: email, addressType: type, rawAddress: raw)
    }

    static func attachment(_ p: Properties, content: MsgAttachment.Content) -> MsgAttachment {
        var fileName = p.nonEmpty(PropID.attachLongFilename) ?? p.nonEmpty(PropID.attachFilename)
        let displayName = p.nonEmpty(PropID.displayName)
        if fileName == nil {
            fileName = displayName
            if fileName == nil, case .message(let message) = content, !message.subject.isEmpty {
                fileName = message.subject
            }
        }
        var contentID = p.nonEmpty(PropID.attachContentID)
        if let id = contentID, id.hasPrefix("<"), id.hasSuffix(">") { contentID = String(id.dropFirst().dropLast()) }
        let flags = p.int(PropID.attachFlags) ?? 0
        return MsgAttachment(fileName: fileName, displayName: displayName == fileName ? nil : displayName,
                             mimeType: p.nonEmpty(PropID.attachMimeTag), contentID: contentID,
                             contentLocation: p.nonEmpty(PropID.attachContentLocation),
                             method: p.int(PropID.attachMethod),
                             isInline: p.bool(PropID.attachmentHidden) == true || flags & 4 != 0,
                             content: content)
    }
}
