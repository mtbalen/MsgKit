import Foundation

/// Reads internet messages: `.eml` (RFC 5322 and MIME) and Apple Mail's `.emlx`, into the same `MsgMessage` as a
/// `.msg`. A `winmail.dat` attached is an attachment like any other, read with `attachment.tnef`.
public enum EmlReader {
    /// Attached messages and multiparts are followed this many levels deep.
    public static let maxDepth = 12
    public static let maxAttachments = 1000

    /// The message in the file. With `.onDemand`, attachments are decoded only when asked for (their encoded bytes
    /// stay in the file, mapped).
    public static func read(_ url: URL, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try read(url.pathExtension.lowercased() == "emlx" ? emlxPayload(data) : data, attachments: attachments)
    }

    public static func read(_ data: Data, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        let (headers, _) = MIME.split(data)
        guard !headers.isEmpty else { throw MsgError.unreadable("not an internet message: no headers") }
        var count = 0
        return message(data, depth: 0, attachments: &count, onDemand: attachments == .onDemand)
    }

    /// Apple Mail's `.emlx`: a line with the message's length, the message, then a property list.
    public static func emlxPayload(_ data: Data) -> Data {
        guard let newline = data.prefix(32).firstIndex(of: 0x0A),
              let length = Int(String(decoding: data[data.startIndex..<newline], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)), length >= 0
        else { return data }
        let start = data.index(after: newline)
        return data[start..<start + min(length, data.endIndex - start)]
    }

    /// What a walk over the parts collects.
    struct Collected {
        var plain: [String] = []
        var html: [String] = []
        var attachments: [MsgAttachment] = []
    }

    static func message(_ data: Data, depth: Int, attachments count: inout Int, onDemand: Bool = false) -> MsgMessage {
        let (single, body) = MIME.split(data)
        let headerText = MIME.headerString(data.prefix(data.count - body.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let headers = Headers.parse(headerText)
        func value(_ name: String) -> String? { Headers.value(name, in: headers) }
        func addresses(_ name: String) -> [MsgAddress] {
            (value(name).map(Headers.addresses) ?? []).map { MsgAddress(name: $0.name, email: $0.email, addressType: "SMTP",
                                                                         rawAddress: $0.email) }
        }

        var message = MsgMessage()
        message.transportHeaders = headerText
        message.subject = MIME.decodeWords(value("Subject") ?? "")
        let from = addresses("From").first, sender = addresses("Sender").first
        message.sender = sender ?? from
        if let sender, let from, sender.email?.lowercased() != from.email?.lowercased() { message.sentRepresenting = from }
        for (kind, name) in [(MsgRecipient.Kind.to, "To"), (.cc, "Cc"), (.bcc, "Bcc")] {
            let list = addresses(name)
            message.recipients += list.map { MsgRecipient(kind: kind, address: $0) }
            let shown = list.map { $0.name.isEmpty ? $0.email ?? "" : $0.name }.joined(separator: "; ")
            switch kind {
            case .to: message.displayTo = shown.isEmpty ? nil : shown
            case .cc: message.displayCc = shown.isEmpty ? nil : shown
            default: message.displayBcc = shown.isEmpty ? nil : shown
            }
        }
        message.sentDate = value("Date").flatMap(Headers.date)
        // The latest Received line (the first listed) ends with when it arrived.
        if let received = value("Received"), let semicolon = received.lastIndex(of: ";") {
            message.receivedDate = Headers.date(String(received[received.index(after: semicolon)...]))
        }
        message.messageID = value("Message-ID")
        message.inReplyTo = value("In-Reply-To")
        message.references = value("References")
        message.conversationTopic = value("Thread-Topic").map(MIME.decodeWords)
        if let importance = value("Importance")?.lowercased() {
            message.importance = importance == "high" ? 2 : importance == "low" ? 0 : 1
        } else if let priority = value("X-Priority")?.first?.wholeNumberValue {
            message.importance = priority <= 2 ? 2 : priority >= 4 ? 0 : 1
        }
        message.categories = (value("Keywords") ?? "").split(separator: ",")
            .map { MIME.decodeWords(String($0)).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        var collected = Collected()
        walk(headers: single, body: body, into: &collected, related: false, depth: depth, attachments: &count,
             onDemand: onDemand)
        message.body = collected.plain.isEmpty ? nil : collected.plain.joined(separator: "\n\n")
        message.html = collected.html.isEmpty ? nil : collected.html.joined(separator: "\n<hr>\n")
        message.attachments = collected.attachments
        return message
    }

    /// The parts in order, depth first. Of a multipart/alternative, the plain text from the first version that has
    /// some and the HTML from the last (the richest); body text split round an attachment (as Apple Mail does it) is
    /// all body. Parts of a multipart/related after its first are the body's inline parts.
    static func walk(headers: [String: String], body: Data, into collected: inout Collected, related: Bool, depth: Int,
                     attachments count: inout Int, onDemand: Bool = false) {
        let type = headers["content-type"] ?? "text/plain"
        let mediaType = type.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
            ?? "text/plain"
        let disposition = headers["content-disposition"] ?? ""
        let isAttachment = disposition.lowercased().hasPrefix("attachment")
        let name = (MIME.parameter("filename", in: disposition) ?? MIME.parameter("name", in: type)).map(MIME.decodeWords)

        if mediaType.hasPrefix("multipart/") {
            guard depth < maxDepth, let boundary = MIME.parameter("boundary", in: type) else { return }
            let parts = MIME.parts(of: body, boundary: boundary)
            if mediaType == "multipart/alternative" {
                var versions: [Collected] = []
                for part in parts {
                    let (partHeaders, partBody) = MIME.split(part)
                    var version = Collected()
                    walk(headers: partHeaders, body: partBody, into: &version, related: related, depth: depth + 1,
                         attachments: &count, onDemand: onDemand)
                    collected.attachments += version.attachments
                    version.attachments = []
                    versions.append(version)
                }
                collected.plain += versions.first { !$0.plain.isEmpty }?.plain ?? []
                collected.html += versions.last { !$0.html.isEmpty }?.html ?? []
                return
            }
            for (index, part) in parts.enumerated() {
                let (partHeaders, partBody) = MIME.split(part)
                walk(headers: partHeaders, body: partBody, into: &collected,
                     related: mediaType == "multipart/related" && index > 0, depth: depth + 1, attachments: &count,
                 onDemand: onDemand)
            }
            return
        }

        let isBodyText = (mediaType == "text/plain" || mediaType == "text/html") && !isAttachment
            && (name == nil || disposition.lowercased().hasPrefix("inline"))
        let encoding = headers["content-transfer-encoding"]
        if isBodyText {
            let decoded = MIME.decodeTransfer(body, encoding)
            let charset = MIME.parameter("charset", in: type)
            let text = charset == nil && mediaType == "text/html" ? Text.html(decoded, codepage: nil)
                : MIME.decodeCharset(decoded, charset)
            guard !text.allSatisfy(\.isWhitespace) else { return }
            if mediaType == "text/html" { collected.html.append(text) } else { collected.plain.append(text) }
            return
        }

        guard count < maxAttachments else { return }
        count += 1
        var contentID = headers["content-id"]?.trimmingCharacters(in: .whitespaces)
        if let id = contentID, id.hasPrefix("<"), id.hasSuffix(">") { contentID = String(id.dropFirst().dropLast()) }
        let content: MsgAttachment.Content
        var fileName = name
        if mediaType == "message/rfc822", depth < maxDepth {
            let inner = message(MIME.decodeTransfer(body, encoding), depth: depth + 1, attachments: &count,
                                onDemand: onDemand)
            if fileName == nil, !inner.subject.isEmpty { fileName = inner.subject }
            content = .message(inner)
        } else if onDemand {
            content = .deferred(MsgDeferredContent(size: decodedSize(body.count, encoding)) {
                .file(MIME.decodeTransfer(body, encoding))
            })
        } else {
            content = .file(MIME.decodeTransfer(body, encoding))
        }
        collected.attachments.append(MsgAttachment(
            fileName: fileName, mimeType: mediaType, contentID: contentID,
            contentLocation: headers["content-location"], method: mediaType == "message/rfc822" ? 5 : 1,
            isInline: !isAttachment && (related || disposition.lowercased().hasPrefix("inline") && contentID != nil),
            content: content))
    }
}

extension EmlReader {
    /// About how many bytes a part of `length` decodes to: base64 holds 57 in each line of 76 and its line break.
    static func decodedSize(_ length: Int, _ encoding: String?) -> Int {
        let encoding = encoding?.trimmingCharacters(in: .whitespaces).lowercased()
        return encoding == "base64" ? length * 57 / 78 : length
    }
}

/// Any message file, by what it holds rather than what it's called: `.msg`, `winmail.dat`, `.emlx` or `.eml`.
public enum MailReader {
    /// The message in the file. With `.onDemand`, a `.msg`'s or `.eml`'s attachments are read only when asked for
    /// (`attachment.loaded()`); a `winmail.dat` on its own is read whole.
    public static func read(_ url: URL, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if url.pathExtension.lowercased() == "emlx" {
            return try EmlReader.read(EmlReader.emlxPayload(data), attachments: attachments)
        }
        return try read(data, attachments: attachments)
    }

    public static func read(_ data: Data, attachments: MsgAttachmentLoading = .withMessage) throws -> MsgMessage {
        if CompoundFile.isCompoundFile(data) { return try MsgReader.read(data, attachments: attachments) }
        if TnefReader.isTNEF(data) { return try TnefReader.read(data) }
        let payload = EmlReader.emlxPayload(data)
        return try EmlReader.read(payload, attachments: attachments)
    }
}
