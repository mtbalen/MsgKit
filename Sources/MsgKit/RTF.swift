import Foundation

/// Outlook's RTF bodies: decompressing them (MS-OXRTFCP), taking out the HTML some of them wrap (MS-OXRTFEX), and their
/// plain text. No AppKit: a small tokenizer that knows the control words bodies use.
public enum RTF {
    /// A compressed RTF body (PR_RTF_COMPRESSED) decompressed: "LZFu" compressed or "MELA" stored. Nil if it's neither.
    /// The checksum isn't checked; a damaged body gives what can be read of it.
    public static func decompress(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 16 else { return nil }
        let size = Int(CompoundFile.uint32(bytes, 0)), rawSize = Int(CompoundFile.uint32(bytes, 4))
        let kind = CompoundFile.uint32(bytes, 8)
        if kind == 0x414C_454D { return Data(bytes[16..<min(bytes.count, 16 + rawSize)]) }   // "MELA": stored as is
        guard kind == 0x7546_5A4C, size <= bytes.count + 4 else { return nil }                 // "LZFu"
        let prefix = Array(("{\\rtf1\\ansi\\mac\\deff0\\deftab720{\\fonttbl;}{\\f0\\fnil \\froman \\fswiss \\fmodern "
            + "\\fscript \\fdecor MS Sans SerifSymbolArialTimes New RomanCourier{\\colortbl\\red0\\green0\\blue0\r\n"
            + "\\par \\pard\\plain\\f0\\fs20\\b\\i\\u\\tab\\tx").utf8)
        var dictionary = [UInt8](repeating: 0, count: 4096)
        dictionary.replaceSubrange(0..<prefix.count, with: prefix)
        var write = prefix.count
        var out: [UInt8] = []
        out.reserveCapacity(min(rawSize, bytes.count * 9))   // the header's say-so, within what the input can make
        var index = 16
        while index < bytes.count {
            let control = bytes[index]
            index += 1
            for bit in 0..<8 {
                guard index < bytes.count else { break }
                if control & (1 << bit) == 0 {
                    let byte = bytes[index]
                    out.append(byte)
                    dictionary[write] = byte
                    write = (write + 1) % 4096
                    index += 1
                } else {
                    guard index + 1 < bytes.count else { return Data(out) }
                    let reference = Int(bytes[index]) << 8 | Int(bytes[index + 1])
                    index += 2
                    let offset = reference >> 4, length = (reference & 0xF) + 2
                    if offset == write { return Data(out) }   // the end marker
                    for i in 0..<length {
                        let byte = dictionary[(offset + i) % 4096]
                        out.append(byte)
                        dictionary[write] = byte
                        write = (write + 1) % 4096
                    }
                }
            }
        }
        return Data(out)
    }

    /// The HTML an RTF body wraps (`\fromhtml1`), as Outlook keeps HTML mail: the text of its `\*\htmltag` groups and
    /// the text outside `\htmlrtf` blocks. Nil if the RTF doesn't wrap HTML.
    public static func encapsulatedHTML(_ rtf: Data) -> String? {
        guard rtf.prefix(1024).range(of: Data("\\fromhtml".utf8)) != nil else { return nil }
        var walker = Walker(rtf, mode: .html)
        return walker.run()
    }

    /// The text of an RTF body: paragraphs as new lines, tables' cells by tabs, fonts, colours, pictures and other
    /// destinations left out. Nil if it isn't RTF.
    public static func text(_ rtf: Data) -> String? {
        guard rtf.prefix(5).elementsEqual(Array("{\\rtf".utf8)) else { return nil }
        var walker = Walker(rtf, mode: .text)
        return walker.run()
    }

    /// One pass over RTF, writing text.
    struct Walker {
        enum Mode { case html, text }

        struct Group {
            var skip = false          // a destination whose text isn't wanted
            var htmlTag = false       // a \*\htmltag group: its text is HTML
            var suppressed = false    // inside \htmlrtf ... \htmlrtf0
            var unicodeSkip = 1       // \ucN: bytes after \uN standing in for it
        }

        let bytes: [UInt8]
        let mode: Mode
        var out = ""
        var pending: [UInt8] = []     // 8-bit text, decoded in the document's codepage when something else comes
        var codepage = 1252
        var stack: [Group] = [Group()]
        var index = 0

        /// Destinations whose text is never body text.
        static let skipped: Set<String> = ["fonttbl", "colortbl", "stylesheet", "info", "pict", "object", "header",
                                           "footer", "headerl", "headerr", "headerf", "footerl", "footerr", "footerf",
                                           "listtable", "listoverridetable", "revtbl", "rsidtbl", "generator",
                                           "xmlnstbl", "themedata", "colorschememapping", "latentstyles",
                                           "datastore", "pgdsctbl", "filetbl", "mmathPr", "fldinst"]

        init(_ rtf: Data, mode: Mode) {
            bytes = [UInt8](rtf)
            self.mode = mode
        }

        var top: Group {
            get { stack[stack.count - 1] }
            set { stack[stack.count - 1] = newValue }
        }

        /// Whether text met now is written.
        var writing: Bool {
            let group = top
            if group.skip { return false }
            if mode == .html { return group.htmlTag || !group.suppressed }
            return true
        }

        mutating func flush() {
            guard !pending.isEmpty else { return }
            out += Text.decode(Data(pending), codepage: codepage)
            pending.removeAll()
        }

        mutating func emit(_ text: String) {
            guard writing else { return }
            flush()
            out += text
        }

        mutating func emitByte(_ byte: UInt8) {
            guard writing else { return }
            pending.append(byte)
        }

        mutating func run() -> String {
            while index < bytes.count {
                let byte = bytes[index]
                switch byte {
                case UInt8(ascii: "{"):
                    index += 1
                    // A group is a fresh copy of its parent's state; nesting is bounded by what the file holds, so the
                    // stack is too, and no recursion is used.
                    stack.append(top)
                    if index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "*") {
                        index += 2
                        while index < bytes.count, [0x20, 0x0D, 0x0A].contains(bytes[index]) { index += 1 }
                        var word = ""
                        if index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), isLetter(bytes[index + 1]) {
                            index += 1
                            word = controlWord().0
                        }
                        if mode == .html, word == "htmltag" {
                            top.htmlTag = true
                            top.skip = false
                        } else {
                            top.skip = true
                        }
                    }
                case UInt8(ascii: "}"):
                    index += 1
                    if stack.count > 1 { stack.removeLast() }
                case UInt8(ascii: "\\"):
                    index += 1
                    guard index < bytes.count else { break }
                    let next = bytes[index]
                    if isLetter(next) {
                        let (word, parameter) = controlWord()
                        handle(word, parameter)
                    } else {
                        index += 1
                        symbol(next)
                    }
                case 0x0D, 0x0A:
                    index += 1
                default:
                    index += 1
                    emitByte(byte)
                }
            }
            flush()
            return mode == .text ? out.trimmingCharacters(in: .whitespacesAndNewlines) : out
        }

        func isLetter(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
        }

        /// A control word from `index` (just after its backslash): its letters, and its number if it has one. The
        /// space that ends one is part of it.
        mutating func controlWord() -> (String, Int?) {
            let start = index
            while index < bytes.count, isLetter(bytes[index]), index - start < 32 { index += 1 }
            let word = String(decoding: bytes[start..<index], as: UTF8.self)
            var digits = ""
            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { digits = "-"; index += 1 }
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]), digits.count < 11 {
                digits.append(Character(Unicode.Scalar(bytes[index])))
                index += 1
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: " ") { index += 1 }
            return (word, Int(digits))
        }

        mutating func symbol(_ char: UInt8) {
            switch char {
            case UInt8(ascii: "'"):
                guard index + 1 < bytes.count,
                      let value = UInt8(String(decoding: bytes[index..<index + 2], as: UTF8.self), radix: 16)
                else { return }
                index += 2
                emitByte(value)
            case UInt8(ascii: "~"): emit("\u{00A0}")
            case UInt8(ascii: "_"): emit("\u{2011}")
            case UInt8(ascii: "-"): break                           // an optional hyphen
            case UInt8(ascii: "*"): top.skip = true                 // an ignorable destination not opening its group
            case 0x0D, 0x0A: emit(mode == .html ? "\r\n" : "\n")    // \ before a line break is \par
            default: emitByte(char)                                 // \\, \{, \}
            }
        }

        mutating func handle(_ word: String, _ parameter: Int?) {
            switch word {
            case "ansicpg": if let parameter, parameter > 0 { codepage = parameter }
            case "htmlrtf": top.suppressed = parameter != 0
            case "uc": top.unicodeSkip = max(0, min(parameter ?? 1, 8))
            case "u":
                guard var value = parameter else { return }
                if value < 0 { value += 65536 }
                emit(String(decoding: [UInt16(clamping: value)], as: UTF16.self))
                skipFallback(top.unicodeSkip)
            case "par", "line":
                if mode == .html, top.htmlTag || !top.suppressed { emit("\r\n") } else if mode == .text { emit("\n") }
            case "tab": emit("\t")
            case "cell": if mode == .text { emit("\t") }
            case "row": if mode == .text { emit("\n") }
            case "emdash": emit("\u{2014}")
            case "endash": emit("\u{2013}")
            case "bullet": emit("\u{2022}")
            case "lquote": emit("\u{2018}")
            case "rquote": emit("\u{2019}")
            case "ldblquote": emit("\u{201C}")
            case "rdblquote": emit("\u{201D}")
            case "bin":
                // Binary data of the given length follows: never text.
                index = min(bytes.count, index + max(0, parameter ?? 0))
            default:
                if Self.skipped.contains(word) { top.skip = true }
            }
        }

        /// The characters after \uN that stand in for it in readers without Unicode: \'hh counts as one.
        mutating func skipFallback(_ count: Int) {
            var left = count
            while left > 0, index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "{"), UInt8(ascii: "}"): return
                case UInt8(ascii: "\\"):
                    if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "'") { index += 4 }
                    else { return }
                default: index += 1
                }
                left -= 1
            }
        }
    }
}

/// HTML as plain text, for a message with only an HTML body: tags out, blocks as lines, entities decoded.
enum HTMLText {
    static func text(_ html: String) -> String {
        var text = html
        for pattern in ["(?is)<(script|style|head)\\b.*?</\\1\\s*>", "(?s)<!--.*?-->"] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</(p|div|h[1-6]|li|tr|table|blockquote)\\s*>", with: "\n",
                                         options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</t[dh]\\s*>", with: "\t", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        text = entities(text)
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "[ \\t\u{00A0}]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces) }
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let named: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
                                          "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’", "ldquo": "“",
                                          "rdquo": "”", "hellip": "…", "copy": "©", "reg": "®", "pound": "£",
                                          "euro": "€", "bull": "•", "middot": "·"]

    static func entities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let pattern = try! NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]{2,8});")
        var out = ""
        var last = text.startIndex
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let whole = Range(match.range, in: text), let nameRange = Range(match.range(at: 1), in: text) else { continue }
            let name = text[nameRange]
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
            } else {
                replacement = named[String(name)]
            }
            out += text[last..<whole.lowerBound]
            out += replacement ?? String(text[whole])
            last = whole.upperBound
        }
        return out + text[last...]
    }
}
