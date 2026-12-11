import Foundation

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzDictionaryReplacer(_ data: UnsafePointer<UInt8>?, _ count: Int) -> Int32 {
    guard (0...4096).contains(count), count == 0 || data != nil else { return 0 }
    let input = String(decoding: UnsafeBufferPointer(start: data, count: count), as: UTF8.self)
    // rules \n text. Rules are `heard=written` separated by `|`; a leading `*` stars the rule. No `=` means heard == written.
    let parts = input.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let header = parts.first.map(String.init) ?? ""
    let text = parts.count > 1 ? String(parts[1]) : header
    let rules: [DictionaryRule] = header.split(separator: "|", omittingEmptySubsequences: false).prefix(16).map { raw in
        let starred = raw.hasPrefix("*")
        let body = starred ? raw.dropFirst() : raw[...]
        let sides = body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let heard = String((sides.first ?? "").prefix(64))
        let written = sides.count > 1 ? String(sides[1].prefix(64)) : heard
        return DictionaryRule(heard: heard, written: written, starred: starred)
    }

    let replacer = DictionaryReplacer(rules: rules)
    precondition(replacer.rules.allSatisfy { !$0.written.isEmpty })
    let chars = Array(text)
    let lower = TextScan.lowered(chars)
    let hits = PhraseMatcher(patterns: replacer.rules.map(\.heard)).matches(chars, lower: lower)

    // The stage is exactly: each hit's characters become that rule's `written`, everything else is untouched.
    var expected = ""
    var cursor = 0
    for hit in hits {
        precondition(hit.range.lowerBound >= cursor && hit.range.upperBound <= chars.count && !hit.range.isEmpty)
        expected.append(contentsOf: chars[cursor..<hit.range.lowerBound])
        expected.append(replacer.rules[hit.pattern].written)
        cursor = hit.range.upperBound
    }
    expected.append(contentsOf: chars[cursor...])

    let result = replacer.apply(text)
    precondition(result.text == expected)
    precondition(replacer.apply(to: text) == result.text)
    precondition(replacer.matchRanges(in: text) == hits.map(\.range))
    if hits.isEmpty {
        precondition(result.text == text)
        precondition(result.edits.isEmpty)
    }
    precondition(result.edits.count <= hits.count)
    var position = 0
    for edit in result.edits {
        precondition(edit.stage == DictionaryReplacer.stageName)
        precondition(edit.position >= position && edit.position < chars.count)
        position = edit.position
    }

    // Vocabulary derived from the same rules.
    let written = Set(replacer.rules.map(\.written))
    precondition(replacer.cleanupVocabulary().allSatisfy { written.contains($0) })
    let bias = VocabularyBias.collect(from: rules)
    precondition(bias.entries.count <= VocabularyBias.maxTerms)
    var seen = Set<String>()
    for term in bias.entries {
        precondition(!term.text.isEmpty)
        precondition(seen.insert(term.text.lowercased()).inserted)
        var aliases = Set<String>([term.text.lowercased()])
        for alias in term.aliases {
            precondition(!alias.isEmpty)
            precondition(aliases.insert(alias.lowercased()).inserted)
        }
    }
    _ = DictionaryReplacer.introducedAlias(input: text, output: result.text, rules: rules)
    _ = DictionaryReplacer.introducedAlias(input: result.text, output: text, rules: rules)
    for rule in rules {
        _ = rule.isJoinedSpelling
        _ = OrdinaryWords.warning(for: rule)
    }
    return 0
}
