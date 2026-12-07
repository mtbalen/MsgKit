@_spi(MsgKit) import CfbKit
import Foundation

/// Outlook's RTF bodies: decompressing them (MS-OXRTFCP), taking out the HTML some of them wrap (MS-OXRTFEX), turning
/// the others into HTML, and their plain text. No AppKit: a small tokenizer that knows the control words bodies use.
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

    static func isRTF(_ data: Data) -> Bool { data.prefix(5).elementsEqual(Array("{\\rtf".utf8)) }

    /// The HTML an RTF body wraps (`\fromhtml1`), as Outlook keeps HTML mail: the text of its `\*\htmltag` groups and
    /// the text outside `\htmlrtf` blocks. Nil if the RTF doesn't wrap HTML.
    public static func encapsulatedHTML(_ rtf: Data) -> String? {
        guard isRTF(rtf), rtf.prefix(1024).range(of: Data("\\fromhtml".utf8)) != nil else { return nil }
        var walker = Walker(rtf, mode: .html)
        return walker.run()
    }

    /// An RTF body as HTML: the HTML it wraps if it wraps some, or else its own formatting converted (paragraphs and
    /// their alignment, bold, italic, underline, strikethrough, colours, links, tables). Nil if it isn't RTF.
    public static func html(_ rtf: Data) -> String? {
        guard isRTF(rtf) else { return nil }
        if let html = encapsulatedHTML(rtf) { return html }
        var converter = Converter(rtf)
        return converter.run()
    }

    /// The text of an RTF body: paragraphs as new lines, tables' cells by tabs, fonts, colours, pictures and other
    /// destinations left out. Nil if it isn't RTF.
    public static func text(_ rtf: Data) -> String? {
        guard isRTF(rtf) else { return nil }
        var walker = Walker(rtf, mode: .text)
        return walker.run()
    }

    /// Destinations whose text is never body text.
    static let skipped: Set<String> = ["fonttbl", "colortbl", "stylesheet", "info", "pict", "object", "header",
                                       "footer", "headerl", "headerr", "headerf", "footerl", "footerr", "footerf",
                                       "listtable", "listoverridetable", "revtbl", "rsidtbl", "generator",
                                       "xmlnstbl", "themedata", "colorschememapping", "latentstyles", "datastore",
                                       "pgdsctbl", "filetbl", "mmathPr", "fldinst", "footnote", "annotation",
                                       "atnid", "atnauthor", "bkmkstart", "bkmkend", "nonshppict", "shp"]

    /// RTF's tokens: groups, control words with their numbers, control symbols, and bytes of text (`\'hh` included).
    /// Line breaks in the source aren't text; `\bin` data is skipped.
    struct Tokenizer {
        enum Token { case open, close, word(String, Int?), symbol(UInt8), byte(UInt8) }

        let bytes: [UInt8]
        var index = 0

        init(_ data: Data) { bytes = [UInt8](data) }

        static func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte) || (0x41...0x5A).contains(byte) }

        mutating func next() -> Token? {
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                switch byte {
                case 0x7B: return .open
                case 0x7D: return .close
                case 0x0D, 0x0A: continue
                case 0x5C:
                    guard index < bytes.count else { return nil }
                    let next = bytes[index]
                    if Self.isLetter(next) {
                        let (word, parameter) = controlWord()
                        if word == "bin" {
                            // Binary data of the given length follows: never text.
                            index = min(bytes.count, index + max(0, parameter ?? 0))
                            continue
                        }
                        return .word(word, parameter)
                    }
                    index += 1
                    if next == 0x27 {   // \'hh
                        guard index + 1 < bytes.count,
                              let value = UInt8(String(decoding: bytes[index..<index + 2], as: UTF8.self), radix: 16)
                        else { continue }
                        index += 2
                        return .byte(value)
                    }
                    if next == 0x0D || next == 0x0A { return .word("par", nil) }   // \ before a line break
                    if next == 0x5C || next == 0x7B || next == 0x7D { return .byte(next) }
                    return .symbol(next)
                default:
                    return .byte(byte)
                }
            }
            return nil
        }

        /// A control word from `index` (just after its backslash): its letters, and its number if it has one. The space
        /// that ends one is part of it.
        mutating func controlWord() -> (String, Int?) {
            let start = index
            while index < bytes.count, Self.isLetter(bytes[index]), index - start < 32 { index += 1 }
            let word = String(decoding: bytes[start..<index], as: UTF8.self)
            var digits = ""
            if index < bytes.count, bytes[index] == 0x2D { digits = "-"; index += 1 }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]), digits.count < 11 {
                digits.append(Character(Unicode.Scalar(bytes[index])))
                index += 1
            }
            if index < bytes.count, bytes[index] == 0x20 { index += 1 }
            return (word, Int(digits))
        }

        /// The characters after \uN that stand in for it in readers without Unicode: \'hh counts as one.
        mutating func skipFallback(_ count: Int) {
            var left = count
            while left > 0, index < bytes.count {
                switch bytes[index] {
                case 0x7B, 0x7D: return
                case 0x5C:
                    guard index + 1 < bytes.count, bytes[index + 1] == 0x27 else { return }
                    index += 4
                default: index += 1
                }
                left -= 1
            }
        }
    }

    /// A \uN's character: N is a signed 16-bit number.
    static func unicode(_ value: Int) -> String {
        let unit = UInt16(truncatingIfNeeded: value < 0 ? value + 65536 : value)
        return String(decoding: [unit], as: UTF16.self)
    }

    /// One pass over RTF, writing the HTML it wraps or its plain text.
    struct Walker {
        enum Mode { case html, text }

        struct Group {
            var skip = false          // a destination whose text isn't wanted
            var htmlTag = false       // a \*\htmltag group: its text is HTML
            var suppressed = false    // inside \htmlrtf ... \htmlrtf0
            var unicodeSkip = 1       // \ucN: bytes after \uN standing in for it
        }

        var tokens: Tokenizer
        let mode: Mode
        var out = ""
        var pending: [UInt8] = []     // 8-bit text, decoded in the document's codepage when something else comes
        var codepage = 1252
        var stack = [Group()]
        var awaitingDestination = false

        init(_ rtf: Data, mode: Mode) {
            tokens = Tokenizer(rtf)
            self.mode = mode
        }

        var top: Group {
            get { stack[stack.count - 1] }
            set { stack[stack.count - 1] = newValue }
        }

        /// Whether text met now is written.
        var writing: Bool {
            if top.skip { return false }
            return mode == .text || top.htmlTag || !top.suppressed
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

        mutating func run() -> String {
            while let token = tokens.next() {
                let destination = awaitingDestination
                awaitingDestination = false
                switch token {
                case .open:
                    // A group starts as a copy of its parent's state; the stack is an array, so nesting costs no
                    // recursion.
                    stack.append(top)
                case .close:
                    if stack.count > 1 { stack.removeLast() }
                case .symbol(0x2A):   // \*: an ignorable destination, unless it's one this mode reads
                    top.skip = true
                    awaitingDestination = true
                case .symbol(let char):
                    switch char {
                    case 0x7E: emit("\u{00A0}")   // \~
                    case 0x5F: emit("\u{2011}")   // \_
                    default: break                // \- an optional hyphen, and others
                    }
                case .byte(let byte):
                    if writing { pending.append(byte) }
                case .word(let word, let parameter):
                    if destination, mode == .html, word == "htmltag" {
                        top.skip = false
                        top.htmlTag = true
                        continue
                    }
                    handle(word, parameter)
                }
            }
            flush()
            return mode == .text ? out.trimmingCharacters(in: .whitespacesAndNewlines) : out
        }

        mutating func handle(_ word: String, _ parameter: Int?) {
            switch word {
            case "ansicpg": if let parameter, parameter > 0 { codepage = parameter }
            case "htmlrtf": top.suppressed = parameter != 0
            case "uc": top.unicodeSkip = max(0, min(parameter ?? 1, 8))
            case "u":
                guard let parameter else { return }
                emit(RTF.unicode(parameter))
                tokens.skipFallback(top.unicodeSkip)
            case "par", "line": emit(mode == .html ? "\r\n" : "\n")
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
            default: if RTF.skipped.contains(word) { top.skip = true }
            }
        }
    }

    /// RTF turned into HTML: paragraphs, alignment, character formatting, colours, links and tables.
    struct Converter {
        struct Style: Equatable {
            var bold = false, italic = false, underline = false, strike = false
            var color: Int?
        }

        struct Group {
            var skip = false
            var instruction = false   // a field's instruction (\*\fldinst): read for its link, not shown
            var colorTable = false
            var style = Style()
            var inTable = false
            var align: String?
            var unicodeSkip = 1
            var closesLink = false
        }

        var tokens: Tokenizer
        var out = ""
        var pending: [UInt8] = []
        var codepage = 1252
        var stack = [Group()]
        var awaitingDestination = false
        var colors: [String?] = []
        var color = (red: 0, green: 0, blue: 0, set: false)
        var instruction = ""
        var openStyle: Style?
        var paragraphOpen = false, tableOpen = false, rowOpen = false, cellOpen = false

        init(_ rtf: Data) { tokens = Tokenizer(rtf) }

        var top: Group {
            get { stack[stack.count - 1] }
            set { stack[stack.count - 1] = newValue }
        }

        static func escape(_ text: String) -> String {
            var out = ""
            for char in text {
                switch char {
                case "&": out += "&amp;"
                case "<": out += "&lt;"
                case ">": out += "&gt;"
                case "\"": out += "&quot;"
                case "\t": out += "&emsp;"
                default: out.append(char)
                }
            }
            return out
        }

        /// Pending bytes as text, where text goes: shown, or into a field's instruction.
        mutating func flush() {
            guard !pending.isEmpty else { return }
            let text = Text.decode(Data(pending), codepage: codepage)
            pending.removeAll()
            write(text)
        }

        mutating func write(_ text: String) {
            guard !text.isEmpty else { return }
            if top.instruction { instruction += text; return }
            guard !top.skip else { return }
            block()
            styleRun()
            out += Self.escape(text)
        }

        mutating func emit(_ text: String) {
            flush()
            write(text)
        }

        /// Opens what text needs round it: a table's cell, or a paragraph (closing a table that's ended).
        mutating func block() {
            if top.inTable {
                if paragraphOpen { closeParagraph() }
                if !tableOpen { out += "<table border=\"1\" cellspacing=\"0\" cellpadding=\"4\">"; tableOpen = true }
                if !rowOpen { out += "<tr>"; rowOpen = true }
                if !cellOpen { out += "<td>"; cellOpen = true }
            } else {
                if tableOpen { closeTable() }
                if !paragraphOpen {
                    out += top.align.map { "<p style=\"text-align:\($0)\">" } ?? "<p>"
                    paragraphOpen = true
                }
            }
        }

        mutating func styleRun() {
            guard openStyle != top.style else { return }
            closeStyle()
            let style = top.style
            if style.bold { out += "<b>" }
            if style.italic { out += "<i>" }
            if style.underline { out += "<u>" }
            if style.strike { out += "<s>" }
            if let index = style.color, index < colors.count, let color = colors[index] {
                out += "<span style=\"color:\(color)\">"
            }
            openStyle = style
        }

        mutating func closeStyle() {
            guard let style = openStyle else { return }
            if let index = style.color, index < colors.count, colors[index] != nil { out += "</span>" }
            if style.strike { out += "</s>" }
            if style.underline { out += "</u>" }
            if style.italic { out += "</i>" }
            if style.bold { out += "</b>" }
            openStyle = nil
        }

        mutating func closeParagraph() {
            closeStyle()
            if paragraphOpen { out += "</p>" }
            paragraphOpen = false
        }

        mutating func closeTable() {
            closeStyle()
            if cellOpen { out += "</td>" }
            if rowOpen { out += "</tr>" }
            if tableOpen { out += "</table>" }
            (cellOpen, rowOpen, tableOpen) = (false, false, false)
        }

        mutating func run() -> String {
            while let token = tokens.next() {
                let destination = awaitingDestination
                awaitingDestination = false
                switch token {
                case .open:
                    flush()
                    var group = top
                    group.closesLink = false
                    stack.append(group)
                case .close:
                    flush()
                    if stack.count > 1 {
                        let closed = stack.removeLast()
                        if closed.colorTable, !top.colorTable { pushColor(end: true) }
                        if closed.closesLink { closeStyle(); out += "</a>" }
                    }
                case .symbol(0x2A):
                    top.skip = true
                    awaitingDestination = true
                case .symbol(let char):
                    if char == 0x7E { emit("\u{00A0}") } else if char == 0x5F { emit("\u{2011}") }
                case .byte(let byte):
                    if top.colorTable {
                        if byte == 0x3B { pushColor(end: false) }   // ";" ends a colour
                    } else {
                        pending.append(byte)
                    }
                case .word(let word, let parameter):
                    _ = destination
                    if word == "fldinst" {   // with \* or without, as older writers have it
                        flush()
                        top.skip = false
                        top.instruction = true
                        instruction = ""
                        continue
                    }
                    handle(word, parameter)
                }
            }
            flush()
            closeStyle()
            if tableOpen { closeTable() }
            closeParagraph()
            return "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"></head><body>" + out + "</body></html>"
        }

        mutating func pushColor(end: Bool) {
            if end && !color.set { return }
            colors.append(color.set ? String(format: "#%02x%02x%02x", color.red, color.green, color.blue) : nil)
            color = (0, 0, 0, false)
        }

        mutating func handle(_ word: String, _ parameter: Int?) {
            let on = parameter.map { $0 != 0 } ?? true
            switch word {
            case "ansicpg": if let parameter, parameter > 0 { codepage = parameter }
            case "uc": top.unicodeSkip = max(0, min(parameter ?? 1, 8))
            case "u":
                guard let parameter else { return }
                emit(RTF.unicode(parameter))
                tokens.skipFallback(top.unicodeSkip)
            case "colortbl":
                top.colorTable = true
                top.skip = true
            case "red", "green", "blue":
                guard top.colorTable else { return }
                let value = max(0, min(parameter ?? 0, 255))
                if word == "red" { color.red = value } else if word == "green" { color.green = value } else { color.blue = value }
                color.set = true
            case "b": flush(); top.style.bold = on
            case "i": flush(); top.style.italic = on
            case "ul": flush(); top.style.underline = on
            case "ulnone": flush(); top.style.underline = false
            case "strike": flush(); top.style.strike = on
            case "cf": flush(); top.style.color = parameter.flatMap { $0 > 0 ? $0 : nil }
            case "plain": flush(); top.style = Style()
            case "pard":
                flush()
                top.inTable = false
                top.align = nil
            case "intbl": flush(); top.inTable = true
            case "qc": top.align = "center"
            case "qr": top.align = "right"
            case "qj": top.align = "justify"
            case "ql": top.align = nil
            case "par":
                flush()
                guard !top.skip, !top.instruction else { return }
                if top.inTable {
                    block()
                    out += "<br>"
                } else {
                    if !paragraphOpen { block(); out += "<br>" }
                    closeParagraph()
                }
            case "line":
                flush()
                guard !top.skip, !top.instruction else { return }
                block()
                out += "<br>"
            case "cell":
                flush()
                guard !top.skip else { return }
                top.inTable = true
                block()
                closeStyle()
                out += "</td>"
                cellOpen = false
            case "row":
                flush()
                guard !top.skip, tableOpen else { return }
                closeStyle()
                if cellOpen { out += "</td>"; cellOpen = false }
                if rowOpen { out += "</tr>"; rowOpen = false }
            case "fldrslt":
                flush()
                if let url = Self.link(instruction), !top.skip {
                    block()
                    closeStyle()
                    out += "<a href=\"\(Self.escape(url))\">"
                    top.closesLink = true
                }
                instruction = ""
            case "tab": emit("\t")
            case "emdash": emit("\u{2014}")
            case "endash": emit("\u{2013}")
            case "bullet": emit("\u{2022}")
            case "lquote": emit("\u{2018}")
            case "rquote": emit("\u{2019}")
            case "ldblquote": emit("\u{201C}")
            case "rdblquote": emit("\u{201D}")
            default: if RTF.skipped.contains(word) { flush(); top.skip = true }
            }
        }

        /// A HYPERLINK field's address, if it's a web or mail one: nothing else is linked.
        static func link(_ instruction: String) -> String? {
            let pattern = try! NSRegularExpression(pattern: "HYPERLINK\\s+\"([^\"]+)\"")
            guard let match = pattern.firstMatch(in: instruction, range: NSRange(instruction.startIndex..., in: instruction)),
                  let range = Range(match.range(at: 1), in: instruction) else { return nil }
            let url = String(instruction[range])
            let lower = url.lowercased()
            return ["http://", "https://", "mailto:"].contains(where: lower.hasPrefix) ? url : nil
        }
    }
}
