import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzSlashCommands(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...4096).contains(count), count == 0 || data != nil else { return 0 }
    let input = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    // protected phrases separated by `|` \n text
    let parts = input.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let header = parts.first.map(String.init) ?? ""
    let text = parts.count > 1 ? String(parts[1]) : header
    let protected = header.split(separator: "|", omittingEmptySubsequences: false).prefix(8).map { String($0.prefix(64)) }
    let chars = Array(text)
    let lower = TextScan.lowered(chars)
    let words = TextScan.words(chars, lower)

    let stage = SlashCommands(protectedPhrases: protected)
    let result = stage.apply(text)
    precondition(stage.apply(text) == result)

    if !words.contains(where: { $0.lower == "slash" }) {
        precondition(result.text == text)
        precondition(result.edits.isEmpty)
    }

    // Text inside backticks and protected phrases is never rewritten.
    var shielded = [Bool](repeating: false, count: chars.count)
    var quoted = false
    for index in chars.indices {
        if chars[index] == "`" { quoted.toggle(); shielded[index] = true }
        if quoted { shielded[index] = true }
    }
    for hit in PhraseMatcher.shared(patterns: protected).matches(chars, lower: lower) {
        for index in hit.range { shielded[index] = true }
    }

    var position = 0
    for edit in result.edits {
        precondition(edit.stage == SlashCommands.stageName)
        precondition(edit.position >= position)
        position = edit.position
        let from = edit.fromText ?? ""
        precondition(edit.position + from.count <= chars.count)
        // The stage checks protection over the command itself and only then absorbs sentence punctuation after it.
        let core = from.count - from.reversed().prefix(while: { ".!?,".contains($0) }).count
        precondition(!shielded[edit.position..<(edit.position + core)].contains(true))
        precondition(String(chars[edit.position..<(edit.position + from.count)]) == from)
        let spoken = from.lowercased()
        precondition(spoken.hasPrefix("slash") || spoken.hasPrefix("forward"))
        // The name is a "/" plus words the stage scanned: every Character is a word Character (`plain`), the first is a
        // letter, and a word joined by a spoken dash or hyphen starts with a letter or digit. A mark that starts a word
        // fuses with the "/" or a generated "-", so split on scalars and judge each word by Character, as the stage does.
        guard let to = edit.toText else { preconditionFailure("a slash command was deleted") }
        precondition(to.unicodeScalars.first == "/")
        let words = String(to.unicodeScalars.dropFirst()).unicodeScalars.split(separator: "-", omittingEmptySubsequences: false)
            .map { Array(String(String.UnicodeScalarView($0))) }
        for (index, word) in words.enumerated() {
            precondition(word.allSatisfy(TextScan.isWordChar))
            guard let first = word.first else { preconditionFailure("an empty name part") }
            precondition(first.isLetter || (index > 0 && first.isNumber))
        }
    }
    return 0
}
