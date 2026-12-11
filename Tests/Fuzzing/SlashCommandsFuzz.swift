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
        // The name is a "/" and one run of word characters, with "-" or "_" where a joiner was spoken. Check by scalar: a
        // combining or spacing mark can fuse with the "/" or a generated joiner into one Character.
        guard let to = edit.toText else { preconditionFailure("a slash command was deleted") }
        precondition(to.unicodeScalars.first == "/")
        let name = Array(to.unicodeScalars.dropFirst())
        precondition(name.allSatisfy { $0 == "-" || $0 == "_" || isNameScalar($0) })
        precondition(name.first.map(isNameScalar) ?? false)
    }
    return 0
}

/// A scalar that can sit inside a word Character: a letter or number, or a mark or joiner that attaches to one.
private func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
    let properties = scalar.properties
    if properties.isAlphabetic || properties.numericType != nil { return true }
    switch properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark, .format, .letterNumber, .otherNumber, .decimalNumber: return true
    default: return false
    }
}
