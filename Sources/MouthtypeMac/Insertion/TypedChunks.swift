import Foundation

/// One step of a typed delivery: a run of text for one key event, or a Return.
enum TypedPiece: Equatable, Sendable {
    case text(String)
    case newline
}

/// Splits text into what typed delivery posts. Pure, so it is tested.
enum TypedChunks {
    /// The most UTF-16 units one typed key event carries. Apps drop or truncate more than 20.
    static let maxUnits = 20

    /// Each text piece holds at most `maxUnits` UTF-16 units. A piece ends on a grapheme boundary, so a surrogate pair, an
    /// emoji sequence or a base letter with its combining marks is never cut. A newline of any kind is its own Return.
    ///
    /// The one exception is a single grapheme longer than `maxUnits` (a stack of combining marks, a long emoji sequence).
    /// No grapheme boundary exists inside it, so it is cut between Unicode scalars, which still never splits a surrogate pair.
    static func pieces(_ text: String, maxUnits: Int = TypedChunks.maxUnits) -> [TypedPiece] {
        precondition(maxUnits >= 2, "a chunk must hold at least one surrogate pair")
        var pieces: [TypedPiece] = []
        var current = ""
        var currentUnits = 0
        func flush() {
            guard !current.isEmpty else { return }
            pieces.append(.text(current))
            current = ""
            currentUnits = 0
        }
        for character in text {
            if character.isNewline {
                flush()
                pieces.append(.newline)
                continue
            }
            let units = character.utf16.count
            if units > maxUnits {
                flush()
                for scalar in character.unicodeScalars {
                    let width = scalar.utf16.count
                    if currentUnits + width > maxUnits { flush() }
                    current.unicodeScalars.append(scalar)
                    currentUnits += width
                }
                flush()
                continue
            }
            if currentUnits + units > maxUnits { flush() }
            current.append(character)
            currentUnits += units
        }
        flush()
        return pieces
    }
}
