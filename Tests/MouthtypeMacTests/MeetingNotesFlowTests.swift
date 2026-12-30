import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

/// A stand-in for the Thorough model as the window sees it.
@MainActor
final class FakeNotesModel: MeetingNotesModel {
    var notesModelName = "Fake model"
    var notesModelSizeMB = 5_150
    var notesModelStatus = NotesModelStatus.downloaded
    var downloads = 0
    var holds = 0
    var releases = 0
    var prompts: [MeetingNotesPrompt] = []
    var cancellations = 0
    var reply: @MainActor (Int) async throws -> String = { FakeNotesModel.notes("Call \($0).", items: ["Speaker 2 sends it."]) }
    /// What a merge gets back: the summary alone, under the same number as `reply` would have had.
    var mergeReply: @MainActor (Int) async throws -> String = { "SUMMARY\nCall \($0)." }

    static func notes(_ summary: String, items: [String] = []) -> String {
        "SUMMARY\n\(summary)\nACTION ITEMS\n" + (items.isEmpty ? "NONE" : items.map { "- \($0)" }.joined(separator: "\n"))
    }

    func downloadNotesModel() { downloads += 1 }
    func cancelNotesModelDownload() {}
    func holdNotesModel() { holds += 1 }
    func releaseNotesModel() { releases += 1 }
    func generate(_ prompt: MeetingNotesPrompt) async throws -> String {
        prompts.append(prompt)
        do {
            return try await prompt.user.hasPrefix("[[MT-NOTES-") ? mergeReply(prompts.count) : reply(prompts.count)
        } catch is CancellationError {
            cancellations += 1
            throw CancellationError()
        }
    }
}

struct EnglishNotes: LanguageDetector {
    var language: DictationLanguage = .english
    func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] { [] }
    func bestGuess(for text: String) -> (language: DictationLanguage, confidence: Double)? { (language, 1) }
}

private struct LongDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1], durationSeconds: 3_600)
    }
}

/// `count` words in sentences of ten, timed so subtitles can be made of them.
private struct LongEngine: Transcriber {
    let id = "long", displayName = "Long"
    var count = 8
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        let words = (0..<count).map { "w\($0)" + ($0 % 10 == 9 ? "." : "") }
        return Transcription(
            text: words.joined(separator: " "),
            words: words.enumerated().map { WordTiming(word: $0.element, start: Double($0.offset), end: Double($0.offset) + 0.5, confidence: 1) },
            processingSeconds: 0, engineID: id)
    }
}

private struct OneSpeaker: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws { await report(.cached) }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] { [SpeakerSpan(speaker: "a", start: 0, end: 100_000)] }
}

@MainActor @Suite struct MeetingNotesFlowTests {
    private let model = FakeNotesModel()

    /// A finished meeting, long enough for three blocks when `words` is 7,000.
    private func meeting(
        words: Int = 8, detector: any LanguageDetector = EnglishNotes(), copy: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> (FileTranscriptionQueue, FileTranscriptionModel) {
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: LongDecoder(), engine: LongEngine(count: words)) },
            defaults: TestDefaults.make("meeting-notes"), notesModel: model, languageDetector: detector, copy: copy)
        queue.add([URL(fileURLWithPath: "/not-opened/meeting.wav")], identifyingSpeakers: true)
        await pollUntil { queue.items.first?.model.state == .finished }
        return (queue, try #require(queue.items.first?.model))
    }

    private func make(_ queue: FileTranscriptionQueue) async throws {
        let item = try #require(queue.items.first)
        queue.makeNotes(item.id)
        await pollUntil { !item.model.isMakingNotes && model.releases == model.holds }
    }

    @Test func aNamedSpeakersLongTurnKeepsTheNameInEveryPrompt() async throws {
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: LongDecoder(), engine: LongEngine(count: 3_500)) },
            makeSpeakerDiarizer: { OneSpeaker() }, defaults: TestDefaults.make("meeting-notes"), notesModel: model,
            languageDetector: EnglishNotes(), copy: { _ in })
        queue.add([URL(fileURLWithPath: "/not-opened/meeting.wav")], identifyingSpeakers: true)
        await pollUntil { queue.items.first?.model.state == .finished }
        let naming = try #require(queue.speakerNaming(queue.items[0].id))
        naming.names[1] = "Maya"
        #expect(queue.apply(naming))

        try await make(queue)

        // Three blocks of her one turn, then the merge.
        try #require(model.prompts.count == 4)
        #expect(model.prompts.prefix(3).allSatisfy { $0.user.contains("\nMaya: w") })
    }

    @Test func quitCountsNotesOnlyWhileTheyAreBeingMade() async throws {
        let (queue, transcription) = try await meeting()
        transcription.copy()
        let reply = DownloadGate()
        model.reply = { _ in
            await reply.wait()
            return FakeNotesModel.notes("Done.")
        }
        #expect(queue.quitLosses == FileTranscriptionQueue.QuitLosses())
        queue.makeNotes(queue.items[0].id)
        await pollUntil { model.prompts.count == 1 }
        let losses = queue.quitLosses
        #expect(losses == FileTranscriptionQueue.QuitLosses(makingNotes: true))
        let alert = FileTranscriptionPanels.quitAlert(losses)
        #expect(alert.messageText == "Quit with notes still being made?")
        #expect(alert.informativeText == "The notes won\u{2019}t be finished.")
        let both = FileTranscriptionPanels.quitAlert(.init(unsaved: 1, waiting: 1, makingNotes: true))
        #expect(both.messageText == "Quit with 1 unsaved transcript, notes still being made and 1 file waiting?")
        #expect(
            both.informativeText
                == "Copy or save it before quitting, or it\u{2019}s lost. The notes won\u{2019}t be finished. Waiting files won\u{2019}t be transcribed.")

        await reply.release()
        await pollUntil { !transcription.isMakingNotes }
        #expect(queue.quitLosses == FileTranscriptionQueue.QuitLosses(unsaved: 1))
    }

    @Test func onlyAMeetingWithATranscriptOffersNotes() async throws {
        let (queue, _) = try await meeting()
        queue.add([URL(fileURLWithPath: "/not-opened/interview.wav")])
        await pollUntil { queue.items.last?.model.state == .finished }
        #expect(queue.canMakeNotes(queue.items[0]) && !queue.canMakeNotes(queue.items[1]))
        queue.select(queue.items[1].id)
        FileTranscriptionPanels.makeNotes(queue: queue) { _, _ in
            Issue.record("A plain file asked about notes")
            return true
        }
        queue.makeNotes(queue.items[1].id)
        #expect(!queue.items[1].model.isMakingNotes && model.holds == 0)

        let without = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: LongDecoder(), engine: LongEngine()) }, defaults: TestDefaults.make("meeting-notes"),
            copy: { _ in })
        without.add([URL(fileURLWithPath: "/not-opened/meeting.wav")], identifyingSpeakers: true)
        await pollUntil { without.items.first?.model.state == .finished }
        #expect(without.items.first.map(without.canMakeNotes) == false)
    }

    @Test func aMissingModelOffersTheDownloadAndStartsNothingByItself() async throws {
        model.notesModelStatus = .missing(failure: nil)
        let (queue, transcription) = try await meeting()
        #expect(model.downloads == 0 && model.holds == 0)
        var asked: [String] = []
        FileTranscriptionPanels.makeNotes(queue: queue) { name, size in
            asked.append("\(name) \(size)")
            return false
        }
        #expect(asked == ["Fake model 5150"] && model.downloads == 0)
        FileTranscriptionPanels.makeNotes(queue: queue) { _, _ in true }
        #expect(model.downloads == 1 && model.holds == 0 && !transcription.isMakingNotes && model.prompts.isEmpty)

        model.notesModelStatus = .downloading(fraction: 0.5)
        FileTranscriptionPanels.makeNotes(queue: queue) { _, _ in
            Issue.record("Asked while downloading")
            return true
        }
        #expect(model.downloads == 1)
        model.notesModelStatus = .downloaded
        #expect(!transcription.isMakingNotes)
        FileTranscriptionPanels.makeNotes(queue: queue) { _, _ in
            Issue.record("Asked with the model on disk")
            return false
        }
        await pollUntil { transcription.notes != nil }
        #expect(model.downloads == 1)
    }

    @Test func notesGoAboveTheTranscriptInCopyAndTextAndNowhereElse() async throws {
        var copied: [String] = []
        let (queue, transcription) = try await meeting(copy: { copied.append($0) })
        let text = transcription.text
        let srt = try transcription.export(as: .srt)
        let vtt = try transcription.export(as: .webVTT)
        transcription.copy()
        #expect(copied == [text])
        #expect(try transcription.export(as: .text) == text && !transcription.isUnsaved)

        try await make(queue)
        #expect(model.holds == 1 && model.releases == 1)
        // New notes are not on the clipboard or in any file yet.
        #expect(transcription.isUnsaved && transcription.text == text)
        let expected = "Summary\n\nCall 1.\n\nAction items\n\n- Speaker 2 sends it.\n\nTranscript\n\n" + text
        #expect(try transcription.export(as: .text) == expected)
        #expect(try transcription.export(as: .srt) == srt)
        #expect(try transcription.export(as: .webVTT) == vtt)

        let folder = TestScratch.folder("meeting-notes-save")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try transcription.save(to: folder.appendingPathComponent("a.srt"), as: .srt)
        #expect(transcription.isUnsaved)
        #expect(queue.saveAll(to: folder, as: .webVTT).saved.count == 1 && transcription.isUnsaved)
        transcription.copy()
        #expect(copied.last == expected && !transcription.isUnsaved)

        // Again replaces them.
        try await make(queue)
        #expect(transcription.notes?.summary == "Call 2." && transcription.isUnsaved)
        try transcription.save(to: folder.appendingPathComponent("a.txt"), as: .text)
        #expect(!transcription.isUnsaved)
        #expect(try String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8).hasPrefix("Summary\n\nCall 2."))
    }

    @Test func notesSwapTheRawLabelForAHeadingOverTheTranscript() async throws {
        let (queue, transcription) = try await meeting()
        queue.add([URL(fileURLWithPath: "/not-opened/interview.wav")])
        await pollUntil { queue.items.last?.model.state == .finished }
        queue.select(queue.items[0].id)
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {})
        #expect(view.rawLabel == "Raw \u{00B7} No cleanup" && view.transcriptHeading == nil)

        try await make(queue)
        #expect(transcription.notes != nil)
        #expect(view.rawLabel == nil && view.transcriptHeading == "Transcript")

        queue.select(queue.items[1].id)
        #expect(view.rawLabel == "Raw \u{00B7} No cleanup" && view.transcriptHeading == nil)
    }

    @Test func theHeaderAndButtonSayWhatNotesChange() async throws {
        let (queue, transcription) = try await meeting(words: 1_200)
        let view = FileTranscriptionView(queue: queue, choose: {}, save: {}, saveAll: {}, clearFinished: {})
        let count = "\(1_200.formatted()) words"
        #expect(view.wordsTitle == "Transcript \u{00B7} \(count)" && view.notesButtonTitle == "Make notes")
        model.notesModelStatus = .missing(failure: nil)
        #expect(view.notesButtonTitle == "Make notes\u{2026}")

        model.notesModelStatus = .downloaded
        try await make(queue)
        #expect(transcription.notes != nil)
        #expect(view.wordsTitle == "Notes \u{00B7} Transcript, \(count)" && view.notesButtonTitle == "Make notes again")
        model.notesModelStatus = .missing(failure: nil)
        #expect(view.notesButtonTitle == "Make notes again\u{2026}")
    }

    @Test func aFailureOnTheThirdBlockKeepsTheTranscriptAndTheEarlierNotes() async throws {
        let (queue, transcription) = try await meeting(words: 3_500)
        let text = transcription.text
        try await make(queue)
        let earlier = try #require(transcription.notes)
        #expect(model.prompts.count == 4)

        model.reply = { number in
            if number == 7 { throw CleanerError.failed("boom") }
            return FakeNotesModel.notes("Later \(number).")
        }
        try await make(queue)
        #expect(model.prompts.count == 7)
        #expect(transcription.notes == earlier && transcription.text == text && transcription.state == .finished)
        #expect(transcription.notesMessage == "Mouthtype couldn\u{2019}t make notes.")

        model.reply = { _ in "not notes" }
        try await make(queue)
        #expect(transcription.notes == earlier && transcription.text == text)
        #expect(transcription.notesMessage == "Mouthtype couldn\u{2019}t make notes because the model\u{2019}s reply wasn\u{2019}t usable.")
    }

    @Test(arguments: [1, 2])
    func cancelKeepsTheTranscriptAndAnyEarlierNotes(during call: Int) async throws {
        let (queue, transcription) = try await meeting(words: 3_500)
        try await make(queue)
        let earlier = try #require(transcription.notes)
        let before = model.prompts.count
        model.reply = { number in
            if number == before + call { try await Task.sleep(for: .seconds(60)) }
            return FakeNotesModel.notes("Later.")
        }
        queue.makeNotes(queue.items[0].id)
        await pollUntil { model.prompts.count == before + call }
        #expect(transcription.notesProgress?.text == "Making notes\u{2026} \(call) of 4")
        #expect(!queue.canMakeNotes(queue.items[0]))
        transcription.cancelNotes()
        #expect(!transcription.isMakingNotes && transcription.notesMessage == "Stopped making notes.")
        await pollUntil { model.releases == model.holds }
        #expect(model.cancellations == 1 && model.prompts.count == before + call)
        #expect(transcription.notes == earlier && transcription.hasResult && transcription.state == .finished)
    }

    @Test(arguments: ["remove", "close", "clear"])
    func leavingTheListOrClosingTheWindowStopsTheNotes(how: String) async throws {
        let (queue, transcription) = try await meeting()
        model.reply = { _ in
            try await Task.sleep(for: .seconds(60))
            return ""
        }
        queue.makeNotes(queue.items[0].id)
        await pollUntil { model.prompts.count == 1 }
        switch how {
        case "remove": queue.remove(queue.items[0].id)
        case "clear": queue.clearFinished()
        default:
            let window = FileTranscriptionWindow(queue: queue)
            window.windowWillClose(Notification(name: .init("close")))
            window.window?.delegate = nil
        }
        #expect(!transcription.isMakingNotes)
        await pollUntil { model.releases == 1 }
        #expect(model.cancellations == 1)
    }

    @Test func aNewTranscriptDropsTheNotesMadeFromTheOldOne() async throws {
        let folder = TestScratch.folder("meeting-notes-rerun")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("meeting.wav")
        try Data("one".utf8).write(to: file)
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: LongDecoder(), engine: LongEngine()) }, defaults: TestDefaults.make("meeting-notes"),
            notesModel: model, languageDetector: EnglishNotes(), copy: { _ in })
        queue.add([file], identifyingSpeakers: true)
        await pollUntil { queue.items.first?.model.state == .finished }
        let transcription = try #require(queue.items.first?.model)
        try await make(queue)
        #expect(transcription.notes != nil)
        let revision = transcription.revision
        try Data("longer".utf8).write(to: file)
        queue.add([file], identifyingSpeakers: true)
        await pollUntil { transcription.state == .finished && transcription.revision > revision }
        #expect(transcription.notes == nil && transcription.notesMessage == nil)
    }

    @Test func aLanguageThoroughDoesntRunInIsSaidAndNothingIsAsked() async throws {
        let (queue, transcription) = try await meeting(detector: EnglishNotes(language: .korean))
        try await make(queue)
        #expect(transcription.notesMessage == "Notes aren\u{2019}t available for Korean transcripts yet.")
        #expect(model.holds == 0 && model.prompts.isEmpty && transcription.notes == nil)
    }
}
