import Foundation
import Testing
@testable import MouthtypeCore

private struct SpeakerDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        DecodedAudioFile(samples: Array(repeating: 0.1, count: 48_000), durationSeconds: 3)
    }
}

private struct SpeakerEngine: Transcriber {
    let id = "speaker-test", displayName = "Speaker test"
    var words: [WordTiming] = [
        WordTiming(word: "Hello", start: 0, end: 0.5, confidence: 1), WordTiming(word: "there.", start: 0.5, end: 1.0, confidence: 1),
        WordTiming(word: "Hi.", start: 2.0, end: 2.5, confidence: 1),
    ]
    /// The transcript when it differs from what the word timings spell.
    var text: String?
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: text ?? words.map(\.word).joined(separator: " "), words: words, processingSeconds: 0, engineID: id)
    }
}

private struct FakeFailure: Error {}

private actor Recorder {
    private(set) var events: [String] = []
    private(set) var sampleCounts: [Int] = []
    func add(_ event: String) { events.append(event) }
    func add(samples count: Int) { sampleCounts.append(count) }
}

private final class FakeDiarizer: SpeakerDiarizing {
    var prepareReports: [EnginePreparation] = [.cached]
    var prepareError: (any Error)?
    var cancelsDuringPrepare = false
    var spansError: (any Error)?
    var result = [SpeakerSpan(speaker: "x", start: 0, end: 1.5), SpeakerSpan(speaker: "y", start: 1.5, end: 3)]
    let recorder = Recorder()

    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
        await recorder.add("prepare")
        for preparation in prepareReports { await report(preparation) }
        if cancelsDuringPrepare { withUnsafeCurrentTask { $0?.cancel() } }
        if let prepareError { throw prepareError }
    }

    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        await recorder.add("spans")
        await recorder.add(samples: samples.count)
        if let spansError { throw spansError }
        return result
    }
}
extension FakeDiarizer: @unchecked Sendable {}

private actor Stages {
    private(set) var seen: [AudioFileStage] = []
    func add(_ stage: AudioFileStage) { seen.append(stage) }
}

@Suite struct AudioFileSpeakersTests {
    private let source = URL(fileURLWithPath: "/not-opened-by-fake/audio.wav")
    private func job(engine: SpeakerEngine = SpeakerEngine()) -> AudioFileTranscription {
        AudioFileTranscription(decoder: SpeakerDecoder(), engine: engine)
    }

    @Test func withoutASpeakerModelTheResultHasNoTurnsAndNoNotice() async throws {
        let result = try await job().run(source)
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice == nil)
    }

    @Test func speakersAreIdentifiedFromTheSameSamplesTheEngineHeard() async throws {
        let diarizer = FakeDiarizer()
        let stages = Stages()
        let result = try await job().run(source, speakers: diarizer, stage: { await stages.add($0) })
        #expect(result.speakerTurns.map(\.text) == ["Hello there.", "Hi."])
        #expect(result.speakerTurns.map(\.label) == ["Speaker 1", "Speaker 2"])
        #expect(result.speakerNotice == nil)
        #expect(result.transcription.text == "Hello there. Hi.")
        #expect(await diarizer.recorder.sampleCounts == [48_000])
        #expect(await stages.seen == [.preparingSpeakerModel, .identifyingSpeakers])
    }

    @Test func aDownloadReportsItsProgressBeforeTranscribing() async throws {
        let diarizer = FakeDiarizer()
        let start = ModelDownloadProgress(fraction: 0, knownTotalBytes: 22_000_000)
        let half = ModelDownloadProgress(fraction: 0.5, knownTotalBytes: 22_000_000)
        diarizer.prepareReports = [.progress(start), .progress(half), .compiling]
        let stages = Stages()
        _ = try await job().run(source, speakers: diarizer, stage: { await stages.add($0) })
        #expect(await stages.seen == [.downloadingSpeakerModel(start), .downloadingSpeakerModel(half), .preparingSpeakerModel, .identifyingSpeakers])
    }

    @Test func aFailedDownloadStillGivesThePlainTranscriptAndSaysWhy() async throws {
        let diarizer = FakeDiarizer()
        diarizer.prepareError = FakeFailure()
        let result = try await job().run(source, speakers: diarizer)
        #expect(result.transcription.text == "Hello there. Hi.")
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("couldn't be downloaded") == true)
        #expect(await diarizer.recorder.events == ["prepare"])
    }

    /// Another run can't label a transcript without covering word timings, so the download isn't what to blame.
    @Test(arguments: [
        ([WordTiming](), "This engine gave no word timings, so speakers can't be labeled."),
        (
            [WordTiming(word: "Goodbye.", start: 0, end: 0.5, confidence: 1)],
            "This engine's word timings don't match the transcript, so speakers can't be labeled."
        ),
    ])
    func aFailedDownloadWithUnusableWordTimingsNamesTheTimings(words: [WordTiming], reason: String) async throws {
        let diarizer = FakeDiarizer()
        diarizer.prepareError = FakeFailure()
        let engine = SpeakerEngine(words: words, text: "Hello there. Hi.")
        let result = try await AudioFileTranscription(decoder: SpeakerDecoder(), engine: engine).run(source, speakers: diarizer)
        #expect(result.speakerNotice == reason)
        #expect(!result.speakerStepFailed)
    }

    @Test func aFailedDiarizationStillGivesThePlainTranscriptAndSaysWhy() async throws {
        let diarizer = FakeDiarizer()
        diarizer.spansError = FakeFailure()
        let result = try await job().run(source, speakers: diarizer)
        #expect(result.transcription.text == "Hello there. Hi.")
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("couldn't be identified") == true)
    }

    @Test func anEngineWithoutWordTimingsSkipsTheDiarizerAndSaysWhy() async throws {
        let diarizer = FakeDiarizer()
        let result = try await job(engine: SpeakerEngine(words: [])).run(source, speakers: diarizer)
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("no word timings") == true)
        #expect(await diarizer.recorder.events == ["prepare"])
    }

    @Test func wordsThatCoverOnlyPartOfTheTextKeepThePlainTranscript() async throws {
        struct PartialEngine: Transcriber {
            let id = "partial", displayName = "Partial"
            func prepare() async throws {}
            func transcribe(samples: [Float]) async throws -> Transcription {
                let words = [WordTiming(word: "Hello", start: 0, end: 0.5, confidence: 1)]
                return Transcription(text: "Hello there. Hi.", words: words, processingSeconds: 0, engineID: id)
            }
        }
        let diarizer = FakeDiarizer()
        let result = try await AudioFileTranscription(decoder: SpeakerDecoder(), engine: PartialEngine()).run(source, speakers: diarizer)
        #expect(result.transcription.text == "Hello there. Hi.")
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("don't match the transcript") == true)
        #expect(await diarizer.recorder.events == ["prepare"])
    }

    @Test func timingWordsThatSplitAWordTheTranscriptKeptWholeKeepThePlainTranscript() async throws {
        struct SplitEngine: Transcriber {
            let id = "split", displayName = "Split"
            func prepare() async throws {}
            func transcribe(samples: [Float]) async throws -> Transcription {
                let words = ["12", "/13", "/2026."].enumerated().map {
                    WordTiming(word: $1, start: Double($0), end: Double($0) + 0.5, confidence: 1)
                }
                return Transcription(text: "12/13/2026.", words: words, processingSeconds: 0, engineID: id)
            }
        }
        let diarizer = FakeDiarizer()
        let result = try await AudioFileTranscription(decoder: SpeakerDecoder(), engine: SplitEngine()).run(source, speakers: diarizer)
        #expect(result.transcription.text == "12/13/2026.")
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("don't match the transcript") == true)
        #expect(await diarizer.recorder.events == ["prepare"])
    }

    @Test func aTimingEntryWithAddedSpacesInsideItKeepsThePlainTranscript() async throws {
        struct InnerSpaceEngine: Transcriber {
            let id = "inner", displayName = "Inner"
            func prepare() async throws {}
            func transcribe(samples: [Float]) async throws -> Transcription {
                let words = [WordTiming(word: "12 /13 /2026.", start: 0, end: 0.5, confidence: 1)]
                return Transcription(text: "12/13/2026.", words: words, processingSeconds: 0, engineID: id)
            }
        }
        let diarizer = FakeDiarizer()
        let result = try await AudioFileTranscription(decoder: SpeakerDecoder(), engine: InnerSpaceEngine()).run(source, speakers: diarizer)
        #expect(result.transcription.text == "12/13/2026.")
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("don't match the transcript") == true)
        #expect(await diarizer.recorder.events == ["prepare"])
    }

    @Test func wordsThatMatchTheTextIgnoringCaseAndSpacingStillGetLabels() async throws {
        struct SpacedEngine: Transcriber {
            let id = "spaced", displayName = "Spaced"
            func prepare() async throws {}
            func transcribe(samples: [Float]) async throws -> Transcription {
                let words = [
                    WordTiming(word: "Hello", start: 0, end: 0.5, confidence: 1), WordTiming(word: "there.", start: 0.5, end: 1, confidence: 1),
                    WordTiming(word: "Hi.", start: 2, end: 2.5, confidence: 1),
                ]
                return Transcription(text: "hello  THERE.\nhi.", words: words, processingSeconds: 0, engineID: id)
            }
        }
        let result = try await AudioFileTranscription(decoder: SpeakerDecoder(), engine: SpacedEngine()).run(source, speakers: FakeDiarizer())
        #expect(result.speakerTurns.map(\.text) == ["Hello there.", "Hi."])
    }

    @Test func noSpansMeansThePlainTranscriptWithANotice() async throws {
        let diarizer = FakeDiarizer()
        diarizer.result = []
        let result = try await job().run(source, speakers: diarizer)
        #expect(result.speakerTurns.isEmpty)
        #expect(result.speakerNotice?.contains("No separate speakers") == true)
    }

    @Test func cancellingDuringTheDownloadCancelsTheRunInsteadOfFallingBack() async {
        let diarizer = FakeDiarizer()
        diarizer.prepareError = FakeFailure()
        diarizer.cancelsDuringPrepare = true
        await #expect(throws: CancellationError.self) { try await job().run(source, speakers: diarizer) }
        #expect(await diarizer.recorder.events == ["prepare"])
    }

    @Test func theLimitsStillApplyBeforeAnySpeakerWork() async {
        struct LongDecoder: AudioFileDecoding {
            func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
                DecodedAudioFile(samples: [0.1], durationSeconds: 7_201)
            }
        }
        let diarizer = FakeDiarizer()
        let long = AudioFileTranscription(decoder: LongDecoder(), engine: SpeakerEngine())
        await #expect(throws: AudioFileError.tooLong) { try await long.run(source, speakers: diarizer) }
        #expect(await diarizer.recorder.events.isEmpty)
    }
}

@Suite struct FluidSpeakerDiarizerCacheTests {
    private let revision = ModelPins.diarizer.revision
    private let files = [
        "plda-parameters.json",
        "Segmentation.mlmodelc/coremldata.bin", "Segmentation.mlmodelc/model.mil", "Segmentation.mlmodelc/weights/weight.bin",
        "FBank.mlmodelc/coremldata.bin", "FBank.mlmodelc/model.mil", "FBank.mlmodelc/weights/weight.bin",
        "Embedding.mlmodelc/coremldata.bin", "Embedding.mlmodelc/model.mil", "Embedding.mlmodelc/weights/weight.bin",
        "PldaRho.mlmodelc/coremldata.bin", "PldaRho.mlmodelc/model.mil", "PldaRho.mlmodelc/weights/weight.bin",
    ]

    private func folder(marker: String?, skipping skipped: String? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for file in files where file != skipped {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        if let marker { try Data((marker + "\n").utf8).write(to: root.appendingPathComponent(".fluidaudio-revision")) }
        return root
    }

    @Test func aCompleteCacheAtThePinnedCommitIsPresent() throws {
        let root = try folder(marker: revision)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(FluidSpeakerDiarizer.isCached(in: root, revision: revision))
    }

    @Test func aMissingFileAWrongCommitOrNoMarkerMeansADownload() throws {
        let missing = try folder(marker: revision, skipping: "Embedding.mlmodelc/weights/weight.bin")
        let wrong = try folder(marker: String(repeating: "a", count: 40))
        let unmarked = try folder(marker: nil)
        defer { for url in [missing, wrong, unmarked] { try? FileManager.default.removeItem(at: url) } }
        #expect(!FluidSpeakerDiarizer.isCached(in: missing, revision: revision))
        #expect(!FluidSpeakerDiarizer.isCached(in: wrong, revision: revision))
        #expect(!FluidSpeakerDiarizer.isCached(in: unmarked, revision: revision))
        #expect(!FluidSpeakerDiarizer.isCached(in: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)"), revision: revision))
    }

    @Test func theDownloadSizeIsTheFilesTheLoaderFetches() {
        #expect(ModelDownloadFormat.size(FluidSpeakerDiarizer.downloadBytes) == "22 MB")
    }
}
