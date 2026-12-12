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

    /// A piece and where it came from in the source string, so the untyped rest is the exact original suffix.
    struct Segment: Equatable {
        var piece: TypedPiece
        var range: Range<String.Index>
    }

    static func pieces(_ text: String, maxUnits: Int = TypedChunks.maxUnits) -> [TypedPiece] {
        segments(text, maxUnits: maxUnits).map(\.piece)
    }

    /// Each text piece holds at most `maxUnits` UTF-16 units. A piece ends on a grapheme boundary, so a surrogate pair, an
    /// emoji sequence or a base letter with its combining marks is never cut. A newline of any kind (`\n`, `\r\n`, `\r`) is its
    /// own Return piece, and its range covers the original characters.
    ///
    /// The one exception is a single grapheme longer than `maxUnits` (a stack of combining marks, a long emoji sequence).
    /// No grapheme boundary exists inside it, so it is cut between Unicode scalars, which still never splits a surrogate pair.
    static func segments(_ text: String, maxUnits: Int = TypedChunks.maxUnits) -> [Segment] {
        precondition(maxUnits >= 2, "a chunk must hold at least one surrogate pair")
        var segments: [Segment] = []
        var current = ""
        var currentUnits = 0
        var currentStart = text.startIndex
        func flush(at end: String.Index) {
            guard !current.isEmpty else { return }
            segments.append(Segment(piece: .text(current), range: currentStart..<end))
            current = ""
            currentUnits = 0
            currentStart = end
        }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character.isNewline {
                flush(at: index)
                segments.append(Segment(piece: .newline, range: index..<next))
                currentStart = next
            } else if character.utf16.count > maxUnits {
                flush(at: index)
                var scalarIndex = index
                for scalar in character.unicodeScalars {
                    let width = scalar.utf16.count
                    if currentUnits + width > maxUnits { flush(at: scalarIndex) }
                    if current.isEmpty { currentStart = scalarIndex }
                    current.unicodeScalars.append(scalar)
                    currentUnits += width
                    scalarIndex = text.unicodeScalars.index(after: scalarIndex)
                }
                flush(at: next)
            } else {
                let units = character.utf16.count
                if currentUnits + units > maxUnits { flush(at: index) }
                if current.isEmpty { currentStart = index }
                current.append(character)
                currentUnits += units
            }
            index = next
        }
        flush(at: text.endIndex)
        return segments
    }
}
