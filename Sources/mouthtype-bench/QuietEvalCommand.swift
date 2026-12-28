import ArgumentParser
import Foundation
import MouthtypeCore

/// One clip from `scripts/quiet-eval-clips.py`. Sample offsets count from the start of the clip.
struct QuietClip: Codable, Sendable {
    var file: String
    var `case`: String
    var source: String?
    var voice: String?
    var group: String?
    var synthetic: Bool
    var levelDbfs: Double?
    var noise: String
    var snrDb: Double?
    var text: String
    var shouldType: Bool
    var speechStart: Int?
    var speechEnd: Int?
    var peakDbfs: Double?
    var loudestFrameDbfs: Double?
    var p90FrameDbfs: Double?
}

struct QuietManifest: Codable, Sendable {
    var seed: Int
    var clips: [QuietClip]

    static func decode(_ data: Data) throws -> QuietManifest {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(QuietManifest.self, from: data)
    }
}

/// The gate that lost something, in pipeline order.
enum QuietStage: String, Codable, CaseIterable, Sendable {
    case trimmedToNothing = "trimmed-to-nothing"
    case trimmedSpeech = "trim-missed-speech"
    case voiceActivity = "voice-activity"
    case silentSpans = "silent-span-filter"
    case engineEmpty = "engine-empty"
    case guarded = "guard"
    case failed
    case delivered
}

struct QuietOutcome: Codable, Sendable {
    var engine: String
    var clip: QuietClip
    /// `ended`, except that a kept range which misses known speech is reported as that, whatever came after.
    var stage: QuietStage
    /// Where the take stopped.
    var ended: QuietStage
    /// What the guard let through. Text cleanup runs after this in the app and isn't run here.
    var text = ""
    var engineText = ""
    /// Whisper's text before the silent-span filter.
    var decodedText: String?
    /// Word edits against the clip's text. For a clip that shouldn't type, every word typed.
    var edits = 0
    var referenceWords = 0
    var guardRemoved: [String] = []
    var keptStart: Int?
    var keptEnd: Int?
    var speechCutMs = 0.0
    var levels: QuietLevels
    var voicedMs: Double
    var minVoicedMs = TranscriptGuard.minVoicedMs
    var noiseFloorDb: Double
    var peakDb: Double
    var rmsDb: Double
    /// What `SilentTakeKind` would call the take, which picks the card an empty one gets.
    var soundsLike: String
    var speechCheck: QuietHearing.SpeechCheck?
    var spans: [QuietHearing.Span] = []
    var error: String?

    var delivered: Bool { ended == .delivered }
}

enum QuietEval {
    typealias Hear = @Sendable ([Float]) async throws -> QuietHearing

    /// Speech outside the kept range before the trim counts as having missed it.
    static let speechCutToleranceMs = 50.0

    /// One clip through the app's trim, engine and guard, in the order `DictationPipeline.transcribe` runs them, with the
    /// voiced time of the untrimmed take as the controller passes it.
    static func run(clip: QuietClip, samples: [Float], engine: String, hear: Hear) async -> QuietOutcome {
        let features = AudioFeatures.compute(samples: samples)
        var outcome = QuietOutcome(
            engine: engine, clip: clip, stage: .trimmedToNothing, ended: .trimmedToNothing,
            levels: QuietLevels.of(samples, features: features), voicedMs: features.voicedMs, noiseFloorDb: features.noiseFloorDb,
            peakDb: features.peakDb, rmsDb: features.rmsDb, soundsLike: String(describing: SilentTakeKind.classify(features)))
        if clip.shouldType { outcome.referenceWords = TextMetrics.normalizedWords(clip.text).count }
        outcome.edits = outcome.referenceWords
        guard let voiced = SilenceTrimmer.voicedRange(samples) else { return outcome }
        outcome.keptStart = voiced.lowerBound
        outcome.keptEnd = voiced.upperBound
        if clip.shouldType, let start = clip.speechStart, let end = clip.speechEnd {
            let cut = max(0, min(voiced.lowerBound, end) - start) + max(0, end - max(voiced.upperBound, start))
            outcome.speechCutMs = Double(cut) * 1000 / Double(SilenceTrimmer.sampleRate)
        }
        func finished(_ ended: QuietStage) -> QuietOutcome {
            var result = outcome
            result.ended = ended
            result.stage = result.speechCutMs > speechCutToleranceMs ? .trimmedSpeech : ended
            return result
        }

        let trimmed = SilenceTrimmer.trim(samples, to: voiced)
        let hearing: QuietHearing
        do {
            hearing = try await hear(trimmed.samples)
        } catch {
            outcome.error = error.localizedDescription
            return finished(.failed)
        }
        outcome.engineText = hearing.transcription.text
        outcome.decodedText = hearing.decodedText
        outcome.speechCheck = hearing.speechCheck
        outcome.spans = hearing.spans

        // The guard reads word times on the untrimmed take, as in the pipeline.
        var shifted = hearing.transcription
        let head = trimmed.headTrimmedMs / 1000
        shifted.words = shifted.words.map { word in
            var word = word
            word.start += head
            word.end += head
            return word
        }
        let guarded = TranscriptGuard(language: .english).apply(shifted, voicedMs: features.voicedMs)
        outcome.guardRemoved = guarded.edits.compactMap(\.fromText)
        guard guarded.isEmpty else {
            outcome.text = guarded.text
            let counts = TextMetrics.errorCounts(reference: clip.shouldType ? clip.text : "", hypothesis: guarded.text)
            outcome.edits = counts.edits
            return finished(.delivered)
        }
        if hearing.speechCheck?.heard == false { return finished(.voiceActivity) }
        if TextMetrics.normalizedWords(hearing.transcription.text).isEmpty {
            let filtered = hearing.spans.contains(where: \.silent) && !TextMetrics.normalizedWords(hearing.decodedText ?? "").isEmpty
            return finished(filtered ? .silentSpans : .engineEmpty)
        }
        return finished(.guarded)
    }
}

/// `mouthtype-bench quiet-eval`: which gate drops soft speech, and what noise gets typed.
struct QuietEvalCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quiet-eval",
        abstract: "Run soft speech and noise clips through the app's trim, engine and guard, and report what dropped each one."
    )

    @Option(help: "Directory written by scripts/quiet-eval-clips.py.") var clips: String = "bench-cache/quiet-eval"
    @Option(help: "Comma-separated engine ids.") var engines: String = "parakeet-tdt-v3,whisper-large-v3-turbo"
    @Option(help: "Result directory. Default: results inside --clips.") var out: String?
    @Option(help: "Comma-separated cases to run: normal, level, click, long-tail, background, noise. Default: all.") var cases: String?

    struct Results: Codable {
        var date: String
        var seed: Int
        var outcomes: [QuietOutcome]
    }

    func run() async throws {
        let directory = URL(fileURLWithPath: clips, isDirectory: true)
        let manifest = try QuietManifest.decode(Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        let wanted = cases.map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        let chosen = manifest.clips.filter { wanted?.contains($0.case) ?? true }
        guard !chosen.isEmpty else { throw ValidationError("No clips to run.") }
        let outDirectory = out.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? directory.appendingPathComponent("results", isDirectory: true)
        try FileManager.default.createDirectory(at: outDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // WhisperKit's probabilities aren't always finite.
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")

        var outcomes: [QuietOutcome] = []
        for id in engines.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            BenchEngines.protectInstalledModel(for: id)
            let engine = try EngineCatalog.make(id: id)
            try await engine.prepare()
            for (index, clip) in chosen.enumerated() {
                let samples = try AudioLoading.loadSamples(from: directory.appendingPathComponent(clip.file))
                outcomes.append(
                    await QuietEval.run(clip: clip, samples: samples, engine: id) { audio in
                        // A task per call, so what CoreML autoreleases is freed when it ends (see `CohereNanoEngine`).
                        try await Task.detached { try await QuietProbe.hear(audio, engine: engine) }.value
                    })
                if (index + 1).isMultiple(of: 100) || index + 1 == chosen.count { print("[\(id)] \(index + 1) of \(chosen.count)") }
            }
            // Written after each engine, so a later failure keeps the earlier numbers.
            let results = Results(date: BenchDate.today(), seed: manifest.seed, outcomes: outcomes)
            try encoder.encode(results).write(to: outDirectory.appendingPathComponent("results.json"))
            try QuietEvalReport.markdown(outcomes).write(
                to: outDirectory.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        }
        print("Wrote \(outDirectory.path)/results.json and summary.md")
    }
}
