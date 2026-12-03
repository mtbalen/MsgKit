import Foundation

/// Reads Outlook's `.msg` (MS-OXMSG): a compound file whose storages are the message, its recipients and its
/// attachments, each holding its MAPI properties.
public enum MsgReader {
    /// At most this many attachments are read from one file, those of the items attached to it included.
    public static let maxAttachments = 1000
    /// Items attached to items are read this many levels deep.
    public static let maxDepth = 10

    public static func read(_ url: URL) throws -> MsgMessage {
        try read(try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public static func read(_ data: Data) throws -> MsgMessage {
        try read(try CompoundFile(data: data))
    }

    /// The message in a compound file already opened. Throws if the file isn't an Outlook message (a `.doc`, say).
    public static func read(_ file: CompoundFile) throws -> MsgMessage {
        let reading = Reading(file)
        guard reading.file.children(of: file.root).contains(where: { $0.isStream && $0.name == propertiesStream })
        else { throw MsgError.unreadable("a compound file, but not an Outlook message") }
        return message(in: reading, storage: 0, headerSize: 32, depth: 0, codepage: nil)
    }

    static let propertiesStream = "__properties_version1.0"
    static let embeddedObject = String(format: "__substg1.0_%04X%04X", PropID.attachData, PropType.object)

    /// One file's reading, shared by the items attached to it. A damaged or hostile file can point many storages at the
    /// same entries, or many streams at the same sectors: each entry is listed once in the whole file, and all that's
    /// read from it is held to twice its size (its streams, each in sectors of their own, come to less), so the work
    /// stays in proportion to the file however its parts are shared.
    final class Reading {
        let file: CompoundFile
        var listed = Set<UInt32>()
        var bytesLeft: Int
        var attachments = 0

        init(_ file: CompoundFile) {
            self.file = file
            bytesLeft = file.bytes.count * 2
        }

        func children(of storage: Int) -> [CompoundFile.Entry] { file.children(of: storage, listed: &listed) }

        /// A stream's bytes, or nil once they'd come to more than is left: a stream is read whole or not at all.
        func read(_ entry: CompoundFile.Entry) -> Data? {
            guard entry.isStream, min(entry.size, file.bytes.count) <= bytesLeft else { return nil }
            let data = file.read(entry)
            bytesLeft -= data.count
            return data
        }

        /// The properties of the object in a storage whose entries are `children`: fixed ones from its property stream
        /// (after a header of `headerSize` bytes), variable ones from their streams when asked for.
        func properties(_ children: [CompoundFile.Entry], headerSize: Int, codepage inherited: Int?) -> Properties {
            var streams: [String: CompoundFile.Entry] = [:]
            for entry in children where entry.isStream { streams[entry.name.uppercased()] = entry }
            var properties = Properties()
            if let entry = streams[MsgReader.propertiesStream.uppercased()], let data = read(entry) {
                properties.fixed = MsgReader.fixedProperties(data, headerSize: headerSize)
            }
            properties.variable = { [unowned self] id, type in
                streams[String(format: "__SUBSTG1.0_%04X%04X", id, type)].flatMap(self.read)
            }
            properties.codepage = properties.int(PropID.messageCodepage) ?? inherited
            return properties
        }
    }

    /// The fixed-size properties in a property stream: after its header, 16 bytes a property (tag, flags, value).
    static func fixedProperties(_ data: Data, headerSize: Int) -> [UInt16: UInt64] {
        let bytes = [UInt8](data)
        var out: [UInt16: UInt64] = [:]
        var offset = headerSize
        while offset + 16 <= bytes.count {
            let tag = CompoundFile.uint32(bytes, offset)
            if !PropType.isVariable(UInt16(tag & 0xFFFF)) {
                var value: UInt64 = 0
                for i in 0..<8 { value |= UInt64(bytes[offset + 8 + i]) << (8 * UInt64(i)) }
                out[UInt16(tag >> 16)] = value
            }
            offset += 16
        }
        return out
    }

    /// The message in `storage`: the file's root (a property header of 32 bytes), or an item attached to one (24).
    static func message(in reading: Reading, storage: Int, headerSize: Int, depth: Int, codepage: Int?) -> MsgMessage {
        let top = reading.children(of: storage)
        let properties = reading.properties(top, headerSize: headerSize, codepage: codepage)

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
            if let object = children.first(where: { $0.isStorage && $0.name.uppercased() == embeddedObject.uppercased() }) {
                if method == 6 {
                    content = .ole(oleObject(in: reading, storage: object))
                } else if depth < maxDepth {
                    content = .message(message(in: reading, storage: object.index, headerSize: 24, depth: depth + 1,
                                                codepage: properties.codepage))
                }
            } else if let data = attachment.binary(PropID.attachData) {
                if method == 6, CompoundFile.isCompoundFile(data), let file = try? CompoundFile(data: data) {
                    content = .ole(oleObject(in: Reading(file), storage: file.root))
                } else {
                    content = .file(data)
                }
            }
            attachments.append(Build.attachment(attachment, content: content))
        }
        return Build.message(properties, recipients: recipients, attachments: attachments)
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
