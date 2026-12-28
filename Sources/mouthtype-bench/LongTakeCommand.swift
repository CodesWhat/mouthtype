import ArgumentParser
import FluidAudio
import Foundation
import MouthtypeCore
import OSLog

enum LongTakeMode: String, ExpressibleByArgument, CaseIterable {
    /// Today's path: one engine call over the whole trimmed take at key-up.
    case whole
}

/// `mouthtype-bench long-take`: what a long dictation costs between key-up and text, split by stage, on fixtures built
/// from the pinned corpus. Measures the whole-take path only; the numbers it writes are the baseline any incremental
/// path has to beat (PERF-3).
///
/// The stages follow the order the app runs them after release: features and the WAV archive write
/// (`recordCaptureAndArchive`), then the voiced-range scan, the trim copy and the engine call (`DictationPipeline.transcribe`).
/// ASR and VAD run in parallel inside the engine, so a later pass times each one alone on the same trimmed audio.
struct LongTakeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "long-take",
        abstract: "Measure release-to-final on 60 s, 5 min and 20 min takes built from the pinned corpus, split by stage."
    )

    @Option(help: "Corpus directory (the 409-clip bakeoff corpus built by scripts/bakeoff-corpus.py --librispeech).") var corpus: String = Corpus.defaultDirectory
    @Option(help: "The pinned LibriSpeech manifest.") var manifest: String = "scripts/bakeoff-librispeech-manifest.json"
    @Option(help: "Which path to measure.") var mode: LongTakeMode = .whole
    @Option(help: "Comma-separated take lengths in seconds.") var durations: String = "60,300,1200"
    @Option(help: "Timed runs per fixture.") var runs: Int = 5
    @Option(help: "Seed for pauses, room tone and noise.") var seed: UInt64 = 7
    @Option(help: "Engine id. Boost and the ASR/VAD split run for Parakeet only.") var engine: String = "parakeet-tdt-v3"
    @Flag(inversion: .prefixedNo, help: "Also build the adversarial takes: no pause over 0.6 s, noise-only stretches, a loud event late in the take.")
    var adversarial = true
    @Option(help: "Length in seconds of each adversarial take.") var adversarialSeconds: Double = 300
    @Flag(inversion: .prefixedNo, help: "Also time the vocabulary boost on the plain takes, and report whether it times out.") var boost = true
    @Flag(help: "Hold each capture chunk until its audio would have been spoken, as a live microphone delivers it.") var paced = false
    @Option(help: "Playback speed of the paced feeder. 1 is real time.") var speed: Double = 1
    @Option(help: "Chunk size in milliseconds the feeder delivers.") var chunkMs: Int = 160
    @Flag(help: "Run on a corpus that is not exactly the pinned 409 clips.") var allowPartialCorpus = false
    @Option(help: "Scratch directory for the archive WAV the release path writes.") var workDir: String = ".build/perf3/work"
    @Option(help: "Write the full results as JSON to this path.") var json: String?

    private static let boostTimeoutMs = 1500
    /// Distinct names from `scripts/boost-eval-clips.py`, the same vocabulary the boost eval uses.
    static let boostTerms = [
        "Siobhan", "Nguyen", "Kubernetes", "Mouthtype", "Ludacris", "Saoirse", "Niamh", "Joaquin", "Terraform", "Xiomara", "Grafana",
        "Kowalczyk", "Postgres", "Sockguard", "Drydock", "Parakeet", "FluidAudio", "WhisperKit", "Anthropic", "Zhang", "Szymanski", "Svelte",
        "Dhruv", "Tailwind", "Oluwaseun", "Bjorn", "Thibault", "Cillian",
    ]

    func run() async throws {
        guard runs > 0, chunkMs > 0, speed > 0 else { throw ValidationError("--runs, --chunk-ms and --speed must be positive") }
        let lengths = try durations.split(separator: ",").map { piece -> Double in
            guard let value = Double(piece.trimmingCharacters(in: .whitespaces)), value > 0 else {
                throw ValidationError("--durations must be positive numbers, got \(piece)")
            }
            return value
        }
        let pinned = try LongTakeManifest.load(from: URL(fileURLWithPath: manifest))
        try pinned.verifyPinned()
        let loaded = try Corpus.load(directory: URL(fileURLWithPath: corpus))
        guard allowPartialCorpus || loaded.count == LongTakeManifest.pinnedCorpusClipCount else {
            throw LongTakeManifest.Failure.corpusSize(loaded.count)
        }
        let ordered = try pinned.ordered(loaded, name: \.name, allowMissing: allowPartialCorpus)
        let sources = try ordered.map {
            LongTakeSource(name: $0.name, samples: try AudioLoading.loadSamples(from: $0.audioURL), reference: $0.reference)
        }

        var fixtures = lengths.map { LongTakeBuilder.build(kind: .plain, targetSeconds: $0, sources: sources, seed: seed) }
        if adversarial {
            for kind in LongTakeKind.allCases where kind != .plain {
                fixtures.append(LongTakeBuilder.build(kind: kind, targetSeconds: adversarialSeconds, sources: sources, seed: seed))
            }
        }
        var results = fixtures.map(Self.describe)
        for fixture in fixtures {
            print(
                String(
                    format: "fixture %@: %.1f s, %d clips, %d pauses, digest %@", fixture.name, fixture.seconds, fixture.clipNames.count,
                    fixture.pauses.count, String(fixture.digest.prefix(12))))
        }

        let loadBefore = ProcessCPU.loadAverage1m()
        print(String(format: "load average (1 min) before timing: %.2f", loadBefore))
        let work = URL(fileURLWithPath: workDir, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let archive = AudioArchive(supportDirectory: work)

        BenchEngines.protectInstalledModel(for: engine)
        let transcriber = try EngineCatalog.make(id: engine)
        let parakeet = transcriber as? ParakeetEngine
        try await transcriber.prepare()
        await parakeet?.setVocabularyBias(nil)
        if let first = fixtures.first {
            _ = try await transcriber.transcribe(samples: Array(first.samples.prefix(16_000 * 20)), language: .english)
        }

        // Phase 1: the release path, as the app orders it, over a fed capture buffer.
        for (index, fixture) in fixtures.enumerated() {
            for run in 1...runs {
                let timed = try await releasePath(fixture, run: run, engine: transcriber, archive: archive)
                results[index].runs.append(timed)
                print(
                    String(
                        format: "%@ run %d: release-to-final %.0f ms (features %.0f, wav %.0f, voiced %.0f, trim %.0f, engine %.0f)", fixture.name, run,
                        timed.releaseToFinalMs, timed.featuresMs, timed.wavMs, timed.voicedRangeMs, timed.trimMs, timed.engineMs))
            }
            Self.score(&results[index], reference: fixture.reference)
        }

        // Phase 2: the same engine call with a vocabulary bias, on the plain takes.
        if boost, let parakeet {
            let bias = VocabularyBias(terms: Self.boostTerms)
            await parakeet.setVocabularyBias(bias)
            guard await parakeet.awaitVocabularyBoost() else { throw ValidationError("The boost model did not become ready.") }
            for (index, fixture) in fixtures.enumerated() where fixture.kind == .plain {
                for run in 1...runs {
                    let (boosted, boostedText) = try await boostedRun(fixture, run: run, engine: parakeet, unboostedText: results[index].text)
                    results[index].boostRuns.append(boosted)
                    if run == 1, boosted.exactDiffsVsUnboosted > 0 {
                        results[index].boostDiffSample = ExactTextDiff.edits(results[index].text, boostedText).sample
                    }
                    print(
                        String(
                            format: "%@ boost run %d: engine %.0f ms, %@, busy wait %.0f s", fixture.name, run, boosted.engineMs, boosted.outcome,
                            boosted.busyWaitSeconds))
                }
            }
            await parakeet.setVocabularyBias(nil)
        }
        let enginePeakMB = Double(ProcessMemory.peakFootprintBytes()) / 1_048_576

        print(String(format: "peak footprint before the split pass: %.0f MB", enginePeakMB))

        // Phase 3: ASR and VAD alone on the same trimmed audio, to split the engine call.
        if let parakeet {
            try await split(fixtures, engine: parakeet, results: &results)
        }

        let loadAfter = ProcessCPU.loadAverage1m()
        Self.printSummary(results)
        if let json {
            let data = LongTakeReportData(
                date: BenchDate.today(), machine: Machine.collect(), mode: mode.rawValue, engine: engine, seed: seed, runsPerFixture: runs,
                paced: paced, corpus: corpus, corpusClips: loaded.count, manifestRevision: pinned.revision, loadAverageBefore: loadBefore,
                loadAverageAfter: loadAfter, boostTerms: boost ? Self.boostTerms : [], boostTimeoutMs: Self.boostTimeoutMs,
                peakFootprintMB: max(enginePeakMB, Double(ProcessMemory.peakFootprintBytes()) / 1_048_576), fixtures: results)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(data).write(to: URL(fileURLWithPath: json))
            print("wrote \(json)")
        }
    }

    // MARK: Release path

    private func releasePath(_ fixture: LongTakeFixture, run: Int, engine: any Transcriber, archive: AudioArchive) async throws -> LongTakeRun {
        let clock = ContinuousClock()
        var capture: [Float] = []
        capture.reserveCapacity(fixture.samples.count)
        let captureCPU = ProcessCPU.seconds()
        _ = try await LongTakeFeeder.feed(samples: fixture.samples, chunkMs: chunkMs, paced: paced, speed: speed) { capture.append(contentsOf: $0) }
        let captureCPUSeconds = ProcessCPU.seconds() - captureCPU

        // Key-up: everything from here is what the user waits for.
        let cpuStart = ProcessCPU.seconds()
        let start = clock.now
        _ = AudioFeatures.compute(samples: capture)
        let afterFeatures = clock.now
        _ = try archive.write(samples: capture, id: "long-take-\(fixture.name)")
        let afterWav = clock.now
        let voiced = SilenceTrimmer.voicedRange(capture)
        let afterVoiced = clock.now
        let trimmed = SilenceTrimmer.trim(capture, to: voiced)
        let afterTrim = clock.now
        let transcription = try await engine.transcribe(samples: trimmed.samples, language: .english)
        let end = clock.now
        return LongTakeRun(
            run: run, captureCPUSeconds: captureCPUSeconds,
            featuresMs: (afterFeatures - start).milliseconds, wavMs: (afterWav - afterFeatures).milliseconds,
            voicedRangeMs: (afterVoiced - afterWav).milliseconds, trimMs: (afterTrim - afterVoiced).milliseconds,
            engineMs: (end - afterTrim).milliseconds, releaseToFinalMs: (end - start).milliseconds,
            releaseCPUSeconds: ProcessCPU.seconds() - cpuStart, footprintMB: Double(ProcessMemory.currentFootprintBytes()) / 1_048_576,
            text: transcription.text)
    }

    // MARK: Boost

    private func boostedRun(_ fixture: LongTakeFixture, run: Int, engine: ParakeetEngine, unboostedText: String) async throws -> (LongTakeBoostRun, String) {
        let trimmed = SilenceTrimmer.trim(fixture.samples).samples
        let busyWait = try await waitForBoosterIdle(engine: engine, probe: Array(trimmed.prefix(16_000 * 4)))
        let startDate = Date()
        let clock = ContinuousClock()
        let start = clock.now
        let transcription = try await engine.transcribe(samples: trimmed, language: .english)
        let engineMs = (clock.now - start).milliseconds
        try await Task.sleep(for: .milliseconds(300))
        let applied = transcription.boostTermsApplied ?? []
        let outcome = BoostLog.outcome(since: startDate, applied: !applied.isEmpty)
        let record = LongTakeBoostRun(
            run: run, engineMs: engineMs, outcome: outcome, appliedTerms: applied,
            exactDiffsVsUnboosted: ExactTextDiff.edits(unboostedText, transcription.text, limit: 0).count, busyWaitSeconds: busyWait)
        return (record, transcription.text)
    }

    /// A timed-out rescoring keeps running (FluidAudio's scoring can't be cancelled) and the booster skips new work until it
    /// finishes. Probe with a few seconds of audio until it stops saying so; the wait is a lower bound on the true rescoring cost.
    private func waitForBoosterIdle(engine: ParakeetEngine, probe: [Float]) async throws -> Double {
        let begun = Date()
        for _ in 0..<150 {
            let since = Date()
            _ = try await engine.transcribe(samples: probe, language: .english)
            try await Task.sleep(for: .milliseconds(150))
            if BoostLog.outcome(since: since, applied: false) != "skipped-busy" { break }
            try await Task.sleep(for: .seconds(2))
        }
        return Date().timeIntervalSince(begun)
    }

    // MARK: Stage split

    private func split(_ fixtures: [LongTakeFixture], engine parakeet: ParakeetEngine, results: inout [LongTakeFixtureResult]) async throws {
        let version: AsrModelVersion = parakeet.id == "parakeet-tdt-v2" ? .v2 : .v3
        let models = try await AsrModels.load(from: parakeet.modelDirectory, version: version)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.5))
        let hint = version == .v3 ? DictationLanguageRequest.english.parakeetHint : nil
        for (index, fixture) in fixtures.enumerated() {
            let trimmed = SilenceTrimmer.trim(fixture.samples).samples
            _ = try await Self.timeASR(asr, trimmed.prefix(16_000 * 15), hint: hint)
            for run in 1...runs {
                let asrMs = try await Self.timeASR(asr, trimmed[...], hint: hint)
                let vadMs = try await Self.timeVAD(vad, trimmed)
                results[index].splits.append(LongTakeSplitRun(run: run, asrMs: asrMs, vadMs: vadMs))
                print(String(format: "%@ split run %d: asr %.0f ms, vad %.0f ms", fixture.name, run, asrMs, vadMs))
            }
        }
    }

    private static func timeASR(_ manager: AsrManager, _ samples: ArraySlice<Float>, hint: Language?) async throws -> Double {
        let audio = Array(samples)
        let clock = ContinuousClock()
        let start = clock.now
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        _ = try await manager.transcribe(audio, decoderState: &state, language: hint)
        return (clock.now - start).milliseconds
    }

    private static func timeVAD(_ detector: VadManager, _ samples: [Float]) async throws -> Double {
        let clock = ContinuousClock()
        let start = clock.now
        _ = try await detector.process(samples)
        return (clock.now - start).milliseconds
    }

    // MARK: Results

    private static func describe(_ fixture: LongTakeFixture) -> LongTakeFixtureResult {
        var counts: [String: Int] = [:]
        for pause in fixture.pauses { counts[pause.kind.rawValue, default: 0] += 1 }
        let longest = fixture.pauses.filter { $0.kind == .gap || $0.kind == .paragraph }.map(\.sampleCount).max() ?? 0
        return LongTakeFixtureResult(
            name: fixture.name, kind: fixture.kind.rawValue, targetSeconds: fixture.targetSeconds, audioSeconds: fixture.seconds, digest: fixture.digest,
            clipCount: fixture.clipNames.count, referenceWords: TextMetrics.normalizedWords(fixture.reference).count, pauseCounts: counts,
            longestPauseSeconds: Double(longest) / Double(LongTakeBuilder.sampleRate))
    }

    private static func score(_ result: inout LongTakeFixtureResult, reference: String) {
        guard let first = result.runs.first else { return }
        result.text = first.text
        let counts = TextMetrics.errorCounts(reference: reference, hypothesis: first.text)
        result.edits = counts.edits
        result.wer = counts.referenceWords > 0 ? Double(counts.edits) / Double(counts.referenceWords) : 0
        result.runToRunDiffs = result.runs.map { ExactTextDiff.edits(first.text, $0.text, limit: 0).count }
        if let drift = result.runs.first(where: { $0.text != first.text }) {
            result.diffSampleVsFirstRun = ExactTextDiff.edits(first.text, drift.text).sample
        }
    }

    private static func printSummary(_ results: [LongTakeFixtureResult]) {
        print("")
        print("fixture | audio s | release-to-final median/p95 ms | features | wav | voiced | trim | engine | asr | vad | boost engine | WER")
        for result in results {
            func med(_ values: [Double]) -> String { values.isEmpty ? "-" : String(format: "%.0f", Stats.median(values)) }
            let total = result.runs.map(\.releaseToFinalMs)
            print(
                "\(result.name) | \(String(format: "%.0f", result.audioSeconds)) | \(med(total))/\(total.isEmpty ? "-" : String(format: "%.0f", Stats.percentile(total, 95))) | "
                    + "\(med(result.runs.map(\.featuresMs))) | \(med(result.runs.map(\.wavMs))) | \(med(result.runs.map(\.voicedRangeMs))) | \(med(result.runs.map(\.trimMs))) | "
                    + "\(med(result.runs.map(\.engineMs))) | \(med(result.splits.map(\.asrMs))) | \(med(result.splits.map(\.vadMs))) | \(med(result.boostRuns.map(\.engineMs))) | "
                    + String(format: "%.2f%%", result.wer * 100))
        }
    }
}

/// Reads the vocabulary booster's own log lines from this process, which are the only record of a timeout.
enum BoostLog {
    static func outcome(since date: Date, applied: Bool) -> String {
        guard let messages = messages(since: date) else { return "unknown" }
        return outcome(messages: messages, applied: applied)
    }

    static func outcome(messages: [String], applied: Bool) -> String {
        if messages.contains(where: { $0.contains(VocabularyBoostLogText.stillRunning) }) { return "skipped-busy" }
        if messages.contains(where: { $0.contains(VocabularyBoostLogText.partial) }) { return "timed-out-partial" }
        if messages.contains(where: { $0.contains(VocabularyBoostLogText.timedOut) }) { return "timed-out" }
        return applied ? "applied" : "no-change"
    }

    private static func messages(since date: Date) -> [String]? {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
            let entries = try? store.getEntries(at: store.position(date: date), matching: NSPredicate(format: "category == %@", "vocabulary-boost"))
        else { return nil }
        return entries.compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
    }
}

extension Duration {
    var milliseconds: Double { seconds * 1000 }
}
