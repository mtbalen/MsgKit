import Foundation

/// MIME decoding (RFC 2045–2047, 2231), tolerant of what mail does to messages: from Inkling's reader.
enum MIME {
    /// Headers (lowercased names, folded lines unfolded) and the body: a slice of `data`, not a copy (a message
    /// nested in a message nested in … isn't copied again at every level).
    static func split(_ data: Data) -> ([String: String], Data) {
        var end = data.count, bodyStart = data.count
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < bytes.count {
                if bytes[index] == 0x0A {
                    if index + 1 < bytes.count, bytes[index + 1] == 0x0A { end = index; bodyStart = index + 2; return }
                    if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A {
                        end = index; bodyStart = index + 3; return
                    }
                }
                index += 1
            }
        }
        let headerText = headerString(data[data.startIndex ..< data.startIndex + end])
        var headers: [String: String] = [:]
        var lastName: String?
        for rawLine in headerText.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.first == " " || line.first == "\t", let name = lastName {
                headers[name, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                // The first of a repeated header wins (Received: lines repeat; Subject: doesn't).
                if headers[name] == nil { headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
                lastName = name
            }
        }
        return (headers, bodyStart < data.count ? data[(data.startIndex + bodyStart)...] : Data())
    }

    static func headerString(_ data: Data) -> String { utf8OrWindows1252(data) }

    /// The parts between `--boundary` lines, as slices of `body`.
    static func parts(of body: Data, boundary: String) -> [Data] {
        let delimiter = Array(("--" + boundary).utf8)
        var ranges: [Range<Int>] = []
        body.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var starts: [Int] = []
            var index = 0
            while index + delimiter.count <= bytes.count {
                if (index == 0 || bytes[index - 1] == 0x0A), bytes[index] == 0x2D,
                   delimiter.indices.allSatisfy({ bytes[index + $0] == delimiter[$0] }) {
                    starts.append(index)
                    index += delimiter.count
                } else {
                    index += 1
                }
            }
            for (offset, start) in starts.enumerated() {
                var from = start + delimiter.count
                if from + 1 < bytes.count, bytes[from] == 0x2D, bytes[from + 1] == 0x2D { break }   // the closing --
                while from < bytes.count, bytes[from] != 0x0A { from += 1 }
                from += 1
                var to = offset + 1 < starts.count ? starts[offset + 1] : bytes.count
                // The line break before a boundary is the boundary's, not the part's.
                if offset + 1 < starts.count, to > from, bytes[to - 1] == 0x0A {
                    to -= 1
                    if to > from, bytes[to - 1] == 0x0D { to -= 1 }
                }
                if from < to { ranges.append(from..<to) }
            }
        }
        return ranges.map { body[body.startIndex + $0.lowerBound ..< body.startIndex + $0.upperBound] }
    }

    /// A header's parameter: `boundary="abc"`, `filename*=UTF-8''report%20v2.pdf`, or RFC 2231's continuations
    /// (`filename*0*=UTF-8''Witness%20; filename*1=statement.pdf`, which Apple Mail writes for long or non-ASCII names).
    static func parameter(_ name: String, in header: String) -> String? {
        let all = parameters(in: header)
        if let value = all[name + "*"] { return extendedValue(value) }
        guard all[name + "*0*"] != nil || all[name + "*0"] != nil else { return all[name] }
        var bytes: [UInt8] = []
        var charset: String?
        var index = 0
        while index < 1000 {
            if var value = all["\(name)*\(index)*"] {
                if index == 0 { (charset, value) = splitCharset(value) }
                bytes += percentDecoded(value)
            } else if let value = all["\(name)*\(index)"] {
                bytes += Array(value.utf8)
            } else {
                break
            }
            index += 1
        }
        return decodeCharset(Data(bytes), charset)
    }

    /// A header's parameters by lowercased name, quotes taken off: split at the semicolons outside quotes (a file
    /// name may hold one). The first of a repeated name wins.
    static func parameters(in header: String) -> [String: String] {
        var pieces: [String] = []
        var current = "", quoted = false, escaped = false
        for character in header {
            if escaped { current.append(character); escaped = false; continue }
            if quoted, character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle() }
            if character == ";", !quoted { pieces.append(current); current = ""; continue }
            current.append(character)
        }
        pieces.append(current)
        var out: [String: String] = [:]
        for piece in pieces.dropFirst() {
            guard let equals = piece.firstIndex(of: "=") else { continue }
            let key = piece[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var value = piece[piece.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            } else {
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            if out[key] == nil { out[key] = value }
        }
        return out
    }

    /// RFC 2231's `charset'language'percent-encoded` value, decoded in its charset.
    static func extendedValue(_ value: String) -> String {
        let (charset, rest) = splitCharset(value)
        return decodeCharset(Data(percentDecoded(rest)), charset)
    }

    static func splitCharset(_ value: String) -> (String?, String) {
        let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return (nil, value) }
        return (pieces[0].isEmpty ? nil : String(pieces[0]), String(pieces[2]))
    }

    static func percentDecoded(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25, index + 2 < bytes.count, let high = hex(bytes[index + 1]),
               let low = hex(bytes[index + 2]) {
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return out
    }

    static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    static func decodeTransfer(_ body: Data, _ encoding: String?) -> Data {
        switch encoding?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64": return base64(body)
        case "quoted-printable": return quotedPrintable(body, underscoreIsSpace: false)
        default: return body
        }
    }

    /// Base64 that tolerates what mail does to it: line breaks and stray characters skipped, padding missing or a
    /// message cut short (the last whole bytes are kept). Nothing, rather than the encoded text, when it can't be read.
    static func base64(_ encoded: Data) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(encoded.count)
        for byte in encoded {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F: bytes.append(byte)
            default: continue   // whitespace, padding (put back below) and anything else
            }
        }
        switch bytes.count % 4 {
        case 1: bytes.removeLast()             // half a byte: never whole
        case 2: bytes += [0x3D, 0x3D]
        case 3: bytes.append(0x3D)
        default: break
        }
        return Data(base64Encoded: Data(bytes)) ?? Data()
    }

    static func quotedPrintable(_ body: Data, underscoreIsSpace: Bool) -> Data {
        let bytes = [UInt8](body)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x3D {   // "="
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A { index += 2; continue }   // soft line break
                if index + 2 < bytes.count, bytes[index + 1] == 0x0D, bytes[index + 2] == 0x0A { index += 3; continue }
                if index + 2 < bytes.count, let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) {
                    out.append(high << 4 | low)
                    index += 3
                    continue
                }
            }
            out.append(underscoreIsSpace && byte == 0x5F ? 0x20 : byte)
            index += 1
        }
        return Data(out)
    }

    static func decodeCharset(_ data: Data, _ charset: String?) -> String {
        if let label = charset?.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")).lowercased(),
           !label.isEmpty {
            // As browsers do (WHATWG): a Latin-1 label means Windows-1252, its superset, which is what mail clients
            // labelled Latin-1 really send (smart quotes and dashes in 0x80–0x9F). ASCII is often UTF-8 mislabelled.
            if latin1Labels.contains(label) {
                return windows1252(data)
            } else if asciiLabels.contains(label) || utf8Labels.contains(label) {
                return utf8OrWindows1252(data)
            } else {
                let cf = CFStringConvertIANACharSetNameToEncoding(label as CFString)
                if cf != kCFStringEncodingInvalidId {
                    let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                    if let text = String(data: data, encoding: encoding) { return text }
                }
            }
        }
        return utf8OrWindows1252(data)
    }

    /// UTF-8; or, when that doesn't quite hold, UTF-8 with the bytes that break it replaced (text that has UTF-8's
    /// accents and quotes elsewhere is UTF-8 with a fault), else Windows-1252 (text that never was UTF-8). One bad byte
    /// costs one character, not every accent and quote in the message.
    static func utf8OrWindows1252(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        let lossy = String(decoding: data, as: UTF8.self)
        if lossy.unicodeScalars.contains(where: { $0.value > 0x7F && $0 != "\u{FFFD}" }) { return lossy }
        return windows1252(data)
    }

    /// Windows-1252, which never fails: the five bytes it leaves undefined (0x81, 0x8D, 0x8F, 0x90, 0x9D) read as
    /// the Latin-1 characters they'd be, as browsers read them (Foundation gives up on the whole text).
    static func windows1252(_ data: Data) -> String {
        if let text = String(data: data, encoding: .windowsCP1252) { return text }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(data.count)
        for byte in data { scalars.append(windows1252Scalars[Int(byte)]) }
        return String(scalars)
    }

    private static let windows1252Scalars: [Unicode.Scalar] = (0..<256).map { byte in
        String(data: Data([UInt8(byte)]), encoding: .windowsCP1252)?.unicodeScalars.first ?? Unicode.Scalar(UInt8(byte))
    }

    static let utf8Labels: Set<String> = ["utf-8", "utf8", "unicode-1-1-utf-8", "x-unicode20utf8"]
    static let latin1Labels: Set<String> = ["iso-8859-1", "iso8859-1", "iso_8859-1", "iso_8859-1:1987", "latin1",
                                            "latin-1", "l1", "cp819", "ibm819", "iso-ir-100", "csisolatin1",
                                            "windows-1252", "cp1252", "x-cp1252"]
    static let asciiLabels: Set<String> = ["us-ascii", "ascii", "ansi_x3.4-1968", "iso646-us", "csascii"]

    static let encodedWord = try! NSRegularExpression(pattern: "=\\?([^?]+)\\?([bBqQ])\\?([^?]*)\\?=")

    /// RFC 2047 encoded words: `=?UTF-8?B?…?=` and `=?iso-8859-1?Q?…?=`. Space between two encoded words goes, and
    /// neighbours in one charset are decoded together: a character's bytes may be split between them.
    static func decodeWords(_ text: String) -> String {
        guard text.contains("=?") else { return text }
        let source = text as NSString
        var result = ""
        var last = 0
        var previousWasEncoded = false
        var pending = Data(), pendingCharset: String?, hasPending = false
        func flush() {
            guard hasPending else { return }
            result += decodeCharset(pending, pendingCharset)
            (pending, pendingCharset, hasPending) = (Data(), nil, false)
        }
        for match in encodedWord.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let between = source.substring(with: NSRange(location: last, length: match.range.location - last))
            let adjacent = previousWasEncoded && between.allSatisfy(\.isWhitespace)
            // RFC 2231 lets a language follow the charset: "UTF-8*en".
            let charset = source.substring(with: match.range(at: 1)).split(separator: "*").first.map(String.init)
            if !adjacent || charset?.lowercased() != pendingCharset?.lowercased() { flush() }
            if !adjacent { result += between }
            let encoded = source.substring(with: match.range(at: 3))
            if source.substring(with: match.range(at: 2)).lowercased() == "b" {
                pending += base64(Data(encoded.utf8))
            } else {
                pending += quotedPrintable(Data(encoded.utf8), underscoreIsSpace: true)
            }
            (pendingCharset, hasPending) = (charset, true)
            last = match.range.location + match.range.length
            previousWasEncoded = true
        }
        flush()
        result += source.substring(from: last)
        return result
    }
}
