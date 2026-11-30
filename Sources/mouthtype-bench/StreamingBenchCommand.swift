import ArgumentParser
@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import MouthtypeCore

/// Drives FluidAudio's `StreamingUnifiedAsrManager` (Nemotron Unified, English) with each corpus clip fed in real-time-sized
/// chunks and reports time to first partial, time from end of audio to final, and final WER. Bench only: the app does not
/// stream, so nothing here touches `EngineCatalog`.
struct StreamBenchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stream-bench",
        abstract: "Measure streaming latency (first partial, end-of-audio to final) and WER with the Nemotron Unified streaming manager."
    )

    @Option(help: "Corpus directory of audio files with same-basename .txt references.") var corpus: String = Corpus.defaultDirectory
    @Option(help: "Chunk size in milliseconds fed per step.") var chunkMs: Int = 160
    @Option(help: "Only the first N clips (sorted by name). 0 means all.") var limit: Int = 0
    @Option(help: "Only clips whose name starts with this prefix, e.g. real- or synthetic-.") var prefix: String?
    @Flag(inversion: .prefixedNo, help: "Hold each chunk until its audio would have been spoken, as a live microphone delivers it.")
    var paced = true
    @Option(
        help: "Streaming latency tier in ms: 2080 (default), 1120 or 560. Each tier is a separate encoder, downloaded on first use.",
        transform: { argument in
            guard let tier = StreamingTier(argument: argument) else {
                throw ValidationError("--tier must be one of 2080, 1120, 560")
            }
            return tier
        })
    var tier: StreamingTier = .latency2080
    @Option(help: "Write the per-clip results as JSON to this path.") var json: String?

    func run() async throws {
        guard chunkMs > 0 else { throw ValidationError("--chunk-ms must be positive") }
        var clips = try Corpus.load(directory: URL(fileURLWithPath: corpus))
        if let prefix { clips = clips.filter { $0.name.hasPrefix(prefix) } }
        if limit > 0 { clips = Array(clips.prefix(limit)) }
        guard !clips.isEmpty else { throw ValidationError("No clips selected in \(corpus)") }

        let manager = StreamingUnifiedAsrManager(config: tier.config)
        print("Loading streaming Nemotron Unified (\(await manager.displayName)), \(tier.rawValue) ms tier")
        try await manager.loadModels()
        // Warm CoreML on a throwaway second of silence so the first clip is not charged for compilation.
        _ = try await Self.stream(
            samples: [Float](repeating: 0, count: StreamingBenchSupport.sampleRate), manager: manager, chunkMs: chunkMs, paced: false)

        var results: [StreamingClipResult] = []
        for clip in clips {
            let samples = try AudioLoading.loadSamples(from: clip.audioURL)
            let outcome = try await Self.stream(samples: samples, manager: manager, chunkMs: chunkMs, paced: paced)
            let counts = TextMetrics.errorCounts(reference: clip.reference, hypothesis: outcome.text)
            let result = StreamingClipResult(
                name: clip.name,
                audioSeconds: Double(samples.count) / Double(StreamingBenchSupport.sampleRate),
                firstPartialSeconds: outcome.firstPartialSeconds,
                finalAfterEndSeconds: outcome.finalAfterEndSeconds,
                edits: counts.edits,
                referenceWords: counts.referenceWords,
                hypothesis: outcome.text
            )
            results.append(result)
            let partial = result.firstPartialSeconds.map { String(format: "%.0f ms", $0 * 1000) } ?? "none"
            print(
                String(
                    format: "%@  %.1fs audio  first partial %@  final after end %.0f ms  edits %d/%d", clip.name, result.audioSeconds, partial,
                    result.finalAfterEndSeconds * 1000, counts.edits, counts.referenceWords))
        }

        let summary = StreamingSummary.summarize(results)
        print("")
        print("Clips: \(summary.clips) (\(summary.clipsWithPartial) produced a partial), chunk \(chunkMs) ms, \(paced ? "paced in real time" : "unpaced")")
        if let partial = summary.medianFirstPartialSeconds {
            print(String(format: "Median time to first partial: %.0f ms (p95 %.0f ms)", partial * 1000, (summary.p95FirstPartialSeconds ?? partial) * 1000))
        }
        print(String(format: "Median end of audio to final: %.0f ms (p95 %.0f ms)", summary.medianFinalAfterEndSeconds * 1000, summary.p95FinalAfterEndSeconds * 1000))
        print(String(format: "Final WER: %.2f%%", summary.wer * 100))

        if let json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(results).write(to: URL(fileURLWithPath: json))
        }
        await manager.cleanup()
    }

    static func stream(
        samples: [Float], manager: StreamingUnifiedAsrManager, chunkMs: Int, paced: Bool
    ) async throws -> (text: String, firstPartialSeconds: Double?, finalAfterEndSeconds: Double) {
        let clock = ContinuousClock()
        let start = clock.now
        var firstPartial: Double?
        let ranges = StreamingBenchSupport.chunkRanges(sampleCount: samples.count, chunkMs: chunkMs)
        var endOfAudio = start
        for (index, range) in ranges.enumerated() {
            if paced {
                let due = start + .seconds(StreamingBenchSupport.deliverySeconds(of: range))
                if clock.now < due { try await clock.sleep(until: due) }
            }
            // The end-of-audio boundary is the moment the last chunk is handed over, so its processing counts toward final latency.
            if index == ranges.count - 1 { endOfAudio = clock.now }
            try await manager.appendAudio(makeBuffer(Array(samples[range])))
            try await manager.processBufferedAudio()
            if firstPartial == nil, !(await manager.getPartialTranscript()).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                firstPartial = (clock.now - start).seconds
            }
        }
        let text = try await manager.finish()
        let finalSeconds = (clock.now - endOfAudio).seconds
        try await manager.reset()
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), firstPartial, finalSeconds)
    }

    private static func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}
