import FluidAudio
import Foundation

/// The Nemotron Unified streaming encoders published as `[left, chunk, right]` attention-context tiers (80 ms frames).
/// Each tier is a separate encoder bundle, so choosing one downloads that bundle on first use.
enum StreamingTier: Int, CaseIterable {
    case latency2080 = 2080
    case latency1120 = 1120
    case latency560 = 560

    init?(argument: String) {
        guard let value = Int(argument) else { return nil }
        self.init(rawValue: value)
    }

    var config: UnifiedConfig {
        switch self {
        case .latency2080: UnifiedConfig(leftFrames: 70, chunkFrames: 13, rightFrames: 13, family: .nemotronMultilingual(.en))
        case .latency1120: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7, family: .nemotronMultilingual(.en))
        case .latency560: UnifiedConfig(leftFrames: 70, chunkFrames: 2, rightFrames: 5, family: .nemotronMultilingual(.en))
        }
    }
}

/// Pure helpers for the streaming bench: how audio is cut into real-time-sized chunks and how per-clip timings roll up.
enum StreamingBenchSupport {
    static let sampleRate = 16_000

    /// Cuts `sampleCount` samples into consecutive `chunkMs` ranges. The last range holds the remainder.
    static func chunkRanges(sampleCount: Int, chunkMs: Int, sampleRate: Int = StreamingBenchSupport.sampleRate) -> [Range<Int>] {
        let size = max(1, chunkMs * sampleRate / 1000)
        return stride(from: 0, to: sampleCount, by: size).map { $0..<min($0 + size, sampleCount) }
    }

    /// Seconds into the stream at which a range's audio has been fully spoken, so a paced feeder sends it then.
    static func deliverySeconds(of range: Range<Int>, sampleRate: Int = StreamingBenchSupport.sampleRate) -> Double {
        Double(range.upperBound) / Double(sampleRate)
    }
}

struct StreamingClipResult: Codable {
    let name: String
    let audioSeconds: Double
    /// Seconds from the first sample being fed to the first non-empty partial. Nil when no partial ever appeared.
    let firstPartialSeconds: Double?
    /// Seconds from the last sample being fed to the final transcript being returned.
    let finalAfterEndSeconds: Double
    let edits: Int
    let referenceWords: Int
    let hypothesis: String
}

struct StreamingSummary: Equatable {
    let clips: Int
    let clipsWithPartial: Int
    let medianFirstPartialSeconds: Double?
    let p95FirstPartialSeconds: Double?
    let medianFinalAfterEndSeconds: Double
    let p95FinalAfterEndSeconds: Double
    let wer: Double

    static func summarize(_ results: [StreamingClipResult]) -> StreamingSummary {
        let partials = results.compactMap(\.firstPartialSeconds)
        let edits = results.reduce(0) { $0 + $1.edits }
        let words = results.reduce(0) { $0 + $1.referenceWords }
        let finals = results.map(\.finalAfterEndSeconds)
        return StreamingSummary(
            clips: results.count,
            clipsWithPartial: partials.count,
            medianFirstPartialSeconds: partials.isEmpty ? nil : Stats.median(partials),
            p95FirstPartialSeconds: partials.isEmpty ? nil : Stats.percentile(partials, 95),
            medianFinalAfterEndSeconds: Stats.median(finals),
            p95FinalAfterEndSeconds: Stats.percentile(finals, 95),
            wer: words > 0 ? Double(edits) / Double(words) : 0
        )
    }
}
