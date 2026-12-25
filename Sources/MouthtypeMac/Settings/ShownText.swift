/// Text from a settings file as the import sheet shows it. A character that would hide or reorder what a row says is
/// written out as an escape. For display only: what's imported stays as it is.
///
/// A joiner or variation selector draws nothing but changes the character before it, so one stays when it follows a
/// character it can change: an emoji, or a letter or sign from Hebrew onwards in Unicode. A second one in a row, or one
/// after plain Latin, Greek or Cyrillic text, is escaped. A non-joiner before an Arabic-script letter stays, as Persian
/// puts one after a Latin acronym or a number.
enum ShownText {
    /// For a field that's one line, where a line break shows as ⏎.
    static func line(_ text: String) -> String { block(text).replacingOccurrences(of: "\n", with: "\u{23CE}") }

    /// Keeps the text's own line breaks.
    static func block(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: hides) else { return text }
        var shown = ""
        let all = Array(text.unicodeScalars)
        var position = 0
        // The last two scalars, for what a joiner or selector follows.
        var previous: Unicode.Scalar?
        var beforePrevious: Unicode.Scalar?
        for character in text {
            defer { position += character.unicodeScalars.count }
            if character == "\r\n" {
                shown.append("\n")
                (beforePrevious, previous) = (nil, nil)
            } else if flags.contains(character) {
                shown.append(character)
                (beforePrevious, previous) = (nil, character.unicodeScalars.first)
            } else {
                let scalars = Array(character.unicodeScalars)
                for (index, scalar) in scalars.enumerated() {
                    // The next one in the text, which can be in the next character.
                    let next = position + index + 1 < all.count ? all[position + index + 1] : nil
                    if hides(scalar), !shapes(scalar, after: previous, before: beforePrevious, next: next) {
                        shown += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
                        // What follows an escape follows nothing it could change.
                        (beforePrevious, previous) = (nil, nil)
                    } else {
                        shown.unicodeScalars.append(scalar)
                        (beforePrevious, previous) = (previous, scalar)
                    }
                }
            }
        }
        return shown
    }

    /// England, Scotland and Wales: flags spelled with tag characters. Any other run of tags can be hidden text.
    private static let flags: Set<Character> = [
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0077}\u{E006C}\u{E0073}\u{E007F}",
    ]

    private static func hides(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        // The two joiners are part of emoji and of some scripts.
        case .format: true
        case .control: scalar != "\n" && scalar != "\t"
        case .lineSeparator, .paragraphSeparator: true
        // Fillers, selectors and unassigned code points that draw nothing, the tag block among them.
        default: scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    /// Whether this invisible scalar is doing its job where it is.
    private static func shapes(
        _ scalar: Unicode.Scalar, after previous: Unicode.Scalar?, before earlier: Unicode.Scalar?, next: Unicode.Scalar?
    ) -> Bool {
        switch scalar.value {
        // The joiners. An emoji's selector can sit between the joiner and what it joins.
        case 0x200C, 0x200D:
            if scalar.value == 0x200C, next.map(isArabicLetter) == true, let previous, !previous.properties.isDefaultIgnorableCodePoint,
                !previous.properties.isWhitespace
            {
                return true
            }
            return takesShaping(previous.map(isSelector) == true ? earlier : previous)
        case 0xFE00...0xFE0F:
            // A keycap is the one case where a selector follows plain ASCII.
            if scalar.value == 0xFE0F, next == "\u{20E3}" { return previous.map { "#*0123456789".unicodeScalars.contains($0) } == true }
            return takesShaping(previous)
        // The grapheme joiner keeps two Hebrew points in their written order.
        case 0x34F: return [previous, next].allSatisfy { $0.map { (0x591...0x5C7).contains($0.value) } == true }
        // Variants of a CJK ideograph.
        case 0xE0100...0xE01EF: return previous?.properties.isIdeographic == true
        // Mongolian variants.
        case 0x180B...0x180D, 0x180F: return previous.map { (0x1820...0x18AA).contains($0.value) } == true
        default: return false
        }
    }

    private static func isArabicLetter(_ scalar: Unicode.Scalar) -> Bool {
        let blocks: [ClosedRange<UInt32>] = [0x600...0x6FF, 0x750...0x77F, 0x8A0...0x8FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF]
        return scalar.properties.generalCategory == .otherLetter && blocks.contains { $0.contains(scalar.value) }
    }

    private static func isSelector(_ scalar: Unicode.Scalar) -> Bool { (0xFE00...0xFE0F).contains(scalar.value) }

    private static func takesShaping(_ base: Unicode.Scalar?) -> Bool {
        guard let base, !base.isASCII, !base.properties.isDefaultIgnorableCodePoint, !base.properties.isWhitespace else { return false }
        return base.properties.isEmoji || (base.value >= 0x590 && !(0x2000...0x206F).contains(base.value))
    }
}
