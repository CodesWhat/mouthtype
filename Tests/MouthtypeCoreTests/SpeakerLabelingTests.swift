import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct SpeakerLabelingTests {
    private func word(_ text: String, _ start: Double, _ end: Double) -> WordTiming {
        WordTiming(word: text, start: start, end: end, confidence: 1)
    }
    private func span(_ speaker: String, _ start: Double, _ end: Double) -> SpeakerSpan {
        SpeakerSpan(speaker: speaker, start: start, end: end)
    }

    private let conversation = [
        WordTiming(word: "Hello", start: 0, end: 0.4, confidence: 1), WordTiming(word: "there.", start: 0.4, end: 0.9, confidence: 1),
        WordTiming(word: "Hi,", start: 1.2, end: 1.5, confidence: 1), WordTiming(word: "how", start: 1.5, end: 1.7, confidence: 1),
        WordTiming(word: "are", start: 1.7, end: 1.9, confidence: 1), WordTiming(word: "you?", start: 1.9, end: 2.3, confidence: 1),
        WordTiming(word: "Fine.", start: 3.0, end: 3.4, confidence: 1),
    ]
    private var conversationSpans: [SpeakerSpan] { [span("A", 0, 1.0), span("B", 1.1, 2.5), span("A", 2.8, 3.5)] }

    @Test func aWordTakesTheSpeakerWhoseSpanCoversItsMidpoint() {
        let assigned = SpeakerLabeling.assign(words: conversation, spans: conversationSpans)
        #expect(assigned == ["A", "A", "B", "B", "B", "B", "A"])
    }

    @Test func aWordStraddlingASpanEdgeGoesByItsMidpoint() {
        // Midpoint 1.05 is past A's end at 1.0 and before B's start at 1.1, so it is uncovered. Midpoint 1.15 is in B.
        let words = [word("a", 0.5, 0.9), word("b", 0.9, 1.2), word("c", 1.0, 1.3)]
        let assigned = SpeakerLabeling.assign(words: words, spans: [span("A", 0, 1.0), span("B", 1.1, 2)])
        #expect(assigned == ["A", "A", "B"])
    }

    @Test func overlappingSpansGoToTheSpeakerWhoStartedLast() {
        let assigned = SpeakerLabeling.assign(words: [word("yes", 4.0, 4.4)], spans: [span("A", 0, 10), span("B", 3.5, 5)])
        #expect(assigned == ["B"])
    }

    @Test func wordsInAGapTakeThePreviousSpeakerAndLeadingOnesTheFirst() {
        let words = [word("um", 0, 0.5), word("one", 1.0, 1.4), word("pause", 2.0, 2.4), word("two", 3.0, 3.4)]
        let assigned = SpeakerLabeling.assign(words: words, spans: [span("A", 0.9, 1.5), span("B", 2.9, 3.5)])
        #expect(assigned == ["A", "A", "A", "B"])
    }

    @Test func noUsableSpanMeansNoSpeakers() {
        let words = [word("hi", 0, 1)]
        #expect(SpeakerLabeling.assign(words: words, spans: []) == [nil])
        #expect(SpeakerLabeling.assign(words: words, spans: [span("A", 2, 1), span("B", .nan, 3)]) == [nil])
        #expect(SpeakerLabeling.turns(words: words, spans: []).isEmpty)
        #expect(SpeakerLabeling.turns(words: [], spans: [span("A", 0, 1)]).isEmpty)
    }

    @Test func consecutiveWordsFromOneSpeakerMergeIntoATurn() {
        let turns = SpeakerLabeling.turns(words: conversation, spans: conversationSpans)
        #expect(turns.map(\.speaker) == [1, 2, 1])
        #expect(turns.map(\.text) == ["Hello there.", "Hi, how are you?", "Fine."])
        #expect(turns.map(\.words.count) == [2, 4, 1])
    }

    @Test func twoSpansFromTheSameSpeakerBackToBackMergeIntoOneTurn() {
        let words = [word("one", 0, 0.4), word("two", 0.6, 1.0)]
        let turns = SpeakerLabeling.turns(words: words, spans: [span("A", 0, 0.5), span("A", 0.5, 1.1)])
        #expect(turns.count == 1 && turns[0].text == "one two")
    }

    @Test func speakersAreNumberedByWhoSpeaksFirstInTheTranscript() {
        // The diarizer lists B's span first, but A talks first.
        let words = [word("first", 0, 1), word("second", 2, 3)]
        let turns = SpeakerLabeling.turns(words: words, spans: [span("B", 1.5, 3.5), span("A", 0, 1.5)])
        #expect(turns.map(\.speaker) == [1, 2])
        #expect(turns.map(\.label) == ["Speaker 1", "Speaker 2"])
    }

    @Test func aSpeakerWhoReturnsKeepsTheirNumber() {
        let turns = SpeakerLabeling.turns(words: conversation, spans: conversationSpans)
        #expect(turns.first?.label == turns.last?.label)
    }

    @Test func textLabelsEachTurnAndSeparatesThemWithABlankLine() {
        let turns = SpeakerLabeling.turns(words: conversation, spans: conversationSpans)
        #expect(SpeakerLabeling.text(turns) == "Speaker 1: Hello there.\n\nSpeaker 2: Hi, how are you?\n\nSpeaker 1: Fine.")
    }

    @Test func japaneseWordsJoinWithoutSpacesInsideATurn() {
        let words = [word("こんにちは", 0, 1), word("世界", 1, 2), word("Hello", 2, 3)]
        let turns = SpeakerLabeling.turns(words: words, spans: [span("A", 0, 3)])
        #expect(turns.map(\.text) == ["こんにちは世界 Hello"])
    }
}

@Suite struct SpeakerSubtitleTests {
    private func word(_ text: String, _ start: Double, _ end: Double) -> WordTiming {
        WordTiming(word: text, start: start, end: end, confidence: 1)
    }
    private var turns: [SpeakerTurn] {
        [
            SpeakerTurn(speaker: 1, words: [word("Hello", 0, 0.4), word("there.", 0.4, 0.9), word("Welcome", 1.0, 1.4), word("<all>.", 1.4, 1.9)]),
            SpeakerTurn(speaker: 2, words: [word("Hi", 2.0, 2.3), word("&", 2.3, 2.4), word("thanks.", 2.4, 2.9)]),
        ]
    }

    @Test func aCueNeverSpansTwoSpeakersAndTheFirstCueOfATurnIsMarked() {
        let cues = SubtitleFormatter.cues(from: turns)
        #expect(cues.map(\.text) == ["Hello there.", "Welcome <all>.", "Hi & thanks."])
        #expect(cues.map(\.speaker) == ["Speaker 1", "Speaker 1", "Speaker 2"])
        #expect(cues.map(\.startsTurn) == [true, false, true])
    }

    @Test func srtPrefixesTheCueWhereTheSpeakerChanges() {
        #expect(
            SubtitleFormatter.srt(turns: turns)
                == "1\n00:00:00,000 --> 00:00:00,900\nSpeaker 1: Hello there.\n\n2\n00:00:01,000 --> 00:00:01,900\nWelcome <all>.\n\n"
                + "3\n00:00:02,000 --> 00:00:02,900\nSpeaker 2: Hi & thanks.\n")
    }

    @Test func vttTagsEveryCueWithItsSpeakerAndStillEscapesTheText() {
        #expect(
            SubtitleFormatter.vtt(turns: turns)
                == "WEBVTT\n\n00:00:00.000 --> 00:00:00.900\n<v Speaker 1>Hello there.\n\n00:00:01.000 --> 00:00:01.900\n<v Speaker 1>Welcome &lt;all&gt;.\n\n"
                + "00:00:02.000 --> 00:00:02.900\n<v Speaker 2>Hi &amp; thanks.\n")
    }

    @Test func noTurnsWritesTheSameEmptyFilesAsNoWords() {
        #expect(SubtitleFormatter.srt(turns: []) == SubtitleFormatter.srt(words: []))
        #expect(SubtitleFormatter.vtt(turns: []) == SubtitleFormatter.vtt(words: []))
    }

    @Test func cuesWithoutASpeakerWriteExactlyWhatTheyAlwaysDid() {
        let words = [word("Hi.", 0.5, 1.25), word("Bye.", 2, 2.5)]
        #expect(SubtitleFormatter.srt(words: words) == "1\n00:00:00,500 --> 00:00:01,250\nHi.\n\n2\n00:00:02,000 --> 00:00:02,500\nBye.\n")
        #expect(SubtitleFormatter.vtt(words: words) == "WEBVTT\n\n00:00:00.500 --> 00:00:01.250\nHi.\n\n00:00:02.000 --> 00:00:02.500\nBye.\n")
    }
}
