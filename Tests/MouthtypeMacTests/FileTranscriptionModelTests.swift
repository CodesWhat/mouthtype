import Foundation
import MouthtypeTestSupport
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
    private func settled(_ queue: FileTranscriptionQueue) async {
        for _ in 0..<500 where queue.isBusy { await Task.yield() }
    }
    private func queue(
        makeJob: @escaping @MainActor () throws -> AudioFileTranscription, activityChanged: @escaping @MainActor () -> Void = {},
        copy: @escaping @MainActor (String) -> Void = { _ in }
    ) -> FileTranscriptionQueue {
        FileTranscriptionQueue(
            makeJob: makeJob, activityChanged: activityChanged, defaults: TestDefaults.make("file-model"), copy: copy)
    }
    private func run(_ queue: FileTranscriptionQueue, _ source: URL) async throws -> FileTranscriptionModel {
        queue.add([source])
        await settled(queue)
        return try #require(queue.items.last?.model)
    }
    @Test func successfulImportNeverCopiesUntilExplicitActionAndExportsExactUnicode() async throws {
        var copies: [String] = []
        let engine = ImportEngine(gate: nil)
        let queue = queue(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: engine) }, copy: { copies.append($0) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.wav")
        let originalData = Data("original contents".utf8)
        try originalData.write(to: original)
        let model = try await run(queue, original)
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
        let queue = queue(makeJob: { job }, copy: { _ in Issue.record("Unexpected clipboard action") })
        queue.add([URL(fileURLWithPath: "/audio.wav")])
        let model = queue.items[0].model
        for _ in 0..<200 where await !gate.entered { await Task.yield() }
        #expect(model.isBusy)
        queue.cancel()
        #expect(model.state == .cancelling)
        #expect(model.isBusy)
        await gate.release()
        await settled(queue)
        #expect(model.state == .cancelled)
        #expect(model.text.isEmpty)
        #expect(!model.isBusy)
    }
    @Test func emptySpeechIsTruthful() async throws {
        let queue = queue(
            makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil, text: "")) },
            copy: { _ in Issue.record("Empty speech copied") })
        let model = try await run(queue, URL(fileURLWithPath: "/audio.wav"))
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
        let queue = queue(
            makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil)) },
            activityChanged: { activityChanges += 1 })
        let model = try await run(queue, source)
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
        let queue = queue(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: engine) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await run(queue, root.appendingPathComponent("long.wav"))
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
        let queue = queue(makeJob: { AudioFileTranscription(decoder: ImportDecoder(), engine: ImportEngine(gate: nil)) })
        let model = try await run(queue, URL(fileURLWithPath: "/a/plain.wav"))
        #expect(model.hasResult && !model.hasWords)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).srt")
        #expect(throws: AudioFileError.noWordTimings) { try model.save(to: destination, as: .srt) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aFailedNextFileLeavesTheEarlierResultWithItsSizeAndLength() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good.wav"), bad = root.appendingPathComponent("bad.wav")
        try Data(count: 2048).write(to: good)
        try Data(count: 10).write(to: bad)
        let queue = queue(makeJob: { AudioFileTranscription(decoder: FlakyDecoder(), engine: ImportEngine(gate: nil)) })
        let first = try await run(queue, good)
        #expect(first.state == .finished && first.fileSize == 2048 && first.duration == 1)
        let kept = first.text
        let second = try await run(queue, bad)
        #expect(second.state == .failed && second.filename == "bad.wav" && second.errorMessage == AudioFileError.invalidAudio.errorDescription)
        #expect(second.fileSize == 10 && second.duration == nil && !second.hasResult)
        #expect(first.state == .finished && first.text == kept && first.fileSize == 2048 && first.wordCount == TextMetrics.spokenWordCount(kept))
    }
}

private struct FlakyDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        if url.lastPathComponent == "bad.wav" { throw AudioFileError.invalidAudio }
        return DecodedAudioFile(samples: [0.1, 0.2], durationSeconds: 1)
    }
}
