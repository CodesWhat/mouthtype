import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzSnippetExpander(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...4096).contains(count), count == 0 || data != nil else { return 0 }
    let input = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    // trigger \n expansion \n clipboard \n spoken text. A missing clipboard line means no clipboard at all.
    let parts = input.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
    let trigger = parts.first.map { String($0.prefix(64)) } ?? ""
    let expansion = parts.count > 1 ? parts[1] : ""
    let clipboard: String? = parts.count > 2 ? parts[2] : nil
    let text = parts.count > 3 ? parts[3] : trigger
    let snippet = Snippet(trigger: trigger, expansion: expansion)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let date: SnippetExpander.DateFormatter = { _ in "\u{2}" }

    // With a clipboard value present, nothing is left to report and no `{clipboard}` survives the pass, however the
    // value and the braces around it fall. The sentinel stands in for the value so it cannot spell a new variable.
    let sentinel = SnippetExpander(snippets: [snippet], now: now, clipboard: "\u{1}", dateFormatter: date)
    var notes: [String] = []
    let filled = sentinel.expand(snippet, notes: &notes)
    precondition(notes.isEmpty)
    precondition(!containsToken(filled, "{clipboard}"))
    precondition(!containsToken(filled, "{date}"))

    let expander = SnippetExpander(snippets: [snippet], now: now, clipboard: clipboard, dateFormatter: date)
    var plainNotes: [String] = []
    let plain = expander.expand(snippet, notes: &plainNotes)
    if clipboard != nil { precondition(plainNotes.isEmpty) }
    precondition(plain.count >= 0)

    let result = expander.apply(text)
    for edit in result.edits {
        precondition(edit.stage == SnippetExpander.stageName)
        precondition(edit.position >= 0)
    }
    _ = expander.matchingTriggers(in: text)
    return 0
}

/// Whether `token` appears in `text` as a run of whole Characters, ignoring case. The expander scans Characters, so a `{`
/// fused into a grapheme cluster with a neighbour (U+0600 then `{`) is not a brace to it, and a substring search would
/// wrongly find the token there.
private func containsToken(_ text: String, _ token: String) -> Bool {
    let chars = Array(text)
    let width = token.count
    guard chars.count >= width else { return false }
    return (0...(chars.count - width)).contains { String(chars[$0..<($0 + width)]).lowercased() == token }
}
