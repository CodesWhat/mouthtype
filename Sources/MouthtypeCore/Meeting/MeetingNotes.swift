import Foundation

public enum MeetingNotesError: Error, Equatable {
    case emptyTranscript
    /// The model's reply wasn't notes, twice.
    case unreadable
    case timedOut
    case modelUnavailable
}

/// A meeting's summary and action items, made a block of the transcript at a time. The model merges the summaries; the action
/// items are carried over as the blocks gave them, so a merge can't lose one.
public struct MeetingNotes: Sendable, Codable, Equatable {
    public var summary: String
    public var actionItems: [String]

    /// Less than a prompt could take, on purpose: over longer blocks the model lists fewer of the action items.
    public static let blockWords = 1_500
    public static let noActionItems = "No action items found."

    public init(summary: String, actionItems: [String]) {
        self.summary = summary
        self.actionItems = actionItems
    }

    /// What Copy and a text export put above the transcript.
    public var text: String {
        let items = actionItems.isEmpty ? Self.noActionItems : actionItems.map { "- \($0)" }.joined(separator: "\n")
        return "Summary\n\n\(summary)\n\nAction items\n\n\(items)"
    }

    /// Why no notes are made for a transcript in a language Thorough doesn't run in. Nil when they can be.
    public static func languageRefusal(for transcript: String, detector: any LanguageDetector) -> String? {
        // A few words are no sign of a language.
        guard TextMetrics.spokenWordCount(transcript) >= LanguageResolver.shortTakeWords else { return nil }
        guard let language = detector.bestGuess(for: transcript)?.language else {
            return "Mouthtype couldn\u{2019}t tell what language this transcript is in, so it didn\u{2019}t make notes."
        }
        guard !language.isEnglish, !SmartLanguageSupport.thoroughLanguages.contains(language) else { return nil }
        return "Notes aren\u{2019}t available for \(language.englishName) transcripts yet."
    }

    // MARK: Blocks

    public struct Block: Sendable, Equatable {
        public struct Piece: Sendable, Equatable {
            /// "Speaker 1" or the name they were given, or nil for a transcript without speakers.
            public var speaker: String?
            public var words: [String]
        }

        public var pieces: [Piece]
        public var text: String {
            pieces.map { piece in
                let said = piece.words.joined(separator: " ")
                    .replacingOccurrences(of: " " + MeetingNotes.glue, with: "").replacingOccurrences(of: MeetingNotes.glue, with: "")
                return (piece.speaker.map { "\($0): " } ?? "") + said
            }.joined(separator: "\n\n")
        }
    }

    /// Starts a word that had no space before it, which only the parts of a run of Chinese, Japanese or Thai do.
    static let glue = "\u{2060}"

    /// A run without spaces cut into its words, so a block of one can't outgrow its limit. Any other word as it is. Punctuation
    /// stays with the word before it.
    private static func words(in run: Substring) -> [String] {
        let run = String(run)
        guard run.contains(where: TextScript.isSpaceless) else { return [run] }
        var starts: [String.Index] = []
        run.enumerateSubstrings(in: run.startIndex..., options: .byWords) { word, range, _, _ in
            if word?.contains(where: { $0.isLetter || $0.isNumber }) == true { starts.append(range.lowerBound) }
        }
        guard starts.count > 1 else { return [run] }
        starts[0] = run.startIndex
        return starts.indices.map { index in
            let end = index + 1 < starts.count ? starts[index + 1] : run.endIndex
            return (index == 0 ? "" : glue) + run[starts[index]..<end]
        }
    }

    /// A transcript without speakers in blocks of at most `limit` words, cut between paragraphs, or at a sentence end inside
    /// one too long for a block. Every word is in exactly one block. Nothing in it is a label, whatever it looks like.
    public static func blocks(of transcript: String, limit: Int = blockWords) -> [Block] {
        blocks(paragraphs: transcript.components(separatedBy: "\n\n").map { (nil, $0) }, limit: limit)
    }

    /// The same for a transcript with speakers, cut between their turns. Each turn is labelled with its speaker's number or
    /// name, and one carried over keeps the label.
    public static func blocks(of turns: [SpeakerTurn], limit: Int = blockWords) -> [Block] {
        blocks(paragraphs: turns.map { ($0.label, $0.text) }, limit: limit)
    }

    private static func blocks(paragraphs: [(speaker: String?, body: String)], limit: Int) -> [Block] {
        precondition(limit > 1)
        var blocks: [Block] = []
        var pieces: [Block.Piece] = []
        var used = 0
        func flush() {
            if !pieces.isEmpty { blocks.append(Block(pieces: pieces)) }
            pieces = []
            used = 0
        }
        for (speaker, body) in paragraphs {
            let words = body.split(whereSeparator: \.isWhitespace).flatMap(Self.words(in:))
            guard !words.isEmpty else { continue }
            // A label takes room too, counted as words are. It always leaves room for one.
            let label = speaker.map { min("\($0):".split(whereSeparator: \.isWhitespace).flatMap(Self.words(in:)).count, limit - 1) } ?? 0
            if words.count + label <= limit {
                if used + words.count + label > limit { flush() }
                pieces.append(Block.Piece(speaker: speaker, words: words))
                used += words.count + label
                continue
            }
            var piece: [String] = []
            func close() {
                guard !piece.isEmpty else { return }
                pieces.append(Block.Piece(speaker: speaker, words: piece))
                used += piece.count + label
                piece = []
            }
            for sentence in sentences(words) {
                var rest = sentence
                if used + label + piece.count + rest.count > limit, rest.count + label <= limit {
                    close()
                    flush()
                }
                // A sentence longer than a block has nowhere to end.
                while used + label + piece.count + rest.count > limit {
                    let room = max(0, limit - used - label - piece.count)
                    piece += rest.prefix(room)
                    rest = rest.dropFirst(room)
                    close()
                    flush()
                }
                piece += rest
            }
            close()
        }
        flush()
        return blocks
    }

    private static func sentences(_ words: [String]) -> [ArraySlice<String>] {
        var result: [ArraySlice<String>] = []
        var start = 0
        for (index, word) in words.enumerated() {
            guard let last = word.last(where: { !"\"')]\u{201D}\u{2019}\u{00BB}".contains($0) }), sentenceEnds.contains(last) else { continue }
            result.append(words[start...index])
            start = index + 1
        }
        if start < words.count { result.append(words[start...]) }
        return result
    }

    // MARK: Making

    /// One call a block, and one merge when there is more than one. More rounds of merging raise it as they come.
    public static func expectedCalls(forBlocks count: Int) -> Int { count + (count > 1 ? 1 : 0) }

    /// Notes for a transcript without speakers.
    public static func make(
        transcript: String, limit: Int = blockWords, isolation: isolated (any Actor)? = #isolation,
        progress: (Int, Int) -> Void = { _, _ in }, generate: (MeetingNotesPrompt) async throws -> String
    ) async throws -> MeetingNotes {
        try await make(
            blocks: blocks(of: transcript, limit: limit), limit: limit, isolation: isolation, progress: progress, generate: generate)
    }

    /// Notes for each block. Their summaries are then merged, in more than one round if they don't fit in one prompt, and their
    /// action items listed in order. `generate` is the model. A reply that can't be read is asked for once more; a merge that
    /// can't be read then leaves the blocks' summaries one after another. `progress` gets the calls done and the calls expected.
    public static func make(
        blocks: [Block], limit: Int = blockWords, isolation: isolated (any Actor)? = #isolation,
        progress: (Int, Int) -> Void = { _, _ in }, generate: (MeetingNotesPrompt) async throws -> String
    ) async throws -> MeetingNotes {
        guard !blocks.isEmpty else { throw MeetingNotesError.emptyTranscript }
        var done = 0
        var total = expectedCalls(forBlocks: blocks.count)

        func ask<Reply>(_ read: (String) -> Reply?, _ prompt: (Bool) -> MeetingNotesPrompt) async throws -> Reply {
            progress(done, total)
            for again in [false, true] {
                try Task.checkCancellation()
                do {
                    let output = try await generate(prompt(again))
                    try Task.checkCancellation()
                    if let reply = read(output) {
                        done += 1
                        return reply
                    }
                } catch CleanerError.outputTruncated {
                    // A reply cut off is a reply that can't be read.
                }
            }
            throw MeetingNotesError.unreadable
        }

        var notes: [MeetingNotes] = []
        for block in blocks {
            notes.append(try await ask(MeetingNotesPrompt.parse) { .block(block.text, reminder: $0) })
        }
        var summaries = notes.map(\.summary)
        rounds: while summaries.count > 1 {
            let groups = mergeGroups(summaries, limit: limit)
            total = done + groups.count { $0.count > 1 } + (groups.count > 1 ? 1 : 0)
            var merged: [String] = []
            for group in groups {
                if group.count == 1 {
                    merged += group
                    continue
                }
                do {
                    merged.append(try await ask(MeetingNotesPrompt.parseSummary) { .merge(group, reminder: $0) })
                } catch MeetingNotesError.unreadable {
                    summaries = [notes.map(\.summary).joined(separator: "\n\n")]
                    break rounds
                }
            }
            summaries = merged
        }
        return MeetingNotes(summary: summaries[0], actionItems: unrepeated(notes.flatMap(\.actionItems)))
    }

    private static let sentenceEnds: Set<Character> = [".", "!", "?", "\u{2026}", "\u{3002}", "\u{FF01}", "\u{FF1F}"]

    /// `items` without the ones that say again, to the letter, what an earlier one said. Case and the end of the sentence aside.
    static func unrepeated(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.filter { item in
            var key = item.lowercased()
            while let last = key.last, sentenceEnds.contains(last) || last.isWhitespace { key.removeLast() }
            return seen.insert(key).inserted
        }
    }

    /// Consecutive summaries that fit one merge prompt together. A group takes two even over the limit, so every round ends
    /// with fewer than it began with.
    static func mergeGroups(_ summaries: [String], limit: Int) -> [[String]] {
        var groups: [[String]] = []
        var group: [String] = []
        var used = 0
        for part in summaries {
            let words = TextMetrics.spokenWordCount(part)
            if group.count >= 2, used + words > limit {
                groups.append(group)
                group = []
                used = 0
            }
            group.append(part)
            used += words
        }
        if !group.isEmpty { groups.append(group) }
        return groups
    }
}
