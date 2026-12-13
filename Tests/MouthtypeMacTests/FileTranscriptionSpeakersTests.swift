import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

private actor SpeakerGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(); waiter = nil }
}
private struct SpeakerFileDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1, 0.2], durationSeconds: 3)
    }
}
private struct SpeakerFileEngine: Transcriber {
    let id = "speakers", displayName = "Speakers"
    static let words = [
        WordTiming(word: "Hello", start: 0, end: 0.5, confidence: 1), WordTiming(word: "there.", start: 0.5, end: 1.0, confidence: 1),
        WordTiming(word: "Hi.", start: 2.0, end: 2.5, confidence: 1),
    ]
    static let text = "Hello there. Hi."
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: Self.text, words: Self.words, processingSeconds: 0, engineID: id)
    }
}
private struct SpeakerFailure: Error {}
private final class FakeSpeakers: SpeakerDiarizing, @unchecked Sendable {
    var gate: SpeakerGate?
    var reports: [EnginePreparation] = [.cached]
    var prepareError: (any Error)?
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
        for preparation in reports { await report(preparation) }
        await gate?.wait()
        if let prepareError { throw prepareError }
    }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        [SpeakerSpan(speaker: "a", start: 0, end: 1.5), SpeakerSpan(speaker: "b", start: 1.5, end: 3)]
    }
}

@MainActor @Suite struct FileTranscriptionSpeakersTests {
    private func defaults() -> UserDefaults {
        let name = "file-speakers-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
    private func model(speakers: FakeSpeakers, defaults: UserDefaults, made: @escaping @MainActor () -> Void = {}) -> FileTranscriptionModel {
        FileTranscriptionModel(
            makeJob: { AudioFileTranscription(decoder: SpeakerFileDecoder(), engine: SpeakerFileEngine()) },
            makeSpeakerDiarizer: {
                made()
                return speakers
            }, defaults: defaults, copy: { _ in })
    }
    private func settled(_ model: FileTranscriptionModel) async {
        for _ in 0..<500 where model.isBusy { await Task.yield() }
    }
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func identifySpeakersIsOffByDefaultAndRemembered() {
        let suite = defaults()
        #expect(model(speakers: FakeSpeakers(), defaults: suite).identifySpeakers == false)
        model(speakers: FakeSpeakers(), defaults: suite).setIdentifySpeakers(true)
        #expect(model(speakers: FakeSpeakers(), defaults: suite).identifySpeakers)
        let again = model(speakers: FakeSpeakers(), defaults: suite)
        again.setIdentifySpeakers(false)
        #expect(!model(speakers: FakeSpeakers(), defaults: suite).identifySpeakers)
    }

    @Test func withTheCheckboxOffEveryOutputIsExactlyWhatItWasBefore() async throws {
        var made = 0
        let model = model(speakers: FakeSpeakers(), defaults: defaults(), made: { made += 1 })
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        model.start(root.appendingPathComponent("talk.wav"))
        await settled(model)
        #expect(model.state == .finished)
        #expect(made == 0)
        #expect(model.text == SpeakerFileEngine.text && model.plainText == SpeakerFileEngine.text)
        #expect(model.speakerTurns.isEmpty && model.speakerNotice == nil)
        let txt = root.appendingPathComponent("talk.txt"), srt = root.appendingPathComponent("talk.srt"), vtt = root.appendingPathComponent("talk.vtt")
        try model.save(to: txt)
        try model.save(to: srt, as: .srt)
        try model.save(to: vtt, as: .webVTT)
        #expect(try Data(contentsOf: txt) == Data(SpeakerFileEngine.text.utf8))
        #expect(try Data(contentsOf: srt) == Data(SubtitleFormatter.srt(words: SpeakerFileEngine.words).utf8))
        #expect(try Data(contentsOf: vtt) == Data(SubtitleFormatter.vtt(words: SpeakerFileEngine.words).utf8))
        #expect(
            try String(contentsOf: srt, encoding: .utf8) == "1\n00:00:00,000 --> 00:00:01,000\nHello there.\n\n2\n00:00:02,000 --> 00:00:02,500\nHi.\n")
    }

    @Test func withTheCheckboxOnTheTextAndAllThreeExportsCarrySpeakerLabels() async throws {
        let model = model(speakers: FakeSpeakers(), defaults: defaults())
        model.setIdentifySpeakers(true)
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        model.start(root.appendingPathComponent("talk.wav"))
        await settled(model)
        #expect(model.state == .finished && model.speakerNotice == nil)
        #expect(model.text == "Speaker 1: Hello there.\n\nSpeaker 2: Hi.")
        #expect(model.plainText == SpeakerFileEngine.text)
        #expect(model.wordCount == 3)
        let txt = root.appendingPathComponent("talk.txt"), srt = root.appendingPathComponent("talk.srt"), vtt = root.appendingPathComponent("talk.vtt")
        try model.save(to: txt)
        try model.save(to: srt, as: .srt)
        try model.save(to: vtt, as: .webVTT)
        #expect(try String(contentsOf: txt, encoding: .utf8) == "Speaker 1: Hello there.\n\nSpeaker 2: Hi.")
        #expect(
            try String(contentsOf: srt, encoding: .utf8)
                == "1\n00:00:00,000 --> 00:00:01,000\nSpeaker 1: Hello there.\n\n2\n00:00:02,000 --> 00:00:02,500\nSpeaker 2: Hi.\n")
        #expect(
            try String(contentsOf: vtt, encoding: .utf8)
                == "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n<v Speaker 1>Hello there.\n\n00:00:02.000 --> 00:00:02.500\n<v Speaker 2>Hi.\n")
    }

    @Test func aFailedDownloadReportsItAndStillGivesThePlainTranscript() async throws {
        let speakers = FakeSpeakers()
        speakers.prepareError = SpeakerFailure()
        let model = model(speakers: speakers, defaults: defaults())
        model.setIdentifySpeakers(true)
        model.start(URL(fileURLWithPath: "/a/talk.wav"))
        await settled(model)
        #expect(model.state == .finished)
        #expect(model.text == SpeakerFileEngine.text)
        #expect(model.speakerNotice?.contains("couldn't be downloaded") == true)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: destination) }
        try model.save(to: destination, as: .srt)
        #expect(try String(contentsOf: destination, encoding: .utf8) == SubtitleFormatter.srt(words: SpeakerFileEngine.words))
    }

    @Test func theDownloadShowsItsProgressThenHandsOverToTranscribing() async {
        let speakers = FakeSpeakers()
        let gate = SpeakerGate()
        speakers.gate = gate
        speakers.reports = [.progress(ModelDownloadProgress(fraction: 0.25, knownTotalBytes: 22_000_000))]
        let model = model(speakers: speakers, defaults: defaults())
        model.setIdentifySpeakers(true)
        model.start(URL(fileURLWithPath: "/a/talk.wav"))
        for _ in 0..<500 where await !gate.entered { await Task.yield() }
        #expect(model.state == .downloadingSpeakerModel && model.isBusy)
        #expect(model.speakerModelProgress?.fraction == 0.25)
        await gate.release()
        await settled(model)
        #expect(model.state == .finished)
    }

    @Test func theCheckboxCannotChangeWhileARunIsGoing() async {
        let speakers = FakeSpeakers()
        let gate = SpeakerGate()
        speakers.gate = gate
        let model = model(speakers: speakers, defaults: defaults())
        model.setIdentifySpeakers(true)
        model.start(URL(fileURLWithPath: "/a/talk.wav"))
        for _ in 0..<500 where await !gate.entered { await Task.yield() }
        model.setIdentifySpeakers(false)
        #expect(model.identifySpeakers)
        await gate.release()
        await settled(model)
    }

    @Test func aLabeledResultSurvivesAFailedNextFile() async {
        var runs = 0
        let model = FileTranscriptionModel(
            makeJob: {
                runs += 1
                if runs == 2 { throw AudioFileError.invalidAudio }
                return AudioFileTranscription(decoder: SpeakerFileDecoder(), engine: SpeakerFileEngine())
            }, makeSpeakerDiarizer: { FakeSpeakers() }, defaults: defaults(), copy: { _ in })
        model.setIdentifySpeakers(true)
        model.start(URL(fileURLWithPath: "/a/first.wav"))
        await settled(model)
        let kept = model.text
        model.start(URL(fileURLWithPath: "/a/second.wav"))
        await settled(model)
        #expect(kept == "Speaker 1: Hello there.\n\nSpeaker 2: Hi.")
        #expect(model.text == kept && !model.speakerTurns.isEmpty)
    }
}
