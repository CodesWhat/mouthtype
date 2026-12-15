import Foundation

/// A user dictionary entry. `heard` is what the engine writes, `written` is what the user wants.
///
/// A term to boost with no replacement is a rule where `heard == written` (it corrects the casing of that
/// word). `starred` is a user flag carried with the rule; it has no effect on matching.
public struct DictionaryRule: Sendable, Equatable, Hashable, Codable {
    public var heard: String
    public var written: String
    public var starred: Bool

    public init(heard: String, written: String, starred: Bool = false) {
        self.heard = heard
        self.written = written
        self.starred = starred
    }

    var allowsSpellingHints: Bool {
        heard.caseInsensitiveCompare(written) == .orderedSame || isJoinedSpelling
    }

    public var isJoinedSpelling: Bool {
        let parts = heard.split(whereSeparator: \.isWhitespace)
        return parts.count > 1 && parts.contains(where: { $0.count > 1 }) && parts.allSatisfy { $0.allSatisfy(\.isLetter) }
            && written.allSatisfy(\.isLetter) && parts.joined().caseInsensitiveCompare(written) == .orderedSame
    }
}

/// The dictionary stage: rewrites each rule's `heard` to its `written` form in one pass, so rules cannot chain.
///
/// Whole word, case-insensitive, Unicode-aware boundaries, longest `heard` first, multi-word phrases allowed,
/// `written` inserted exactly as given. A rule whose `heard` or `written` is empty is ignored; the first of
/// several rules with the same `heard` (ignoring case) wins.
///
/// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026
/// Humanitas Labs. See `PhraseMatcher`.
struct DictionaryReplacer: Sendable {
    static let stageName = "dictionary"

    let rules: [DictionaryRule]
    private let setup: DictionarySetup

    /// The matcher and derived lists come from `DictionarySetup`, so a take with the same rules as the last one
    /// rebuilds nothing. Any edit to the rule list is a different key and builds fresh.
    init(rules: [DictionaryRule]) {
        let setup = DictionarySetup.shared(for: rules)
        self.setup = setup
        self.rules = setup.usable
    }

    private var matcher: PhraseMatcher { setup.matcher }

    func apply(_ text: String) -> StageResult {
        guard !matcher.isEmpty, !text.isEmpty else { return StageResult(text: text) }
        let chars = Array(text)
        let hits = matcher.matches(chars, lower: TextScan.lowered(chars))
        guard !hits.isEmpty else { return StageResult(text: text) }
        let spans = hits.map { TextSpan(range: $0.range, replacement: rules[$0.pattern].written) }
        return SpanRewriter.apply(spans, to: chars, stage: Self.stageName)
    }

    /// Where each rule's `heard` form matches in `text`, as character ranges, so another stage can leave them alone.
    func matchRanges(in text: String) -> [Range<Int>] {
        guard !matcher.isEmpty, !text.isEmpty else { return [] }
        let chars = Array(text)
        return matcher.matches(chars, lower: TextScan.lowered(chars)).map(\.range)
    }

    /// Whether cutting text out of `original` leaves what `apply` does to the rest unchanged. `kept` is the text that
    /// survives and `keptSource[k]` is the index in `original` of `kept[k]`, strictly increasing. False when any
    /// candidate match in `original` (every rule at every start, overlaps included, not only the ones `apply` takes)
    /// touches removed text or spans a gap in the kept text, because stages between the cut and the dictionary
    /// (filler removal, joined spellings held back from the first pass) can change which candidate wins. False when
    /// `kept` has a candidate that `original` didn't, so a cut that creates a match fails too, and when the matches
    /// `apply` takes differ between the two. False too when `kept` doesn't survive being rebuilt as a String, as when
    /// a put-back mark merges into the grapheme before it.
    func cutKeepsMatches(original: [Character], kept: [Character], keptSource: [Int]) -> Bool {
        guard !matcher.isEmpty else { return true }
        guard Array(String(kept)) == kept else { return false }
        // A run is a stretch of `kept` that is also one unbroken stretch of `original`. Inside a run both texts hold the
        // same characters, and a match reads only its own characters plus the one before and the one after it (and
        // reads at most `longestPattern` non-whitespace characters), so a candidate whose reach stays inside one run is
        // the same in both texts. Only starts near a run's edge, and starts in the removed text, are looked at.
        var keptAt = [Int](repeating: -1, count: original.count)
        var runOf = [Int](repeating: -1, count: original.count)
        var keptRunOf = [Int](repeating: -1, count: kept.count)
        var originalRuns: [Range<Int>] = []
        var keptRuns: [Range<Int>] = []
        for (k, source) in keptSource.enumerated() {
            keptAt[source] = k
            if k > 0, source == keptSource[k - 1] + 1 {
                originalRuns[originalRuns.count - 1] = originalRuns[originalRuns.count - 1].lowerBound..<(source + 1)
                keptRuns[keptRuns.count - 1] = keptRuns[keptRuns.count - 1].lowerBound..<(k + 1)
            } else {
                originalRuns.append(source..<(source + 1))
                keptRuns.append(k..<(k + 1))
            }
            runOf[source] = originalRuns.count - 1
            keptRunOf[k] = originalRuns.count - 1
        }
        let lowered = TextScan.lowered(original)
        let keptLowered = TextScan.lowered(kept)
        let reach = matcher.longestPattern
        // The kept position of `range` in `original`, or nil when any of it was removed or it spans a gap.
        func mapped(_ range: Range<Int>) -> Int? {
            let run = runOf[range.lowerBound]
            return run >= 0 && runOf[range.upperBound - 1] == run ? keptAt[range.lowerBound] : nil
        }

        // A hit that starts after its run's first character and ends before its last has its whole reach, one character
        // of context each side included, inside the run, so the other text holds the identical hit: nothing to compare.
        func edgeHit(_ hit: PhraseMatcher.Match, runs: [Range<Int>], runOf: [Int]) -> Bool {
            let run = runOf[hit.range.lowerBound]
            return run < 0 || hit.range.lowerBound == runs[run].lowerBound || hit.range.upperBound >= runs[run].upperBound
        }

        // Weight a hit takes is one per pattern character that isn't a flexible space. Per index, cumulative: `least` counts
        // the characters no flexible space can take (a hit must take each as a literal, one weight apiece) and `most`
        // counts those a literal can take (a space-with-mark is both, so it is in `most` and, being whitespace, not in
        // `least`). From `start` a hit can't weigh more than what `most` has left, and an edge hit must weigh at least
        // what `least` has left in its run.
        func cumulative(_ chars: [Character], counting included: (Character) -> Bool) -> [Int] {
            var counts = [0]
            counts.reserveCapacity(chars.count + 1)
            for c in chars { counts.append(counts[counts.count - 1] + (included(c) ? 1 : 0)) }
            return counts
        }
        func weights(_ start: Int, runs: [Range<Int>], runOf: [Int], least: [Int], most: [Int]) -> ClosedRange<Int> {
            let run = runOf[start]
            let lower = run < 0 || start == runs[run].lowerBound ? 0 : least[runs[run].upperBound] - least[start]
            return lower...(most[most.count - 1] - most[start])
        }
        let notFlexible: (Character) -> Bool = { !PhraseMatcher.satisfiesFlexibleSpace($0) }
        let originalLeast = cumulative(original, counting: notFlexible)
        let originalMost = cumulative(original, counting: PhraseMatcher.satisfiesLiteral)
        let keptLeast = cumulative(kept, counting: notFlexible)
        let keptMost = cumulative(kept, counting: PhraseMatcher.satisfiesLiteral)

        var originalStarts: [Range<Int>] = []
        var cursor = 0
        for run in originalRuns {
            Self.append(cursor..<run.lowerBound, to: &originalStarts)
            for edge in Self.edgeStarts(of: run, in: original, reach: reach) { Self.append(edge, to: &originalStarts) }
            cursor = run.upperBound
        }
        Self.append(cursor..<original.count, to: &originalStarts)
        var keptStarts: [Range<Int>] = []
        for run in keptRuns {
            for edge in Self.edgeStarts(of: run, in: kept, reach: reach) { Self.append(edge, to: &keptStarts) }
        }

        var mappedCandidates = Set<PhraseMatcher.Match>()
        for hit in matcher.everyMatch(
            original, lower: lowered, startingIn: originalStarts,
            weights: { weights($0, runs: originalRuns, runOf: runOf, least: originalLeast, most: originalMost) },
            keeping: {
                edgeHit($0, runs: originalRuns, runOf: runOf)
            })
        {
            guard let first = mapped(hit.range) else { return false }
            mappedCandidates.insert(PhraseMatcher.Match(range: first..<(first + hit.range.count), pattern: hit.pattern))
        }
        for hit in matcher.everyMatch(
            kept, lower: keptLowered, startingIn: keptStarts,
            weights: { weights($0, runs: keptRuns, runOf: keptRunOf, least: keptLeast, most: keptMost) },
            keeping: {
                edgeHit($0, runs: keptRuns, runOf: keptRunOf)
            }) where !mappedCandidates.contains(hit)
        {
            return false
        }
        var winners: [PhraseMatcher.Match] = []
        for hit in matcher.matches(original, lower: lowered) {
            guard let first = mapped(hit.range) else { return false }
            winners.append(PhraseMatcher.Match(range: first..<(first + hit.range.count), pattern: hit.pattern))
        }
        return winners == matcher.matches(kept, lower: keptLowered)
    }

    /// The starts in `run` whose match could read past it: the run's first character, whose predecessor lies outside,
    /// and every start close enough to the run's end that fewer than `reach` + 1 non-whitespace characters separate it
    /// from the end. A match reads at most `reach` of those and then stops at the next non-whitespace character, so any
    /// other start reads only inside the run.
    private static func edgeStarts(of run: Range<Int>, in chars: [Character], reach: Int) -> [Range<Int>] {
        var seen = 0
        var start = run.upperBound
        while start > run.lowerBound {
            if !PhraseMatcher.satisfiesFlexibleSpace(chars[start - 1]) {
                seen += 1
                if seen > reach { break }
            }
            start -= 1
        }
        return [run.lowerBound..<(run.lowerBound + 1), start..<run.upperBound]
    }

    /// Adds `range` to the ascending, disjoint list `ranges`, merging it into the last one when they touch or overlap.
    private static func append(_ range: Range<Int>, to ranges: inout [Range<Int>]) {
        guard !range.isEmpty else { return }
        if let last = ranges.last, range.lowerBound <= last.upperBound {
            ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
        } else {
            ranges.append(range)
        }
    }

    /// Exact aliases are handled by replacement, not by broad phonetic hints.
    func cleanupVocabulary() -> [String] { setup.cleanupVocabulary }

    /// The model cannot introduce an exact alias target without a matching source or target phrase.
    static func introducedAlias(input: String, output: String, rules: [DictionaryRule]) -> String? {
        guard let plan = DictionarySetup.shared(for: rules).aliasPlan else { return nil }
        let key = PhraseKey.normalized
        func counts(_ text: String, matcher: PhraseMatcher, destinations: [String]) -> [String: Int] {
            let chars = Array(text)
            let matches = matcher.matches(chars, lower: TextScan.lowered(chars))
            return matches.reduce(into: [:]) { $0[destinations[$1.pattern], default: 0] += 1 }
        }
        let allowed = counts(input, matcher: plan.sourceMatcher, destinations: plan.sourceDestinations)
        let produced = counts(output, matcher: plan.writtenMatcher, destinations: plan.writtenKeys)
        return plan.exact.first { produced[key($0.written), default: 0] > allowed[key($0.written), default: 0] }?.written
    }

    /// Convenience used by tests and callers that only want the text.
    func apply(to text: String) -> String { apply(text).text }
}

/// Everything derived from one rule list, built once and shared. `shared(for:)` keeps the few most recent lists,
/// matched by value, so the same dictionary across takes (the array usually shares one buffer, which makes the
/// comparison immediate) skips the rebuild, and a changed dictionary file produces a different list and a miss.
final class DictionarySetup: @unchecked Sendable {
    struct AliasPlan {
        let exact: [DictionaryRule]
        let sourceMatcher: PhraseMatcher
        let sourceDestinations: [String]
        let writtenMatcher: PhraseMatcher
        let writtenKeys: [String]
    }

    let source: [DictionaryRule]
    let usable: [DictionaryRule]
    let matcher: PhraseMatcher
    private let lock = NSLock()
    private var _cleanupVocabulary: [String]?
    private var _aliasPlan: AliasPlan??
    private var _bias: VocabularyBias?

    private init(rules: [DictionaryRule]) {
        source = rules
        usable = rules.filter { !$0.written.isEmpty }
        matcher = PhraseMatcher(patterns: usable.map(\.heard))
    }

    var cleanupVocabulary: [String] {
        lock.lock(); defer { lock.unlock() }
        if let cached = _cleanupVocabulary { return cached }
        let built = usable.filter { !$0.heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.allowsSpellingHints }.map(\.written)
        _cleanupVocabulary = built
        return built
    }

    var aliasPlan: AliasPlan? {
        lock.lock(); defer { lock.unlock() }
        if let cached = _aliasPlan { return cached }
        let built = buildAliasPlan()
        _aliasPlan = .some(built)
        return built
    }

    /// Rules here are the raw list, not `usable`: alias checks have always keyed off non-blank heard and written.
    private func buildAliasPlan() -> AliasPlan? {
        let key = PhraseKey.normalized
        let rules = source.filter { !key($0.heard).isEmpty && !key($0.written).isEmpty }
        let hints = Set(rules.filter(\.allowsSpellingHints).map { key($0.written) })
        let exact = rules.filter { !hints.contains(key($0.written)) }
        guard !exact.isEmpty else { return nil }
        let keys = exact.map { key($0.written) }
        return AliasPlan(
            exact: exact,
            sourceMatcher: PhraseMatcher(patterns: exact.flatMap { [$0.heard, $0.written] }),
            sourceDestinations: keys.flatMap { [$0, $0] },
            writtenMatcher: PhraseMatcher(patterns: exact.map(\.written)),
            writtenKeys: keys
        )
    }

    var vocabularyBias: VocabularyBias {
        lock.lock(); defer { lock.unlock() }
        if let cached = _bias { return cached }
        let built = VocabularyBias.build(from: source)
        _bias = built
        return built
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var recent: [DictionarySetup] = []
    private static let capacity = 4

    static func shared(for rules: [DictionaryRule]) -> DictionarySetup {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let at = recent.firstIndex(where: { $0.source == rules }) {
            let hit = recent.remove(at: at)
            recent.insert(hit, at: 0)
            return hit
        }
        let fresh = DictionarySetup(rules: rules)
        recent.insert(fresh, at: 0)
        if recent.count > capacity { recent.removeLast() }
        return fresh
    }
}
