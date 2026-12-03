import Foundation

/// Internet headers (RFC 5322), as far as reading a message's own needs: unfolding, addresses and dates.
enum Headers {
    static func parse(_ text: String) -> [(name: String, value: String)] {
        var out: [(name: String, value: String)] = []
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n",
                                                                             omittingEmptySubsequences: false) {
            if line.isEmpty {
                if !out.isEmpty { break }   // the end of the headers
                continue
            }
            if let first = line.first, first == " " || first == "\t" {
                guard !out.isEmpty else { continue }
                out[out.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                out.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                            String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
            }
        }
        return out
    }

    static func value(_ name: String, in headers: [(name: String, value: String)]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The addresses in an address header: names (unquoted, encoded words decoded) and addresses. Commas inside quotes
    /// and angle brackets don't split; groups (`team: a@x, b@y;`) give their members.
    static func addresses(_ value: String) -> [(name: String, email: String)] {
        var parts: [String] = []
        var current = "", quoted = false, angle = false, escaped = false
        for char in value {
            if escaped { current.append(char); escaped = false; continue }
            switch char {
            case "\\" where quoted: escaped = true; current.append(char)
            case "\"": quoted.toggle(); current.append(char)
            case "<" where !quoted: angle = true; current.append(char)
            case ">" where !quoted: angle = false; current.append(char)
            case "," where !quoted && !angle, ";" where !quoted && !angle: parts.append(current); current = ""
            case ":" where !quoted && !angle: current = ""   // a group's name
            default: current.append(char)
            }
        }
        parts.append(current)
        return parts.compactMap { part in
            let part = part.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { return nil }
            if let open = part.lastIndex(of: "<"), let close = part[open...].firstIndex(of: ">") {
                let email = part[part.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
                var name = part[..<open].trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
                    name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
                }
                return (EncodedWords.decode(name), email)
            }
            return part.contains("@") ? ("", part) : nil
        }
    }

    /// An RFC 5322 date ("Tue, 3 Dec 2026 09:26:00 +0000"), with or without the day and the seconds, and with an
    /// obsolete zone name ("GMT", "EST") or a comment after it.
    static func date(_ value: String) -> Date? {
        var text = value
        if let paren = text.firstIndex(of: "(") { text = String(text[..<paren]) }
        text = text.trimmingCharacters(in: .whitespaces)
        if let comma = text.firstIndex(of: ",") { text = text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm:ss zzz", "d MMM yy HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}

/// RFC 2047 encoded words (`=?utf-8?B?...?=`), as names in headers use them.
enum EncodedWords {
    static func decode(_ text: String) -> String {
        guard text.contains("=?") else { return text }
        let pattern = try! NSRegularExpression(pattern: "=\\?([^?]+)\\?([BbQq])\\?([^?]*)\\?=(\\s+(?==\\?))?")
        var out = ""
        var last = text.startIndex
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let charsetRange = Range(match.range(at: 1), in: text),
                  let kindRange = Range(match.range(at: 2), in: text), let payloadRange = Range(match.range(at: 3), in: text)
            else { continue }
            out += text[last..<whole.lowerBound]
            let charset = String(text[charsetRange].split(separator: "*").first ?? "")   // RFC 2231's language
            let payload = String(text[payloadRange])
            let bytes: Data? = text[kindRange].uppercased() == "B"
                ? Data(base64Encoded: payload.padding(toLength: (payload.count + 3) / 4 * 4, withPad: "=", startingAt: 0))
                : quotedPrintable(payload.replacingOccurrences(of: "_", with: " "))
            if let bytes, let encoding = Text.encoding(ofCharset: charset), let decoded = String(data: bytes, encoding: encoding) {
                out += decoded
            } else {
                out += text[whole]
            }
            last = whole.upperBound
        }
        return out + text[last...]
    }

    static func quotedPrintable(_ text: String) -> Data {
        var out = Data()
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "="), i + 2 < bytes.count,
               let byte = UInt8(String(decoding: bytes[i + 1...i + 2], as: UTF8.self), radix: 16) {
                out.append(byte)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }
}
