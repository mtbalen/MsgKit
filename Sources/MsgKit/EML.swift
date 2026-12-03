import Foundation

extension MsgMessage {
    /// The message as a standard internet message (RFC 5322 and MIME), for `.eml`: its addresses, dates and ids, the
    /// plain-text and HTML bodies as alternatives, inline images with their content ids beside the HTML, attachments
    /// after, and attached messages as `message/rfc822` parts of their own.
    ///
    /// Addresses that are Exchange-only (no SMTP address found) are written with their names alone. Text is UTF-8;
    /// bodies and attachments are base64, lines of 76.
    public func emlData() -> Data { Data(EML.write(self, depth: 0).utf8) }
}

enum EML {
    struct Part {
        var headers: [(String, String)]
        var body: String

        func text() -> String {
            headers.map { "\($0.0): \($0.1)" }.joined(separator: "\r\n") + "\r\n\r\n" + body
        }
    }

    static func write(_ message: MsgMessage, depth: Int) -> String {
        var headers: [(String, String)] = []
        if let date = message.sentDate ?? message.receivedDate ?? message.creationDate {
            headers.append(("Date", rfc5322Date(date)))
        }
        if let from = message.sentRepresenting ?? message.sender { headers.append(("From", address(from))) }
        if let sender = message.sender, let representing = message.sentRepresenting, sender != representing {
            headers.append(("Sender", address(sender)))
        }
        for (kind, name) in [(MsgRecipient.Kind.to, "To"), (.cc, "Cc"), (.bcc, "Bcc")] {
            let addresses = message.recipients.filter { $0.kind == kind }.map { address($0.address) }
            if !addresses.isEmpty { headers.append((name, addresses.joined(separator: ",\r\n "))) }
        }
        headers.append(("Subject", encodedWord(message.subject)))
        if let id = message.messageID { headers.append(("Message-ID", id)) }
        if let id = message.inReplyTo { headers.append(("In-Reply-To", id)) }
        if let references = message.references { headers.append(("References", references)) }
        if let importance = message.importance, importance != 1 {
            headers.append(("Importance", importance == 2 ? "high" : "low"))
        }
        if !message.categories.isEmpty {
            headers.append(("Keywords", message.categories.map(encodedWord).joined(separator: ", ")))
        }
        headers.append(("MIME-Version", "1.0"))

        let body = mime(message, depth: depth)
        return Part(headers: headers + body.headers, body: body.body).text()
    }

    /// The message's content as one MIME part: mixed (body and attachments) around related (HTML and its images)
    /// around alternative (text and HTML), each only when needed.
    static func mime(_ message: MsgMessage, depth: Int) -> Part {
        var message = message
        message.attachments = message.attachments.map { $0.loaded() }
        let html = message.htmlBody
        let text = message.body.flatMap { $0.isEmpty ? nil : $0 } ?? (html == nil ? message.textBody ?? "" : nil)
        var bodyParts: [Part] = []
        if let text { bodyParts.append(leaf("text/plain; charset=utf-8", Data(text.utf8))) }
        if let html { bodyParts.append(leaf("text/html; charset=utf-8", Data(html.utf8))) }
        var body = bodyParts.count == 1 ? bodyParts[0] : multipart("alternative", bodyParts)

        let inline = html == nil ? [] : message.attachments.filter { $0.contentID != nil && $0.data != nil
            && ($0.isInline || html?.contains("cid:" + ($0.contentID ?? "")) == true) }
        if !inline.isEmpty { body = multipart("related", [body] + inline.compactMap { attachment($0, depth: depth) }) }

        let attached = message.attachments.filter { a in !inline.contains { $0.contentID == a.contentID && $0.fileName == a.fileName } }
            .compactMap { attachment($0, depth: depth) }
        return attached.isEmpty ? body : multipart("mixed", [body] + attached)
    }

    static func attachment(_ attachment: MsgAttachment, depth: Int) -> Part? {
        var part: Part
        var name = attachment.fileName
        switch attachment.content {
        case .file(let data):
            part = leaf(attachment.mimeType ?? "application/octet-stream", data)
        case .message(let message):
            guard depth < MsgReader.maxDepth else { return nil }
            part = Part(headers: [("Content-Type", "message/rfc822")], body: write(message, depth: depth + 1))
            if let n = name, !n.lowercased().hasSuffix(".eml") { name = n + ".eml" }
        case .ole(let object):
            guard let file = object.file else { return nil }
            part = leaf("application/octet-stream", file.data)
            name = file.name ?? name
        case .none, .deferred:
            return nil
        }
        let disposition = attachment.isInline && attachment.contentID != nil ? "inline" : "attachment"
        part.headers.append(("Content-Disposition", disposition + (name.map { "; filename=\"\(parameter($0))\"" } ?? "")))
        if let name, case .file = attachment.content {
            part.headers[0].1 += "; name=\"\(parameter(name))\""
        }
        if let id = attachment.contentID { part.headers.append(("Content-ID", "<\(id)>")) }
        return part
    }

    static func leaf(_ type: String, _ data: Data) -> Part {
        Part(headers: [("Content-Type", type), ("Content-Transfer-Encoding", "base64")],
             body: data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn,
                                                      .endLineWithLineFeed]))
    }

    static func multipart(_ subtype: String, _ parts: [Part]) -> Part {
        let boundary = "=_MsgKit_" + UUID().uuidString
        let body = parts.map { "--\(boundary)\r\n" + $0.text() + "\r\n" }.joined() + "--\(boundary)--\r\n"
        return Part(headers: [("Content-Type", "multipart/\(subtype); boundary=\"\(boundary)\"")], body: body)
    }

    /// A name and address: the name quoted, or as an encoded word if it isn't ASCII.
    static func address(_ address: MsgAddress) -> String {
        guard let email = address.email, !email.isEmpty else {
            return address.name.isEmpty ? "undisclosed-recipients:;" : "\(phrase(address.name)):;"
        }
        if address.name.isEmpty || address.name.caseInsensitiveCompare(email) == .orderedSame { return "<\(email)>" }
        return "\(phrase(address.name)) <\(email)>"
    }

    static func phrase(_ name: String) -> String {
        if !name.allSatisfy(\.isASCII) { return encodedWord(name) }
        return "\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// A header's text, as an RFC 2047 encoded word (UTF-8, base64) when it isn't plain ASCII.
    static func encodedWord(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        guard !flat.allSatisfy({ $0.isASCII }) else { return flat }
        // Each word at most 75 characters: about 45 bytes of UTF-8, split between characters.
        var words: [String] = []
        var chunk = ""
        for character in flat {
            if chunk.utf8.count + String(character).utf8.count > 45 {
                words.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        if !chunk.isEmpty { words.append(chunk) }
        return words.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: "\r\n ")
    }

    /// A parameter's value inside quotes: quotes and backslashes escaped, line breaks gone, non-ASCII as an encoded
    /// word (as mail clients read filenames).
    static func parameter(_ value: String) -> String {
        let flat = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        if !flat.allSatisfy(\.isASCII) { return encodedWord(flat).replacingOccurrences(of: "\r\n ", with: "") }
        return flat.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func rfc5322Date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss '+0000'"
        return formatter.string(from: date)
    }
}
