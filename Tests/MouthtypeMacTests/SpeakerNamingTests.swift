import AppKit
import Foundation
import MouthtypeTestSupport
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

private actor NamingGate {
    private var holding = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() { holding = true }
    func pass() async {
        guard holding else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() {
        holding = false
        waiter?.resume()
        waiter = nil
    }
}
private struct NamingDecoder: AudioFileDecoding {
    var gate = NamingGate()
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        await gate.pass()
        return DecodedAudioFile(samples: [0.1], durationSeconds: 4)
    }
}
private struct NamingEngine: Transcriber {
    let id = "naming", displayName = "Naming"
    static let words = [
        WordTiming(word: "Hello", start: 0, end: 0.5, confidence: 1), WordTiming(word: "there.", start: 0.5, end: 1.0, confidence: 1),
        WordTiming(word: "Hi.", start: 2.0, end: 2.5, confidence: 1), WordTiming(word: "Bye.", start: 3.0, end: 3.5, confidence: 1),
    ]
    static let text = "Hello there. Hi. Bye."
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: Self.text, words: Self.words, processingSeconds: 0, engineID: id)
    }
}
/// Two people, and the first one speaks again at the end.
private struct NamingSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {}
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        [SpeakerSpan(speaker: "a", start: 0, end: 1.5), SpeakerSpan(speaker: "b", start: 1.5, end: 2.8), SpeakerSpan(speaker: "a", start: 2.8, end: 4)]
    }
}

@MainActor private final class Questions {
    var asked: [[String]] = []
    var answers: [@MainActor (Bool) -> Void] = []
    /// Fails the test, without crashing the run, when that question was never asked.
    func answer(_ index: Int, _ replace: Bool) {
        guard answers.indices.contains(index) else {
            Issue.record("Question \(index) was never asked")
            return
        }
        answers[index](replace)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct SpeakerNamingTests {
    private static let unnamed = "Speaker 1: Hello there.\n\nSpeaker 2: Hi.\n\nSpeaker 1: Bye."
    private static let named = "Ana: Hello there.\n\nBo: Hi.\n\nAna: Bye."

    private func queue(
        gate: NamingGate = NamingGate(), defaults: UserDefaults = TestDefaults.make("speaker-naming"), speakers: Bool = true,
        canBegin: @escaping @MainActor () -> Bool = { true }, copy: @escaping @MainActor (String) -> Void = { _ in }
    ) -> FileTranscriptionQueue {
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: NamingDecoder(gate: gate), engine: NamingEngine()) }, canBegin: canBegin,
            makeSpeakerDiarizer: { NamingSpeakers() }, defaults: defaults, copy: copy)
        queue.setIdentifySpeakers(speakers)
        return queue
    }
    private func idle(_ queue: FileTranscriptionQueue) async { await pollUntil { !queue.isBusy } }
    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/a/\(name)") }
    private func done(_ queue: FileTranscriptionQueue, _ names: String...) async -> [FileTranscriptionModel] {
        queue.add(names.map(url))
        await idle(queue)
        return queue.items.map(\.model)
    }
    private func draft(_ queue: FileTranscriptionQueue, _ names: [Int: String], at index: Int = 0) throws -> SpeakerNaming {
        let naming = try #require(queue.speakerNaming(queue.items[index].id))
        for (speaker, name) in names { naming.names[speaker] = name }
        return naming
    }
    private func temporaryFolder() throws -> URL {
        let root = TestScratch.folder("speaker-naming")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func asking(_ queue: FileTranscriptionQueue) -> Questions {
        let questions = Questions()
        queue.askToReplace = { names, answer in
            questions.asked.append(names)
            questions.answers.append(answer)
        }
        return questions
    }

    // MARK: Where the names show

    @Test func theSheetListsEachSpeakerOnceWithTheirFirstLine() async throws {
        let queue = queue()
        _ = await done(queue, "talk.wav")
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        #expect(naming.speakers.map(\.number) == [1, 2])
        #expect(naming.speakers.map(\.firstLine) == ["Hello there.", "Hi."])
        #expect(naming.speakers.map(\.name) == [nil, nil] && naming.filename == "talk.wav")
        #expect(!naming.isDirty)
        naming.names[2] = "Bo"
        #expect(naming.isDirty)
        #expect(queue.apply(naming))
        let again = try #require(queue.speakerNaming(queue.items[0].id))
        #expect(again.speakers.map(\.name) == [nil, "Bo"] && again.names[2] == "Bo" && !again.isDirty)
    }

    @Test func namesShowInTheTranscriptCopyTextSRTAndWebVTT() async throws {
        var copied: [String] = []
        let queue = queue(copy: { copied.append($0) })
        let model = await done(queue, "talk.wav")[0]
        #expect(model.text == Self.unnamed)
        #expect(queue.apply(try draft(queue, [1: "Ana", 2: "Bo"])))
        #expect(model.text == Self.named)
        model.copy()
        #expect(copied == [Self.named])
        #expect(try model.export(as: .text) == Self.named)
        let root = try temporaryFolder()
        try model.save(to: root.appendingPathComponent("talk.txt"))
        try model.save(to: root.appendingPathComponent("talk.srt"), as: .srt)
        try model.save(to: root.appendingPathComponent("talk.vtt"), as: .webVTT)
        #expect(try String(contentsOf: root.appendingPathComponent("talk.txt"), encoding: .utf8) == Self.named)
        #expect(
            try String(contentsOf: root.appendingPathComponent("talk.srt"), encoding: .utf8)
                == "1\n00:00:00,000 --> 00:00:01,000\nAna: Hello there.\n\n2\n00:00:02,000 --> 00:00:02,500\nBo: Hi.\n\n3\n00:00:03,000 --> 00:00:03,500\nAna: Bye.\n")
        #expect(
            try String(contentsOf: root.appendingPathComponent("talk.vtt"), encoding: .utf8)
                == "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n<v Ana>Hello there.\n\n00:00:02.000 --> 00:00:02.500\n<v Bo>Hi.\n\n00:00:03.000 --> 00:00:03.500\n<v Ana>Bye.\n")
    }

    @Test func saveAllWritesTheNamesAndLeavesOtherFilesAlone() async throws {
        let queue = queue()
        _ = await done(queue, "one.wav", "two.wav")
        #expect(queue.apply(try draft(queue, [1: "Ana", 2: "Bo"])))
        for format in TranscriptFormat.allCases {
            let root = try temporaryFolder()
            #expect(queue.saveAll(to: root, as: format).saved.count == 2)
            let one = try String(contentsOf: root.appendingPathComponent("one.\(format.fileExtension)"), encoding: .utf8)
            let two = try String(contentsOf: root.appendingPathComponent("two.\(format.fileExtension)"), encoding: .utf8)
            #expect(one.contains("Ana") && one.contains("Bo") && !one.contains("Speaker"))
            #expect(two.contains("Speaker 1") && !two.contains("Ana"))
        }
    }

    @Test func wordsTimingsAndCountsDoNotChange() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        let turns = model.speakerTurns, words = model.words, count = model.wordCount
        #expect(queue.apply(try draft(queue, [1: "Ana Maria Lopez"])))
        #expect(model.words == words && model.plainText == NamingEngine.text && model.wordCount == count)
        #expect(model.speakerTurns.map(\.words) == turns.map(\.words) && model.speakerTurns.map(\.speaker) == turns.map(\.speaker))
    }

    @Test func twoSpeakersGivenOneNameStayTwo() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        #expect(queue.apply(try draft(queue, [1: "Sam", 2: "Sam"])))
        #expect(model.text == "Sam: Hello there.\n\nSam: Hi.\n\nSam: Bye.")
        #expect(model.speakerTurns.map(\.speaker) == [1, 2, 1])
        #expect(model.speakers.map(\.number) == [1, 2] && model.speakers.map(\.name) == ["Sam", "Sam"])
        // They can still be told apart and renamed again.
        #expect(queue.apply(try draft(queue, [2: "Bo"])))
        #expect(model.text == "Sam: Hello there.\n\nBo: Hi.\n\nSam: Bye.")
    }

    @Test func anEmptyNameGoesBackToTheNumber() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        #expect(queue.apply(try draft(queue, [1: "Ana", 2: "Bo"])))
        #expect(queue.apply(try draft(queue, [1: "  ", 2: ""])))
        #expect(model.text == Self.unnamed && model.speakers.map(\.name) == [nil, nil])
    }

    // MARK: Unsaved

    @Test func namingMarksTheTranscriptUnsavedAndSavingAgainWritesTheNames() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        let root = try temporaryFolder()
        try model.save(to: root.appendingPathComponent("before.txt"))
        model.markSaved(model.revision)
        #expect(!model.isUnsaved)
        let earlier = try #require(model.snapshot())
        #expect(queue.apply(try draft(queue, [1: "Ana", 2: "Bo"])))
        #expect(model.isUnsaved && queue.unsavedCount == 1 && queue.quitLosses.unsaved == 1)
        // A save panel opened before the names must not count as saving them.
        try model.save(earlier, to: root.appendingPathComponent("earlier.txt"), as: .text)
        #expect(model.isUnsaved)
        try model.save(try #require(model.snapshot()), to: root.appendingPathComponent("after.txt"), as: .text)
        #expect(!model.isUnsaved)
        #expect(try String(contentsOf: root.appendingPathComponent("after.txt"), encoding: .utf8) == Self.named)
    }

    @Test func savingTheSheetWithNothingChangedLeavesTheTranscriptSaved() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        model.copy()
        let revision = model.revision
        #expect(queue.apply(try draft(queue, [:])))
        #expect(!model.isUnsaved && model.revision == revision)
    }

    // MARK: The sheet and the transcript it was opened for

    @Test func switchingFilesUnderTheSheetStillNamesOnlyTheFileItWasOpenedFor() async throws {
        let queue = queue()
        let models = await done(queue, "one.wav", "two.wav")
        let naming = try draft(queue, [1: "Ana", 2: "Bo"])
        queue.select(queue.items[1].id)
        #expect(queue.apply(naming))
        #expect(models[0].text == Self.named && models[1].text == Self.unnamed)
    }

    @Test func openingTheSheetKeepsTheWindowOnThatFileWhileOthersRun() async throws {
        let gate = NamingGate()
        let queue = queue(gate: gate)
        _ = await done(queue, "one.wav")
        await gate.hold()
        queue.add([url("two.wav")])
        #expect(queue.shown?.id == queue.items[1].id)
        _ = try draft(queue, [:])
        #expect(queue.shown?.id == queue.items[0].id)
        await gate.release()
        await idle(queue)
        #expect(queue.shown?.id == queue.items[0].id)
    }

    @Test func aRunAgainThatFinishesUnderTheSheetIsNeverNamed() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        let naming = try draft(queue, [1: "Ana"])
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        await idle(queue)
        queue.setIdentifySpeakers(true)
        queue.retry(queue.items[0].id)
        await idle(queue)
        #expect(model.text == Self.unnamed)
        #expect(queue.namingBlocker(naming)?.contains("changed") == true)
        #expect(!queue.apply(naming))
        #expect(model.text == Self.unnamed && model.speakers.map(\.name) == [nil, nil])
        // What was typed is still there to read.
        #expect(naming.names[1] == "Ana" && naming.isDirty)
    }

    @Test func aSecondSheetCannotUndoTheFirstOnesNames() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        let first = try draft(queue, [1: "Ana", 2: "Bo"]), stale = try draft(queue, [1: "Cy"])
        #expect(queue.apply(first))
        #expect(!queue.apply(stale))
        #expect(model.text == Self.named)
    }

    @Test func namesWaitWhileTheFileIsBeingTranscribedAgain() async throws {
        let gate = NamingGate()
        let queue = queue(gate: gate)
        let model = await done(queue, "talk.wav")[0]
        let naming = try draft(queue, [1: "Ana", 2: "Bo"])
        await gate.hold()
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        #expect(model.isBusy && !model.canNameSpeakers)
        #expect(queue.namingBlocker(naming)?.contains("again") == true)
        #expect(!queue.apply(naming) && model.text == Self.unnamed)
        #expect(queue.speakerNaming(queue.items[0].id) == nil)
        // Cancelled, so the transcript the sheet was opened for is still the one there.
        queue.cancel()
        await gate.release()
        await idle(queue)
        #expect(queue.namingBlocker(naming) == nil && queue.apply(naming))
        #expect(model.text == Self.named)
    }

    @Test func namesWaitWhileARunAgainIsStillInLine() async throws {
        @MainActor final class Permit { var mayBegin = true }
        let permit = Permit()
        let queue = queue(canBegin: { permit.mayBegin })
        let model = await done(queue, "talk.wav")[0]
        let naming = try draft(queue, [1: "Ana"])
        permit.mayBegin = false
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        #expect(model.state == .idle && model.hasResult && !model.canNameSpeakers)
        #expect(!queue.apply(naming) && model.text == Self.unnamed)
    }

    @Test func aFileRemovedUnderTheSheetIsNotNamed() async throws {
        let queue = queue()
        let model = await done(queue, "one.wav", "two.wav")[0]
        let naming = try draft(queue, [1: "Ana"])
        queue.remove(queue.items[0].id)
        #expect(queue.namingBlocker(naming)?.contains("no longer") == true)
        #expect(!queue.apply(naming))
        #expect(model.text == Self.unnamed && queue.items[0].model.text == Self.unnamed)
    }

    @Test func theModelRefusesNamesMeantForAnEarlierTranscript() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        let earlier = model.revision
        #expect(model.nameSpeakers([1: "Ana", 2: "Bo"], revision: earlier))
        #expect(!model.nameSpeakers([1: "Cy"], revision: earlier))
        #expect(model.text == Self.named)
    }

    @Test func thereIsNothingToNameWithoutSpeakers() async throws {
        let queue = queue(speakers: false)
        let model = await done(queue, "talk.wav")[0]
        #expect(model.speakers.isEmpty && !model.canNameSpeakers && queue.speakerNaming(queue.items[0].id) == nil)
        #expect(!model.nameSpeakers([1: "Ana"], revision: model.revision) && model.text == NamingEngine.text)
    }

    // MARK: Running again

    @Test func runningAgainOverAnUnsavedTranscriptAsksFirst() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        #expect(queue.apply(try draft(queue, [1: "Ana", 2: "Bo"])))
        let questions = asking(queue)
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        #expect(questions.asked == [["talk.wav"]] && model.state == .finished && !queue.isBusy)
        questions.answer(0, false)
        #expect(model.state == .finished && model.text == Self.named && !queue.isBusy)
        queue.retry(queue.items[0].id)
        questions.answer(1, true)
        await idle(queue)
        #expect(model.text == NamingEngine.text)
    }

    @Test func runningAgainOverASavedTranscriptDoesNotAsk() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        #expect(queue.apply(try draft(queue, [1: "Ana"])))
        model.copy()
        let questions = asking(queue)
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        await idle(queue)
        #expect(questions.asked.isEmpty && model.text == NamingEngine.text)
    }

    @Test func tryingAgainOverAnUnsavedEarlierTranscriptAsksToo() async throws {
        let gate = NamingGate()
        let queue = queue(gate: gate)
        let model = await done(queue, "talk.wav")[0]
        await gate.hold()
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        queue.cancel()
        await gate.release()
        await idle(queue)
        #expect(model.state == .cancelled && model.isUnsaved)
        let questions = asking(queue)
        queue.retry(queue.items[0].id)
        #expect(questions.asked == [["talk.wav"]] && model.state == .cancelled)
    }

    @Test func addingDoneFilesAgainAsksOnceAboutTheUnsavedOnes() async throws {
        let queue = queue()
        let models = await done(queue, "one.wav", "two.wav", "three.wav")
        models[2].copy()
        let questions = asking(queue)
        queue.setIdentifySpeakers(false)
        queue.add([url("one.wav"), url("one.wav"), url("two.wav"), url("three.wav")])
        await idle(queue)
        #expect(questions.asked == [["one.wav", "two.wav"]])
        #expect(models.map(\.text) == [Self.unnamed, Self.unnamed, NamingEngine.text])
        questions.answer(0, true)
        await idle(queue)
        #expect(models.map(\.text) == [NamingEngine.text, NamingEngine.text, NamingEngine.text])
    }

    @Test func anAnswerDoesNotReplaceATranscriptThatChangedUnderTheQuestion() async throws {
        let queue = queue()
        let model = await done(queue, "talk.wav")[0]
        let naming = try draft(queue, [1: "Ana", 2: "Bo"])
        let questions = asking(queue)
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        #expect(queue.apply(naming))
        questions.answer(0, true)
        await idle(queue)
        #expect(model.state == .finished && model.text == Self.named)
    }

    @Test func theRunAgainQuestionDefaultsToCancel() {
        let one = FileTranscriptionPanels.replaceAlert(["talk.wav"]), two = FileTranscriptionPanels.replaceAlert(["a.wav", "b.wav"])
        #expect(one.messageText == "Replace 1 unsaved transcript?")
        #expect(one.informativeText.contains("talk.wav") && one.informativeText.contains("names"))
        #expect(two.messageText == "Replace 2 unsaved transcripts?")
        #expect(one.buttons.map(\.title) == ["Cancel", "Run Again"])
        #expect(one.buttons.map(\.keyEquivalent) == ["\r", ""])
        #expect(one.buttons.map(\.hasDestructiveAction) == [false, true])
    }

    @Test func theTranscribeWindowAsksBeforeReplacing() {
        let queue = queue()
        let controller = FileTranscriptionWindow(queue: queue)
        #expect(queue.askToReplace != nil)
        controller.window?.delegate = nil
    }

    // MARK: Nothing is kept

    @Test func namingWritesNoFileAndNoPreference() async throws {
        let root = try temporaryFolder()
        try Data("audio".utf8).write(to: root.appendingPathComponent("talk.wav"))
        let defaults = TestDefaults.make("speaker-naming-clean")
        let queue = queue(defaults: defaults)
        queue.add([root.appendingPathComponent("talk.wav")])
        await idle(queue)
        let keys = Set(defaults.dictionaryRepresentation().keys)
        #expect(queue.apply(try draft(queue, [1: "Ana", 2: "Bo"])))
        #expect(Set(defaults.dictionaryRepresentation().keys) == keys)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["talk.wav"])
    }

    @Test func theCommandLinesJSONCarriesNumbersNotNames() throws {
        var turn = SpeakerTurn(speaker: 1, words: NamingEngine.words)
        turn.rename("Ana")
        let result = AudioFileTranscript(
            transcription: Transcription(text: NamingEngine.text, words: NamingEngine.words, processingSeconds: 0, engineID: "naming"),
            durationSeconds: 4, speakerTurns: [turn])
        let json = try FileTranscriptionCommand.render(result, format: .json)
        #expect(!json.contains("Ana") && !json.contains("\"name\""))
        #expect(json.contains("\"speaker\":1"))
    }
}
