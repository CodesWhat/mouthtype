import AppKit
import MouthtypeCore

/// The font at the insertion point, which a formatted paste writes into its RTF. Everything in it comes from another app.
struct PasteStyle: Equatable, Sendable {
    static let sizes: ClosedRange<Double> = 6...144
    static let longestName = 100

    /// A name the RTF reader resolves, or nil to write the size alone.
    let font: String?
    let size: Double

    /// `name` and `family` are the face read from the field. A bold or italic one gives its family's regular face, so the
    /// whole paste doesn't take it on.
    init?(name: String?, family: String?, size: Double) {
        guard Self.sizes.contains(size) else { return nil }
        self.size = size
        font = Self.face(name: Self.usable(name), family: Self.usable(family))
    }

    /// ";" ends a font table entry.
    private static func usable(_ name: String?) -> String? {
        guard let name, !name.isEmpty, name.utf16.count <= longestName, !name.contains(";"),
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return name
    }

    private static func face(name: String?, family: String?) -> String? {
        guard let known = family ?? name, !known.contains("Emoji") else { return nil }
        let face = name ?? known
        // The system fonts' dot names: only these are known to read back as themselves.
        if known.hasPrefix(".") || face.hasPrefix(".") {
            switch known {
            case ".AppleSystemUIFont", ".SF NS": return ".AppleSystemUIFont"
            case ".AppleSystemUIFontMonospaced", ".SF NS Mono": return ".AppleSystemUIFontMonospaced"
            case ".New York": return ".NewYork-Regular"
            default: return known.hasPrefix(".SFNS-") ? ".AppleSystemUIFont" : nil
            }
        }
        // A font only the other app has: its family says the least about weight.
        guard let font = NSFont(name: face, size: 12) else { return known }
        let traits = font.fontDescriptor.symbolicTraits
        guard traits.contains(.bold) || traits.contains(.italic) else { return preferringFamily(font) }
        let regular = NSFontManager.shared.font(withFamily: font.familyName ?? known, traits: [], weight: 5, size: 12)
        return regular.map(preferringFamily) ?? known
    }

    /// Other apps know a family name better, but it is written only where the RTF reader gives back this same face.
    private static func preferringFamily(_ font: NSFont) -> String {
        guard let family = font.familyName else { return font.fontName }
        let rtf = "{\\rtf1\\ansi\\uc0{\\fonttbl\\f0\\fnil\\fcharset0 \(FormattedPaste.rtfEscaped(family));}\\f0 x}"
        let read = NSAttributedString(rtf: Data(rtf.utf8), documentAttributes: nil)
        return (read?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName == font.fontName ? family : font.fontName
    }
}

/// One paste with formatting: the same words as HTML, RTF and plain text. The RTF names the font and size of the text at the
/// insertion point when the field says what they are; a Cocoa text view would otherwise fill in Helvetica 12. The HTML names none,
/// since browsers and Electron apps fill in their own. No colour is written: a fixed one can turn unreadable when the
/// appearance changes (see docs/KNOWN-LIMITS.md).
struct FormattedPaste: Equatable, Sendable {
    /// The rendered words, with "• " or "1. " on list lines. What a plain-text field receives.
    var plain: String
    /// `plain` without the list markers, as a field that draws its own holds it. Nil when there is no list.
    var unmarked: String?
    /// There is a numbered list, whose numbers a field that draws its own lists doesn't hold.
    var numbered: Bool
    var html: String
    /// The field's font, set once it has been read. Only the RTF carries it.
    var style: PasteStyle?
    private var lines: [MarkdownDocument.Line]
    private var lead: String
    var rtf: String { Self.rtf(lines, lead: lead, style: style) }

    /// `before` is what spacing is decided from, against the rendered words: "**a**" pastes as "a". Nil means paste as
    /// plain text.
    static func make(original: String, before: TextBeforeCursor) -> FormattedPaste? {
        guard let document = MarkdownDocument.read(original) else { return nil }
        let words = document.plainText()
        var lead = ""
        if document.lines.first?.kind.isBlock == true {
            // A heading or a list begins on its own line, as "- " does in plain text.
            if case let .character(preceding) = before, !preceding.isNewline { lead = "\n" }
        } else {
            let spaced = Spacing.spaced(words, before: before)
            lead = String(String.UnicodeScalarView(spaced.unicodeScalars.dropLast(words.unicodeScalars.count)))
        }
        let plain = lead + words
        let unmarked = lead + document.plainText(markers: false)
        let numbered = document.lines.contains {
            if case .number = $0.kind { true } else { false }
        }
        return FormattedPaste(
            plain: plain, unmarked: unmarked == plain ? nil : unmarked, numbered: numbered, html: html(document.lines, lead: lead),
            lines: document.lines, lead: lead)
    }

    // MARK: HTML

    private typealias Line = MarkdownDocument.Line
    private typealias Span = MarkdownDocument.Span

    private static func html(_ lines: [Line], lead: String) -> String {
        var out = "<meta charset=\"utf-8\">"
        // HTML drops an ordinary leading space.
        out += lead == " " ? "&nbsp;" : lead == "\n" ? "<br>" : ""
        var blanks = 0
        var previousIsBlock: Bool?
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.kind == .blank {
                blanks += 1
                index += 1
                continue
            }
            // A block ends its own line; two runs of text need a break between them.
            let breaks: Int
            switch (previousIsBlock, line.kind.isBlock) {
            case (false, false): breaks = blanks + 1
            case (false, true): breaks = blanks == 0 ? 0 : blanks + 1
            default: breaks = blanks
            }
            out += String(repeating: "<br>", count: breaks)
            blanks = 0
            previousIsBlock = line.kind.isBlock
            switch line.kind {
            case .blank, .text:
                out += html(line.spans)
                index += 1
            case let .heading(level):
                out += "<h\(level)>\(html(line.spans))</h\(level)>"
                index += 1
            case .bullet, .number:
                let end = listEnd(lines, from: index)
                out += htmlList(lines[index..<end])
                index = end
            }
        }
        return out + String(repeating: "<br>", count: blanks)
    }

    /// One list: the items from `start` up to the next line that isn't one of its own. A top-level item of the other kind,
    /// or a number that doesn't follow on, starts another list.
    private static func listEnd(_ lines: [Line], from start: Int) -> Int {
        var top: Int?
        var numbered = false
        if case let .number(number, level: _) = lines[start].kind {
            top = number
            numbered = true
        }
        var end = start + 1
        while end < lines.count {
            switch lines[end].kind {
            case .bullet(level: 0):
                if numbered { return end }
            case let .number(number, level: 0):
                guard numbered, let previous = top, number == previous + 1 else { return end }
                top = number
            case .bullet, .number: break
            case .blank, .text, .heading: return end
            }
            end += 1
        }
        return end
    }

    private static func htmlList(_ items: ArraySlice<Line>) -> String {
        func tags(_ kind: MarkdownDocument.Kind) -> (open: String, close: String, level: Int) {
            guard case let .number(number, level) = kind else {
                if case let .bullet(level) = kind { return ("<ul>", "</ul>", level) }
                return ("<ul>", "</ul>", 0)
            }
            return (number == 1 ? "<ol>" : "<ol start=\"\(number)\">", "</ol>", level)
        }
        guard let first = items.first else { return "" }
        let outer = tags(first.kind)
        var out = outer.open
        var inner: String?
        for (offset, item) in items.enumerated() {
            let tag = tags(item.kind)
            if tag.level == 0 {
                if let close = inner { out += "</li>" + close }
                inner = nil
                if offset > 0 { out += "</li>" }
            } else if inner == nil {
                out += tag.open
                inner = tag.close
            } else {
                out += "</li>"
            }
            out += "<li>" + html(item.spans)
        }
        if let close = inner { out += "</li>" + close }
        return out + "</li>" + outer.close
    }

    private static func html(_ spans: [Span]) -> String {
        var out = ""
        var link: String?
        // HTML folds a run of spaces into one, so all but the first are kept as non-breaking.
        var afterSpace = true
        for span in spans {
            if span.link != link {
                if link != nil { out += "</a>" }
                if let address = span.link { out += "<a href=\"\(escaped(address))\">" }
                link = span.link
            }
            var words = ""
            for character in span.text {
                switch character {
                case " ":
                    words += afterSpace ? "&nbsp;" : " "
                    afterSpace = !afterSpace
                    continue
                case "\t": words += "&nbsp;&nbsp;&nbsp;&nbsp;"
                case "&": words += "&amp;"
                case "<": words += "&lt;"
                case ">": words += "&gt;"
                case "\"": words += "&quot;"
                default: words.append(character)
                }
                afterSpace = false
            }
            if span.code { words = "<code>\(words)</code>" }
            if span.italic { words = "<em>\(words)</em>" }
            if span.bold { words = "<strong>\(words)</strong>" }
            out += words
        }
        return link == nil ? out : out + "</a>"
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: RTF

    /// Each line is a paragraph, so the text reads line for line like `plain`. Lists use the list table Cocoa reads.
    private static func rtf(_ lines: [Line], lead: String, style: PasteStyle?) -> String {
        var lists: [String] = []
        var body = lead == " " ? " " : lead == "\n" ? "\\par\n" : ""
        var listEndIndex = 0
        var inList = false
        for (index, line) in lines.enumerated() {
            switch line.kind {
            case .blank, .text, .heading:
                if inList { body += "\\pard " }
                inList = false
                if case .heading = line.kind { body += "{\\b " + rtf(line.spans) + "}" } else { body += rtf(line.spans) }
            case let .bullet(level):
                if index >= listEndIndex {
                    listEndIndex = listEnd(lines, from: index)
                    lists.append(rtfList(lines[index..<listEndIndex], id: lists.count + 1))
                }
                inList = true
                body += rtfItem(line.spans, marker: "\\u8226 ", level: level, id: lists.count)
            case let .number(number, level):
                if index >= listEndIndex {
                    listEndIndex = listEnd(lines, from: index)
                    lists.append(rtfList(lines[index..<listEndIndex], id: lists.count + 1))
                }
                inList = true
                body += rtfItem(line.spans, marker: "\(number).", level: level, id: lists.count)
            }
            if index < lines.count - 1 { body += "\\par\n" }
        }
        var head = "{\\rtf1\\ansi\\ansicpg1252\\uc0\n"
        if let font = style?.font { head += "{\\fonttbl\\f0\\fnil\\fcharset0 \(rtfEscaped(font));}\n" }
        if !lists.isEmpty {
            head += "{\\*\\listtable" + lists.joined() + "}\n{\\*\\listoverridetable"
            for id in 1...lists.count { head += "{\\listoverride\\listid\(id)\\listoverridecount0\\ls\(id)}" }
            head += "}\n"
        }
        if let style {
            // Character formatting, so it carries through every paragraph. \fs counts half points.
            head += (style.font == nil ? "" : "\\f0") + "\\fs\(Int((style.size * 2).rounded())) "
        }
        return head + body + "}"
    }

    private static func rtfItem(_ spans: [Span], marker: String, level: Int, id: Int) -> String {
        "\\pard\\li\(720 * (level + 1))\\fi-360\\ls\(id)\\ilvl\(level) {\\listtext\\tab \(marker)\\tab }" + rtf(spans)
    }

    private static func rtfList(_ items: ArraySlice<Line>, id: Int) -> String {
        var out = "{\\list\\listtemplateid\(id)\\listhybrid"
        for level in 0...1 {
            var start: Int?
            for item in items {
                if case let .number(number, level: at) = item.kind, at == level {
                    start = number
                    break
                }
            }
            // A level with no items of its own takes the outer level's kind.
            if start == nil, case .number = items.first?.kind, !items.contains(where: { $0.kind == .bullet(level: level) }) { start = 1 }
            out += "{\\listlevel"
            if let start {
                out += "\\levelnfc0\\levelnfcn0\\levelstartat\(start){\\*\\levelmarker \\{decimal\\}.}"
                out += "{\\leveltext\\'02\\'0\(level).;}{\\levelnumbers\\'01;}"
            } else {
                out += "\\levelnfc23\\levelnfcn23\\levelstartat1{\\*\\levelmarker \\{disc\\}}{\\leveltext\\'01\\u8226 ;}{\\levelnumbers;}"
            }
            out += "\\fi-360\\li\(720 * (level + 1))}"
        }
        return out + "\\listid\(id)}"
    }

    private static func rtf(_ spans: [Span]) -> String {
        var out = ""
        var link: String?
        for span in spans {
            if span.link != link {
                if link != nil { out += "}}" }
                if let address = span.link { out += "{\\field{\\*\\fldinst{HYPERLINK \"\(rtfEscaped(address))\"}}{\\fldrslt " }
                link = span.link
            }
            let words = rtfEscaped(span.text)
            if span.bold || span.italic {
                out += "{" + (span.bold ? "\\b" : "") + (span.italic ? "\\i" : "") + " " + words + "}"
            } else {
                out += words
            }
        }
        return link == nil ? out : out + "}}"
    }

    fileprivate static func rtfEscaped(_ text: String) -> String {
        var out = ""
        for unit in text.utf16 {
            switch unit {
            case 0x5C, 0x7B, 0x7D: out += "\\" + String(UnicodeScalar(UInt8(unit)))
            case 0x09: out += "\\tab "
            case 0x20...0x7E: out += String(UnicodeScalar(UInt8(unit)))
            default: out += "\\u\(Int16(bitPattern: unit)) "
            }
        }
        return out
    }
}
