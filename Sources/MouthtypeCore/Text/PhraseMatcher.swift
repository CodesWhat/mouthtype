import Foundation

/// One pass, left to right, whole-word, case-insensitive phrase matching shared by the dictionary and the
/// snippets.
///
/// Adapted from Parrot's DictionaryReplacer (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License,
/// Copyright (c) 2026 Humanitas Labs. Same rules, reimplemented over Characters instead of a regex so building
/// the matcher costs nothing per call:
/// - A match may not touch a letter, digit or underscore in any script on either side (so `api` leaves `rapid`
///   alone and `café` is one word); a decomposed `é` is one Character, so it is not a boundary.
/// - Whitespace inside a pattern matches any run of whitespace.
/// - Where several patterns match at the same place, the longest wins; the first listed wins a tie.
/// - Matches never overlap, and callers insert text after matching, so inserted text is never re-scanned.
struct PhraseMatcher: Sendable {
    struct Match: Hashable {
        var range: Range<Int>
        var pattern: Int
    }

    /// The pattern character that matches a run of whitespace. Only a bare space is one: a space that carries a
    /// combining mark is a different Character and matches itself literally, like any other.
    static func isFlexibleSpace(_ pattern: Character) -> Bool { pattern == " " }

    /// Whether `text` can be what a flexible space matches. A pattern consumes a run of these for no weight.
    static func satisfiesFlexibleSpace(_ text: Character) -> Bool { text.isWhitespace }

    /// Whether `text` can be what a literal pattern character matches, which a bare space never is (it is only
    /// ever read as a flexible space) but a space-with-mark or any other whitespace Character can be. Such a
    /// character counts for one weight if a literal takes it and for none if a flexible space does.
    static func satisfiesLiteral(_ text: Character) -> Bool { !isFlexibleSpace(text) }

    private struct Pattern: Sendable {
        var chars: [Character]
        var index: Int
        /// How many of `chars` are not the whitespace placeholder (`isFlexibleSpace`).
        var weight: Int
    }

    private let buckets: [Character: [Pattern]]
    private let seen: Set<String>
    private let count: Int
    /// The most characters any pattern has. A match reads at most this many non-whitespace characters.
    let longestPattern: Int

    /// `patterns[i]` is reported as `Match.pattern == i`. Empty patterns and later case-insensitive duplicates
    /// never match.
    init(patterns: [String]) {
        self.init(adding: patterns, to: [:], seen: [], offset: 0, longest: 0)
    }

    private init(adding patterns: [String], to buckets: [Character: [Pattern]], seen: Set<String>, offset: Int, longest: Int) {
        var seen = seen
        var built = buckets
        var longest = longest
        var touched = Set<Character>()
        for (position, raw) in patterns.enumerated() {
            let index = offset + position
            let collapsed = PhraseKey.collapsed(raw)
            guard !collapsed.isEmpty else { continue }
            let chars = TextScan.lowered(Array(collapsed))
            guard seen.insert(String(chars)).inserted else { continue }
            built[chars[0], default: []].append(Pattern(chars: chars, index: index, weight: chars.count { !Self.isFlexibleSpace($0) }))
            longest = max(longest, chars.count)
            touched.insert(chars[0])
        }
        for key in touched {
            built[key]?.sort { a, b in
                a.chars.count != b.chars.count ? a.chars.count > b.chars.count : a.index < b.index
            }
        }
        self.buckets = built
        self.seen = seen
        self.count = offset + patterns.count
        self.longestPattern = longest
    }

    /// The same matcher as `PhraseMatcher(patterns: original + extra)`, without re-reading `original`. For a long,
    /// stable library plus a few phrases that change every take.
    func appending(_ extra: [String]) -> PhraseMatcher {
        extra.isEmpty ? self : PhraseMatcher(adding: extra, to: buckets, seen: seen, offset: count, longest: longestPattern)
    }

    private static let recent = RecentStrings<PhraseMatcher>()

    /// `PhraseMatcher(patterns:)` for a list the last few takes already built: the same library across takes skips
    /// the rebuild, and an edited library is a different list and builds fresh.
    static func shared(patterns: [String]) -> PhraseMatcher {
        recent.value(for: patterns) { PhraseMatcher(patterns: $0) }
    }

    var isEmpty: Bool { buckets.isEmpty }

    func matches(_ chars: [Character], lower: [Character]) -> [Match] {
        guard !buckets.isEmpty else { return [] }
        let n = chars.count
        var result: [Match] = []
        var i = 0
        while i < n {
            if i > 0, TextScan.isWordChar(chars[i - 1]) { i += 1; continue }
            guard let candidates = buckets[lower[i]] else { i += 1; continue }
            var hit: Match?
            for pattern in candidates {
                if let end = match(pattern.chars, in: chars, lower: lower, at: i) {
                    hit = Match(range: i..<end, pattern: pattern.index)
                    break
                }
            }
            if let hit {
                result.append(hit)
                i = hit.range.upperBound
            } else {
                i += 1
            }
        }
        return result
    }

    /// Every pattern's hits, not just the winning one: at each start every pattern in the first-character bucket is
    /// tried, so overlapping phrases ("oh my", "my damn project") all report. A pattern still never overlaps its own
    /// previous hit, exactly as if it had been matched on its own. For marking covered text, not for replacing.
    func allMatches(_ chars: [Character], lower: [Character]) -> [Match] {
        guard !buckets.isEmpty else { return [] }
        let n = chars.count
        var result: [Match] = []
        var freeFrom: [Int: Int] = [:]
        for i in 0..<n {
            if i > 0, TextScan.isWordChar(chars[i - 1]) { continue }
            guard let candidates = buckets[lower[i]] else { continue }
            for pattern in candidates where i >= (freeFrom[pattern.index] ?? 0) {
                if let end = match(pattern.chars, in: chars, lower: lower, at: i) {
                    result.append(Match(range: i..<end, pattern: pattern.index))
                    freeFrom[pattern.index] = end
                }
            }
        }
        return result
    }

    /// Every occurrence of every pattern at every valid start, overlaps allowed, a pattern's own earlier hit
    /// included ("a a" in "a a a" reports twice). For checking what text could ever match, not for replacing.
    func everyMatch(_ chars: [Character], lower: [Character]) -> [Match] {
        everyMatch(chars, lower: lower, startingIn: [0..<chars.count])
    }

    /// `everyMatch` restricted to matches that start inside `ranges`, which must be ascending and disjoint, and that
    /// `keeping` accepts. At start `i` only patterns whose non-whitespace character count is in `weights(i)` are tried,
    /// for a caller that would discard the hits of any other.
    func everyMatch(
        _ chars: [Character], lower: [Character], startingIn ranges: [Range<Int>],
        weights: (Int) -> ClosedRange<Int> = { _ in 0...Int.max }, keeping: (Match) -> Bool = { _ in true }
    ) -> [Match] {
        guard !buckets.isEmpty else { return [] }
        var result: [Match] = []
        for range in ranges {
            for i in range.clamped(to: 0..<chars.count) {
                if i > 0, TextScan.isWordChar(chars[i - 1]) { continue }
                guard let candidates = buckets[lower[i]] else { continue }
                let allowed = weights(i)
                for pattern in candidates where allowed.contains(pattern.weight) {
                    if let end = match(pattern.chars, in: chars, lower: lower, at: i) {
                        let hit = Match(range: i..<end, pattern: pattern.index)
                        if keeping(hit) { result.append(hit) }
                    }
                }
            }
        }
        return result
    }

    private func match(_ pattern: [Character], in chars: [Character], lower: [Character], at start: Int) -> Int? {
        let n = chars.count
        var j = start
        for pc in pattern {
            if Self.isFlexibleSpace(pc) {
                guard j < n, Self.satisfiesFlexibleSpace(chars[j]) else { return nil }
                while j < n, Self.satisfiesFlexibleSpace(chars[j]) { j += 1 }
            } else {
                guard j < n, lower[j] == pc else { return nil }
                j += 1
            }
        }
        if j < n, TextScan.isWordChar(chars[j]) { return nil }
        return j
    }
}
