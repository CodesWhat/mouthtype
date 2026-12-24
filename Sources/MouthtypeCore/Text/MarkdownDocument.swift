import Foundation

/// The little Markdown a paste can carry as formatting: bold, italic, inline code, links, headings, bulleted and numbered
/// lists with one nested level, and line breaks. Anything else stays as typed.
///
/// Written for dictated text, so it is stricter than CommonMark, which reads `__init__` as bold, a single "- 5 degrees"
/// as a list and "src/*.c to dst/*." as italic. Emphasis never crosses a line. Every pass is linear, or capped, so
/// unclosed markers can't pile up into a slow take.
public struct MarkdownDocument: Equatable, Sendable {
    public struct Span: Equatable, Sendable {
        public var text: String
        public var bold = false
        public var italic = false
        public var code = false
        public var link: String?

        public init(_ text: String, bold: Bool = false, italic: Bool = false, code: Bool = false, link: String? = nil) {
            self.text = text
            self.bold = bold
            self.italic = italic
            self.code = code
            self.link = link
        }

        fileprivate var isPlain: Bool { !bold && !italic && !code && link == nil }
    }

    public enum Kind: Equatable, Sendable {
        case blank
        case text
        case heading(Int)
        case bullet(level: Int)
        case number(Int, level: Int)

        /// A heading or a list item, which starts a block of its own.
        public var isBlock: Bool {
            switch self {
            case .blank, .text: false
            case .heading, .bullet, .number: true
            }
        }
    }

    /// One line of the source, so line breaks and blank lines come through as they were.
    public struct Line: Equatable, Sendable {
        public var kind: Kind
        public var spans: [Span]

        public init(_ kind: Kind, _ spans: [Span] = []) {
            self.kind = kind
            self.spans = spans
        }
    }

    public let lines: [Line]

    /// The longest text that is read, in UTF-8 bytes. A longer take pastes plain rather than hold up the paste. About
    /// 3,500 English words.
    public static let byteLimit = 20_000

    /// Nil when there is no supported formatting, or the text is over `byteLimit`.
    public static func read(_ text: String) -> MarkdownDocument? {
        guard text.utf8.count <= byteLimit,
            text.utf8.contains(where: {
                $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "`")
                    || $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: "#") || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".")
            })
        else { return nil }
        let lines = Self.lines(of: text)
        let formatted = lines.contains { $0.kind.isBlock || $0.spans.contains { !$0.isPlain } }
        return formatted ? MarkdownDocument(lines: lines) : nil
    }

    /// The words without their Markdown symbols. With `markers`, list lines start with "• " or "1. ", nested ones indented;
    /// without, they are what a field that draws its own list markers holds.
    public func plainText(markers: Bool = true) -> String {
        lines.map { line in
            let words = line.spans.map(\.text).joined()
            guard markers else { return words }
            switch line.kind {
            case .blank, .text, .heading: return words
            case let .bullet(level): return String(repeating: "  ", count: level) + "• " + words
            case let .number(number, level): return String(repeating: "  ", count: level) + "\(number). " + words
            }
        }.joined(separator: "\n")
    }

    // MARK: Lines and blocks

    private struct Item {
        var indent: Int
        var number: Int?
        var content: Substring
    }

    private static func lines(of text: String) -> [Line] {
        let source = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // Lines of a fenced code block, fences included, are typed as they are.
        var fence: Character?
        var literal = [Bool](repeating: false, count: source.count)
        for (index, line) in source.enumerated() {
            let trimmed = line.drop(while: { $0 == " " })
            let marker = trimmed.first
            let fences = (marker == "`" || marker == "~") && trimmed.prefix(while: { $0 == marker }).count >= 3
            if let open = fence {
                literal[index] = true
                if fences, marker == open { fence = nil }
            } else if fences {
                literal[index] = true
                fence = marker
            }
        }

        var out: [Line] = []
        out.reserveCapacity(source.count)
        var index = 0
        while index < source.count {
            let line = source[index]
            if line.allSatisfy(\.isWhitespace) {
                out.append(Line(.blank))
                index += 1
            } else if literal[index] {
                out.append(Line(.text, [Span(String(line))]))
                index += 1
            } else if let first = item(line), first.indent == 0 {
                index = appendList(from: index, source: source, literal: literal, to: &out)
            } else if let heading = heading(line) {
                out.append(Line(.heading(heading.level), inline(heading.content)))
                index += 1
            } else if line.hasPrefix("    ") || line.hasPrefix("\t") {
                out.append(Line(.text, [Span(String(line))]))
                index += 1
            } else {
                out.append(Line(.text, inline(line)))
                index += 1
            }
        }
        return out
    }

    private static func heading(_ line: Substring) -> (level: Int, content: Substring)? {
        let level = line.prefix(7).prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level) else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        let content = rest.drop(while: { $0 == " " })
        return content.isEmpty ? nil : (level, content)
    }

    /// "- item", "* item" or "1. item", with its indent in columns. A rule ("- - -") is not an item.
    private static func item(_ line: Substring) -> Item? {
        var indent = 0
        var rest = line
        while let first = rest.first, first == " " || first == "\t" {
            indent += first == "\t" ? 4 : 1
            rest = rest.dropFirst()
        }
        var number: Int?
        if rest.hasPrefix("- ") || rest.hasPrefix("* ") {
            if rest.allSatisfy({ $0 == "-" || $0 == "*" || $0 == " " }) { return nil }
            rest = rest.dropFirst(2)
        } else {
            let digits = rest.prefix(10).prefix(while: { $0.isASCII && $0.isNumber })
            // "007. " isn't an item: a list would count it as 7.
            guard (1...9).contains(digits.count), digits.count == 1 || digits.first != "0",
                rest.dropFirst(digits.count).hasPrefix(". ")
            else { return nil }
            number = Int(digits)
            rest = rest.dropFirst(digits.count + 2)
        }
        let content = rest.drop(while: { $0 == " " })
        return content.isEmpty ? nil : Item(indent: indent, number: number, content: content)
    }

    /// Takes the run of item lines starting at `start`: top-level items of one kind, numbered ones counting up by one, each
    /// with its nested items. A run of one line isn't a list, and a second level of nesting leaves the whole run as typed.
    private static func appendList(from start: Int, source: [Substring], literal: [Bool], to out: inout [Line]) -> Int {
        var items: [(item: Item, level: Int)] = []
        var childIndent: Int?
        var top: Int?
        var child: Item?
        var tooDeep = false
        var end = start
        while end < source.count, !literal[end], let next = item(source[end]) {
            if next.indent == 0 {
                if let first = items.first?.item {
                    guard (first.number == nil) == (next.number == nil) else { break }
                    if let number = next.number, number != (top ?? 0) + 1 { break }
                }
                top = next.number
                child = nil
                items.append((next, 0))
            } else {
                guard !items.isEmpty, next.indent >= 2 else { break }
                if let childIndent, next.indent != childIndent {
                    tooDeep = tooDeep || next.indent > childIndent
                    if next.indent < childIndent { break }
                } else {
                    childIndent = next.indent
                }
                if let child {
                    guard (child.number == nil) == (next.number == nil) else { break }
                    if let number = next.number, let last = child.number, number != last + 1 { break }
                }
                child = next
                items.append((next, 1))
            }
            end += 1
        }
        guard items.count >= 2, !tooDeep else {
            // As typed, with the inline formatting each line carries.
            let count = max(1, end - start)
            for line in source[start..<start + count] { out.append(Line(.text, inline(line))) }
            return start + count
        }
        for (item, level) in items {
            out.append(Line(item.number.map { .number($0, level: level) } ?? .bullet(level: level), inline(item.content)))
        }
        return end
    }

    // MARK: Inline

    /// A piece of one line: text, something already settled (code, a link), or a run of `*` or `_` that may pair up.
    private enum Piece {
        case text(Range<Int>)
        case spans([Span])
        case delimiter(Range<Int>, Character)
    }

    private static func inline(_ line: Substring) -> [Span] {
        guard line.utf8.contains(where: { $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "`") || $0 == UInt8(ascii: "[") })
        else { return [Span(String(line))] }
        let characters = Array(line)
        return spans(characters, 0..<characters.count, links: true)
    }

    /// The formatted spans of `range`. `links` is off inside a link's own text, so links don't nest.
    private static func spans(_ c: [Character], _ range: Range<Int>, links: Bool) -> [Span] {
        let pieces = pieces(c, range, links: links)
        // Which delimiter pieces pair, as CommonMark does: a closer takes the nearest opener of its own mark and length,
        // and openers left between them are text. Each opener is pushed and popped once. Stricter than CommonMark, because
        // losing a character that was said is worse than missing some formatting: a pair needs a letter or digit inside it
        // and the same brackets around both ends, so "(*) and (*)", "***-***" and "(*fn)(void*)" stay as typed.
        var open: [(piece: Int, key: String, end: Int, bracket: Int)] = []
        var waiting: [String: [Int]] = [:]
        var lastSpace = -1
        var lastWord = -1
        // The brackets still open, innermost last, by where each one is. A stray closer goes on too and never comes off.
        var unclosed: [(at: Int, close: Character?)] = []
        var scanned = range.lowerBound
        var pairs: [Int: Int] = [:]
        var closers: Set<Int> = []
        for (index, piece) in pieces.enumerated() {
            guard case let .delimiter(run, mark) = piece else { continue }
            while scanned < run.lowerBound {
                let character = c[scanned]
                if character.isWhitespace {
                    lastSpace = scanned
                } else if isWord(character) {
                    lastWord = scanned
                } else if let close = brackets[character] {
                    unclosed.append((scanned, close))
                } else if closingBrackets.contains(character) {
                    if unclosed.last?.close == character {
                        unclosed.removeLast()
                    } else if !(character == ")" && endsListMarker(c, scanned, range)) {
                        unclosed.append((scanned, nil))
                    }
                }
                scanned += 1
            }
            let previous = run.lowerBound > range.lowerBound ? c[run.lowerBound - 1] : nil
            let next = run.upperBound < range.upperBound ? c[run.upperBound] : nil
            // "(*)", "'_'": the marker is the thing being talked about.
            if isWrapped(previous, next) { continue }
            let key = "\(mark)\(run.count)"
            let bracket = unclosed.last?.at ?? -1
            if canClose(previous, next, mark, run.count), let position = waiting[key]?.last {
                let opener = open[position]
                // "__init__" is a name, so underscores only make bold around more than one word.
                if lastWord >= opener.end, bracket == opener.bracket, mark != "_" || run.count < 2 || lastSpace >= opener.end {
                    pairs[opener.piece] = index
                    closers.insert(index)
                    while open.count > position {
                        let dropped = open.removeLast()
                        waiting[dropped.key]?.removeLast()
                    }
                    continue
                }
            }
            let after = run.upperBound + 1 < range.upperBound ? c[run.upperBound + 1] : nil
            if canOpen(previous, next, after, mark, run.count) {
                waiting[key, default: []].append(open.count)
                open.append((index, key, run.upperBound, bracket))
            }
        }

        var out: [Span] = []
        var bold = 0
        var italic = 0
        var text = ""
        func flush() {
            guard !text.isEmpty else { return }
            out.append(Span(text, bold: bold > 0, italic: italic > 0))
            text = ""
        }
        var closing: [Int: Int] = [:]
        for (index, piece) in pieces.enumerated() {
            switch piece {
            case let .text(run):
                text.append(contentsOf: c[run])
            case let .spans(settled):
                flush()
                for var span in settled {
                    span.bold = span.bold || bold > 0
                    span.italic = span.italic || italic > 0
                    out.append(span)
                }
            case let .delimiter(run, _):
                if let closer = pairs[index] {
                    flush()
                    if run.count >= 2 { bold += 1 }
                    if run.count != 2 { italic += 1 }
                    closing[closer] = run.count
                } else if closers.contains(index), let length = closing[index] {
                    flush()
                    if length >= 2 { bold -= 1 }
                    if length != 2 { italic -= 1 }
                } else {
                    text.append(contentsOf: c[run])
                }
            }
        }
        flush()
        return out
    }

    private static func pieces(_ c: [Character], _ range: Range<Int>, links: Bool) -> [Piece] {
        // Where each length of backtick run starts, and where each "[" or "]" is, found once.
        var ticks: [Int: [Int]] = [:]
        var brackets: [Int] = []
        // Where each "(" closes. An address has no spaces, so a space forgets the ones still open.
        var closing: [Int: Int] = [:]
        var parentheses: [Int] = []
        var scan = range.lowerBound
        while scan < range.upperBound {
            if c[scan] == "`" {
                var end = scan + 1
                while end < range.upperBound, c[end] == "`" { end += 1 }
                ticks[end - scan, default: []].append(scan)
                scan = end
            } else {
                if c[scan] == "[" || c[scan] == "]" {
                    brackets.append(scan)
                } else if c[scan] == "(" {
                    parentheses.append(scan)
                } else if c[scan] == ")" {
                    if let opened = parentheses.popLast() { closing[opened] = scan }
                } else if c[scan].isWhitespace {
                    parentheses.removeAll(keepingCapacity: true)
                }
                scan += 1
            }
        }
        var nextTick: [Int: Int] = [:]
        var nextBracket = 0

        var pieces: [Piece] = []
        var index = range.lowerBound
        var literalStart = index
        func take(_ piece: Piece?, to end: Int) {
            if let piece {
                if literalStart < index { pieces.append(.text(literalStart..<index)) }
                pieces.append(piece)
                literalStart = end
            }
            index = end
        }
        while index < range.upperBound {
            let character = c[index]
            if character == "`" {
                var end = index + 1
                while end < range.upperBound, c[end] == "`" { end += 1 }
                let length = end - index
                let starts = ticks[length] ?? []
                var at = nextTick[length] ?? 0
                while at < starts.count, starts[at] < end { at += 1 }
                nextTick[length] = at
                // Three or more are a fence, not inline code, and code doesn't start or end with a space.
                if length <= 2, at < starts.count, starts[at] > end, !c[end].isWhitespace, !c[starts[at] - 1].isWhitespace {
                    let close = starts[at]..<starts[at] + length
                    if standsAsCode(c, index..<end, range, opening: true), standsAsCode(c, close, range, opening: false),
                        c[end..<close.lowerBound].contains(where: isWord)
                    {
                        take(.spans([Span(String(c[end..<close.lowerBound]), code: true)]), to: close.upperBound)
                    } else {
                        // A pair that isn't code, like "`*`", stays as typed, and what is inside it isn't a marker.
                        take(nil, to: close.upperBound)
                    }
                } else {
                    take(nil, to: end)
                }
            } else if character == "[", links {
                while nextBracket < brackets.count, brackets[nextBracket] <= index { nextBracket += 1 }
                if nextBracket < brackets.count, c[brackets[nextBracket]] == "]",
                    let link = link(c, open: index, close: brackets[nextBracket], closing: closing)
                {
                    let whole = index..<link.end
                    // An image, a label with nothing to read, or an address that isn't web or mail, stays as typed.
                    if index > range.lowerBound, c[index - 1] == "!" {
                        take(nil, to: whole.upperBound)
                    } else if c[index + 1..<brackets[nextBracket]].contains(where: isWord), let address = encodedAddress(link.address) {
                        let label = spans(c, index + 1..<brackets[nextBracket], links: false).map { span in
                            var span = span
                            span.link = address
                            return span
                        }
                        take(.spans(label), to: whole.upperBound)
                    } else {
                        take(nil, to: whole.upperBound)
                    }
                } else {
                    take(nil, to: index + 1)
                }
            } else if character == "*" || character == "_" {
                var end = index + 1
                while end < range.upperBound, c[end] == character { end += 1 }
                if end - index <= (character == "*" ? 3 : 2) {
                    take(.delimiter(index..<end, character), to: end)
                } else {
                    take(nil, to: end)
                }
            } else if (character == "h" || character == "m") && startsAddress(c, at: index, range) {
                // A bare address is text: its underscores and stars aren't markers. Closing punctuation isn't part of it.
                var end = index
                while end < range.upperBound, !c[end].isWhitespace { end += 1 }
                while end > index + 1, "*_`.,;:!?)]}\"'".contains(c[end - 1]) { end -= 1 }
                take(nil, to: end)
            } else {
                index += 1
            }
        }
        if literalStart < range.upperBound { pieces.append(.text(literalStart..<range.upperBound)) }
        return pieces
    }

    private static func startsAddress(_ c: [Character], at index: Int, _ range: Range<Int>) -> Bool {
        if index > range.lowerBound, c[index - 1].isLetter || c[index - 1].isNumber { return false }
        let head = String(c[index..<min(index + 8, range.upperBound)]).lowercased()
        return head.hasPrefix("http://") || head.hasPrefix("https://") || head.hasPrefix("mailto:")
    }

    /// "](address)" after a label. The address has no spaces, and any parentheses in it balance.
    private static func link(_ c: [Character], open: Int, close: Int, closing: [Int: Int]) -> (address: String, end: Int)? {
        guard close > open + 1, let last = closing[close + 1] else { return nil }
        return (String(c[close + 2..<last]), last + 1)
    }

    /// The address a link carries in HTML and RTF, all in ASCII, because an RTF reader cuts one off at the first other
    /// character. Nil leaves the link as typed: not web or mail, something that would need escaping inside RTF, or a host
    /// name with no punycode form.
    private static func encodedAddress(_ address: String) -> String? {
        let schemes = ["http://", "https://", "mailto:"]
        guard let scheme = schemes.first(where: address.lowercased().hasPrefix), address.count > scheme.count,
            !address.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || "\"<>\\{}".unicodeScalars.contains($0) })
        else { return nil }
        let head = String(address.prefix(scheme.count))
        let rest = address.dropFirst(scheme.count)
        if scheme == "mailto:" {
            let query = rest.firstIndex(of: "?") ?? rest.endIndex
            var recipients: [String] = []
            for recipient in rest[..<query].split(separator: ",", omittingEmptySubsequences: false) {
                guard let at = recipient.lastIndex(of: "@") else {
                    recipients.append(percentEncoded(recipient))
                    continue
                }
                guard let domain = punycode(recipient[recipient.index(after: at)...]) else { return nil }
                recipients.append(percentEncoded(recipient[...at]) + domain)
            }
            return head + recipients.joined(separator: ",") + percentEncoded(rest[query...])
        }
        let authority = rest[..<(rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex)]
        let hostStart = authority.lastIndex(of: "@").map(authority.index(after:)) ?? authority.startIndex
        let hostEnd = authority[hostStart...].lastIndex(of: ":") ?? authority.endIndex
        guard let host = punycode(authority[hostStart..<hostEnd]) else { return nil }
        return head + percentEncoded(rest[..<hostStart]) + host + percentEncoded(rest[hostEnd...])
    }

    private static func punycode(_ host: Substring) -> String? {
        if host.utf8.allSatisfy({ $0 < 0x80 }) { return String(host) }
        guard let encoded = URLComponents(string: "https://\(host)/")?.encodedHost,
            encoded.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) })
        else { return nil }
        return encoded
    }

    /// Percent-encodes what an address can't hold as it is. An existing "%C3" is left alone.
    private static func percentEncoded(_ text: Substring) -> String {
        let bytes = Array(text.utf8)
        var out = ""
        for (index, byte) in bytes.enumerated() {
            let character = Character(UnicodeScalar(byte))
            let escape =
                byte == UInt8(ascii: "%") && index + 2 < bytes.count
                && bytes[index + 1...index + 2].allSatisfy({ Character(UnicodeScalar($0)).isHexDigit })
            if escape || (byte < 0x80 && (character.isLetter || character.isNumber || "-._~:/?#[]@!$&'()*+,;=".contains(character))) {
                out.append(character)
            } else {
                out += byte < 0x10 ? "%0" : "%"
                out += String(byte, radix: 16, uppercase: true)
            }
        }
        return out
    }

    private static let openers: Set<Character> = [
        "(", "[", "{", "\"", "'", "“", "‘", "«", "—", "–", "-", ":", "¿", "¡",
        "。", "、", "，", "！", "？", "：", "；", "（", "「", "『", "【", "《", "〈", "［", "｛", "〔",
    ]
    private static let closers: Set<Character> = [
        ".", ",", ";", ":", "!", "?", ")", "]", "}", "\"", "'", "”", "’", "»", "—", "–", "-", "…",
        "。", "、", "，", "！", "？", "：", "；", "）", "」", "』", "】", "》", "〉", "］", "｝", "〕",
    ]
    private static let brackets: [Character: Character] = [
        "(": ")", "[": "]", "{": "}", "（": "）", "「": "」", "『": "』", "【": "】", "《": "》", "〈": "〉", "［": "］", "｛": "｝",
        "〔": "〕",
    ]
    private static let closingBrackets = Set(brackets.values)
    /// What can sit on both sides of a marker that is only being named.
    private static let wrappers: [Character: String] = [
        "<": ">", "\"": "\"", "'": "'", "`": "`", "“": "”“", "”": "”", "‘": "’‘", "’": "’", "„": "“”", "‚": "‘’", "«": "»",
        "»": "«»", "‹": "›", "›": "‹",
    ]

    private static func isWrapped(_ previous: Character?, _ next: Character?) -> Bool {
        guard let previous, let next else { return false }
        return brackets[previous] == next || wrappers[previous]?.contains(next) == true
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character.unicodeScalars.first?.properties.isEmojiPresentation == true
    }

    /// Scripts written without spaces, and emoji, can sit right against a doubled marker.
    private static func standsApart(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x0E00...0x0E7F, 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F: return true
        default: return scalar.properties.isEmojiPresentation
        }
    }

    private static func canOpen(_ previous: Character?, _ next: Character?, _ after: Character?, _ mark: Character, _ length: Int) -> Bool {
        guard let next, !next.isWhitespace else { return false }
        // "*.swift", "**/*.md", "***-***-1234": globs and masked numbers, not emphasis.
        if next == "/" || next == "-" { return false }
        if next == ".", let after, after.isLetter || after.isNumber || after == "*" { return false }
        guard let previous else { return true }
        // A single "*" or "_" between Chinese characters is a times sign or part of a file name.
        return previous.isWhitespace || openers.contains(previous) || (length >= 2 && standsApart(previous))
            || (mark == "*" && previous == "_") || (mark == "_" && previous == "*")
    }

    private static func canClose(_ previous: Character?, _ next: Character?, _ mark: Character, _ length: Int) -> Bool {
        guard let previous, !previous.isWhitespace, previous != "/", previous != "-" else { return false }
        guard let next else { return true }
        return next.isWhitespace || closers.contains(next) || (length >= 2 && standsApart(next))
            || (mark == "*" && next == "_") || (mark == "_" && next == "*")
    }

    /// "**1) build**", "*a) first*": a ")" after a number or one letter at the start of what the stars hold.
    private static func endsListMarker(_ c: [Character], _ close: Int, _ range: Range<Int>) -> Bool {
        var start = close
        while start > range.lowerBound, c[start - 1].isNumber { start -= 1 }
        if start == close, start > range.lowerBound, c[start - 1].isLetter { start -= 1 }
        guard start < close, start > range.lowerBound else { return false }
        return c[start - 1] == "*" || c[start - 1] == "_"
    }

    /// Whether the backtick run at `run` can open or close code, and isn't just being named, as in "(`)". Code doesn't
    /// open against a word, so 5`10` stays feet and inches. It closes against anything but a digit: "`git`을", "`foo`s".
    private static func standsAsCode(_ c: [Character], _ run: Range<Int>, _ range: Range<Int>, opening: Bool) -> Bool {
        let previous = run.lowerBound > range.lowerBound ? c[run.lowerBound - 1] : nil
        let next = run.upperBound < range.upperBound ? c[run.upperBound] : nil
        if isWrapped(previous, next) { return false }
        guard opening else { return next?.unicodeScalars.first?.properties.generalCategory != .decimalNumber }
        guard let previous else { return true }
        return previous.isWhitespace || openers.contains(previous) || standsApart(previous) || "*_/".contains(previous)
    }
}
