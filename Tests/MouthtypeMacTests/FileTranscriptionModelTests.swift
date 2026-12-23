import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

private actor ImportGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(); waiter = nil }
}
private struct ImportDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: [0.1, 0.2], durationSeconds: 1)
    }
}
private struct ImportEngine: Transcriber {
    let id = "test", displayName = "Test"
    let gate: ImportGate?
    var text = "Émilie 世界 👋\nSecond line."
    var words: [WordTiming] = []
    func prepare() async throws { Issue.record("Unexpected preparation") }
    func transcribe(samples: [Float]) async throws -> Transcription {
        await gate?.wait()
        return Transcription(text: text, words: words, processingSeconds: 0, engineID: id)
    }
}

@MainActor @Suite struct FileTranscriptionModelTests {
    private func settled(_ model: FileTranscriptionModel) async {
        for _ in 0..<500 where model.isBusy { await Task.yield() }
    }
    @Test func successfulImportNeverCopiesUntilExplicitActionAndExportsExactUnicode() async throws {
        var copies: [String] = []
        let engine = ImportEngine(gate: nil)
        let model = FileTranscriptionModel(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: engine) }, copy: { copies.append($0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.wav")
        let originalData = Data("original contents".utf8)
        try originalData.write(to: original)
        model.start(original)
        await settled(model)
        #expect(model.state == .finished)
        #expect(model.text == engine.text)
        #expect(copies.isEmpty)
        model.copy()
        #expect(copies == [engine.text])
        let exported = root.appendingPathComponent("transcript.txt")
        try model.save(to: exported)
        #expect(try Data(contentsOf: exported) == Data(engine.text.utf8))
        #expect(throws: (any Error).self) { try model.save(to: original) }
        #expect(try Data(contentsOf: original) == originalData)
    }
    @Test func cancellingHoldsActivityUntilUnderlyingInferenceSettles() async {
        let gate = ImportGate()
        let job = AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: gate))
        let model = FileTranscriptionModel(makeJob: { job }, copy: { _ in Issue.record("Unexpected clipboard action") })
        model.start(URL(fileURLWithPath: "/audio.wav"))
        for _ in 0..<200 where await !gate.entered { await Task.yield() }
        #expect(model.isBusy)
        model.cancel()
        #expect(model.state == .cancelling)
        #expect(model.isBusy)
        await gate.release()
        await settled(model)
        #expect(model.state == .cancelled)
        #expect(model.text.isEmpty)
        #expect(!model.isBusy)
    }
    @Test func cancellingANewRunKeepsTheLastCompletedResult() async {
        let gate = ImportGate()
        var runs = 0
        let model = FileTranscriptionModel(
            makeJob: {
                runs += 1
                return AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: runs == 1 ? nil : gate))
            }, copy: { _ in })
        model.start(URL(fileURLWithPath: "/first.wav"))
        await settled(model)
        let kept = model.text
        #expect(model.state == .finished && !kept.isEmpty)
        model.start(URL(fileURLWithPath: "/second.wav"))
        for _ in 0..<200 where await !gate.entered { await Task.yield() }
        model.cancel()
        await gate.release()
        await settled(model)
        #expect(model.state == .cancelled)
        #expect(model.text == kept && model.filename == "first.wav" && model.hasResult)
        #expect(model.failedFilename == nil)
    }
    @Test func busyAppDoesNotCreateJobAndEmptySpeechIsTruthful() async {
        var jobs = 0
        let blocked = FileTranscriptionModel(
            makeJob: {
                jobs += 1; throw AudioFileError.busy
            }, canBegin: { false }, copy: { _ in })
        blocked.start(URL(fileURLWithPath: "/audio.wav"))
        #expect(jobs == 0)
        #expect(blocked.state == .failed)
        let model = FileTranscriptionModel(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil, text: "")) }, copy: { _ in Issue.record("Empty speech copied") })
        model.start(URL(fileURLWithPath: "/audio.wav"))
        await settled(model)
        #expect(model.state == .empty)
        #expect(!model.hasResult)
        model.copy()
    }
    @Test func failedExportKeepsResultAndSourceAliasesAreRefused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.wav")
        try Data("unchanged".utf8).write(to: source)
        let alias = root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        var activityChanges = 0
        let model = FileTranscriptionModel(
            makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil)) },
            activityChanged: { activityChanges += 1 }, copy: { _ in })
        model.start(source)
        await settled(model)
        #expect(activityChanges == 2 && !model.isBusy)
        #expect(throws: AudioFileError.cannotReplaceSource) { try model.save(to: alias) }
        #expect(throws: (any Error).self) { try model.save(to: root.appendingPathComponent("missing/result.txt")) }
        #expect(model.state == .finished && model.hasResult)
        #expect(try Data(contentsOf: source) == Data("unchanged".utf8))
    }

    @Test func subtitleExportWritesFileRelativeEngineTimingsPastTheFirstThirtySeconds() async throws {
        let words = [
            WordTiming(word: "Before", start: 28.5, end: 29.4, confidence: 1), WordTiming(word: "the", start: 29.4, end: 29.8, confidence: 1),
            WordTiming(word: "boundary.", start: 29.8, end: 30.4, confidence: 1),
            WordTiming(word: "After", start: 30.5, end: 31.0, confidence: 1), WordTiming(word: "it.", start: 31.0, end: 31.5, confidence: 1),
        ]
        let engine = ImportEngine(gate: nil, text: "Before the boundary. After it.", words: words)
        let model = FileTranscriptionModel(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: engine) }, copy: { _ in })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        model.start(root.appendingPathComponent("long.wav"))
        await settled(model)
        #expect(model.hasWords)
        let srt = root.appendingPathComponent("long.srt")
        try model.save(to: srt, as: .srt)
        #expect(
            try String(contentsOf: srt, encoding: .utf8)
                == "1\n00:00:28,500 --> 00:00:30,400\nBefore the boundary.\n\n2\n00:00:30,500 --> 00:00:31,500\nAfter it.\n")
        let vtt = root.appendingPathComponent("long.vtt")
        try model.save(to: vtt, as: .webVTT)
        #expect(try String(contentsOf: vtt, encoding: .utf8).hasPrefix("WEBVTT\n\n00:00:28.500 --> 00:00:30.400\n"))
    }

    @Test func subtitleExportIsRefusedWithoutWordTimings() async throws {
        let model = FileTranscriptionModel(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil)) }, copy: { _ in })
        model.start(URL(fileURLWithPath: "/a/plain.wav"))
        await settled(model)
        #expect(model.hasResult && !model.hasWords)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).srt")
        #expect(throws: AudioFileError.noWordTimings) { try model.save(to: destination, as: .srt) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func droppedSupportedFileStartsTranscribingTheFirstOne() async {
        var started: [String] = []
        let model = FileTranscriptionModel(
            makeJob: {
                started.append("job"); return AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil))
            }, copy: { _ in })
        #expect(model.drop([URL(fileURLWithPath: "/a/first.MP3"), URL(fileURLWithPath: "/a/second.txt")]))
        await settled(model)
        #expect(started == ["job"] && model.state == .finished && model.filename == "first.MP3")
    }

    @Test func droppedFolderWithAnAudioSuffixShowsTheUnsupportedFormatError() async throws {
        var jobs = 0
        let model = FileTranscriptionModel(
            makeJob: {
                jobs += 1; return AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil))
            }, copy: { _ in })
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/recording.wav")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        #expect(!model.drop([folder]))
        #expect(jobs == 0 && model.state == .failed && model.errorMessage == AudioFileError.unsupportedFormat.errorDescription)
    }

    @Test func droppedUnsupportedFileShowsTheUnsupportedFormatErrorAndKeepsTheResult() async {
        var jobs = 0
        let model = FileTranscriptionModel(
            makeJob: {
                jobs += 1; return AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil))
            }, copy: { _ in })
        #expect(!model.drop([]))
        model.start(URL(fileURLWithPath: "/a/good.wav"))
        await settled(model)
        let kept = model.text
        #expect(!model.drop([URL(fileURLWithPath: "/a/clip.webm")]))
        #expect(jobs == 1 && model.state == .failed)
        #expect(model.failedFilename == "clip.webm" && model.errorMessage == AudioFileError.unsupportedFormat.errorDescription)
        #expect(model.text == kept && model.filename == "good.wav")
    }

    @Test func dropsAreIgnoredWhileATranscriptionRuns() async {
        let gate = ImportGate()
        var jobs = 0
        let model = FileTranscriptionModel(
            makeJob: {
                jobs += 1; return AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: gate))
            }, copy: { _ in })
        model.start(URL(fileURLWithPath: "/a/one.wav"))
        for _ in 0..<200 where await !gate.entered { await Task.yield() }
        #expect(!model.drop([URL(fileURLWithPath: "/a/two.wav")]))
        #expect(!model.drop([URL(fileURLWithPath: "/a/three.txt")]))
        #expect(jobs == 1 && model.state == .transcribing && model.filename == "one.wav" && model.errorMessage == nil)
        await gate.release()
        await settled(model)
        #expect(model.state == .finished)
    }

    @Test func failedImportKeepsThePreviousResultAndNamesTheFileThatFailed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good.wav"), bad = root.appendingPathComponent("bad.wav")
        try Data(count: 2048).write(to: good)
        try Data(count: 10).write(to: bad)
        let model = FileTranscriptionModel(makeJob: { AudioFileTranscription(decoder: FlakyDecoder(), engine: ImportEngine(gate: nil)) }, copy: { _ in })
        model.start(good)
        await settled(model)
        #expect(model.state == .finished && model.fileSize == 2048 && model.duration == 1)
        let kept = model.text
        model.start(bad)
        await settled(model)
        #expect(model.state == .failed && model.text == kept && model.filename == "good.wav")
        #expect(model.failedFilename == "bad.wav" && model.fileSize == 2048 && model.errorMessage == AudioFileError.invalidAudio.errorDescription)
        #expect(model.wordCount == TextMetrics.wordCount(kept))
        model.start(good)
        await settled(model)
        #expect(model.state == .finished && model.failedFilename == nil)
    }
}

private struct FlakyDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        if url.lastPathComponent == "bad.wav" { throw AudioFileError.invalidAudio }
        return DecodedAudioFile(samples: [0.1, 0.2], durationSeconds: 1)
    }
}
