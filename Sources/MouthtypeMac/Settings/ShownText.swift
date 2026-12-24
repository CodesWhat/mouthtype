/// Text from a settings file as the import sheet shows it. A character that would hide or reorder what a row says is
/// written out as an escape. For display only: what's imported stays as it is.
enum ShownText {
    /// For a field that's one line, where a line break shows as ⏎.
    static func line(_ text: String) -> String { block(text).replacingOccurrences(of: "\n", with: "\u{23CE}") }

    /// Keeps the text's own line breaks.
    static func block(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: hides) else { return text }
        var shown = ""
        for character in text {
            if character == "\r\n" {
                shown.append("\n")
            } else if flags.contains(character) {
                shown.append(character)
            } else {
                for scalar in character.unicodeScalars {
                    if hides(scalar) {
                        shown += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
                    } else {
                        shown.unicodeScalars.append(scalar)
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
        case .format: scalar != "\u{200C}" && scalar != "\u{200D}"
        case .control: scalar != "\n" && scalar != "\t"
        case .lineSeparator, .paragraphSeparator: true
        // The tag block's unassigned code points draw nothing either.
        default: (0xE0000...0xE007F).contains(scalar.value)
        }
    }
}
