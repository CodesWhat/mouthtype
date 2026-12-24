import CryptoKit
import Foundation
import MouthtypeCore

/// A clip as the long-take builder sees it: audio at 16 kHz mono plus the reference words spoken in it.
struct LongTakeSource: Equatable {
    let name: String
    let samples: [Float]
    let reference: String
}

/// Seeded generator, so a fixture is the same on every machine and every run (SplitMix64).
struct LongTakeRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in `range`, from the top 53 bits.
    mutating func uniform(_ range: ClosedRange<Double>) -> Double {
        let unit = Double(next() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    /// Uniform in -1...1.
    mutating func unit() -> Float { Float(uniform(-1...1)) }
}

/// The pinned LibriSpeech manifest (`scripts/bakeoff-librispeech-manifest.json`): the real clips in row order.
struct LongTakeManifest: Decodable, Equatable {
    struct Clip: Decodable, Equatable {
        let id: String
        let sha256: String
        let text: String
    }

    let dataset: String
    let revision: String
    let clips: [Clip]

    /// Dataset revision the 409-clip corpus is pinned to.
    static let pinnedRevision = "71cacbfb7e2354c4226d01e70d77d5fca3d04ba1"
    static let pinnedClipCount = 300
    /// SHA-256 of the clip ids joined by newlines, in row order. A reordered or swapped manifest changes it.
    static let pinnedIDDigest = "9f85cf98adae3350d8602cb4e8c85b2296b74c2f5d0a24d571edff799a133730"
    /// The whole bakeoff corpus: 300 pinned real clips plus the synthetic and custom ones.
    static let pinnedCorpusClipCount = 409

    enum Failure: Error, LocalizedError, Equatable {
        case revisionMoved(String)
        case clipCount(Int)
        case idsDrifted(String)
        case duplicateID(String)
        case missingClip(String)
        case corpusSize(Int)

        var errorDescription: String? {
            switch self {
            case let .revisionMoved(found): "manifest revision \(found) is not the pinned \(LongTakeManifest.pinnedRevision)"
            case let .clipCount(found): "manifest has \(found) clips, expected \(LongTakeManifest.pinnedClipCount)"
            case let .idsDrifted(found): "manifest clip ids hash to \(found), not the pinned \(LongTakeManifest.pinnedIDDigest)"
            case let .duplicateID(id): "manifest lists \(id) twice"
            case let .missingClip(name): "corpus has no clip \(name) that the manifest pins"
            case let .corpusSize(found):
                "corpus has \(found) clips, expected \(LongTakeManifest.pinnedCorpusClipCount). Rebuild it with scripts/bakeoff-corpus.py --librispeech, or pass --allow-partial-corpus"
            }
        }
    }

    static func load(from url: URL) throws -> LongTakeManifest {
        try JSONDecoder().decode(LongTakeManifest.self, from: Data(contentsOf: url))
    }

    var idDigest: String {
        let joined = clips.map(\.id).joined(separator: "\n")
        return DigestHex.string(SHA256.hash(data: Data(joined.utf8)))
    }

    /// Throws unless this is exactly the manifest the baseline numbers were taken against.
    func verifyPinned() throws {
        guard revision == Self.pinnedRevision else { throw Failure.revisionMoved(revision) }
        guard clips.count == Self.pinnedClipCount else { throw Failure.clipCount(clips.count) }
        var seen = Set<String>()
        for clip in clips where !seen.insert(clip.id).inserted { throw Failure.duplicateID(clip.id) }
        guard idDigest == Self.pinnedIDDigest else { throw Failure.idsDrifted(idDigest) }
    }

    /// The corpus clips in pinned order: every manifest `real-<id>` clip in row order, then the rest sorted by name.
    /// A manifest clip the corpus lacks is an error, so a take never silently skips pinned audio, unless the run already
    /// said it is on a partial corpus.
    func ordered<Clip>(_ clips: [Clip], name: (Clip) -> String, allowMissing: Bool = false) throws -> [Clip] {
        let byName = Dictionary(clips.map { (name($0), $0) }, uniquingKeysWith: { first, _ in first })
        let pinned = try self.clips.compactMap { entry -> Clip? in
            guard let clip = byName["real-\(entry.id)"] else {
                if allowMissing { return nil }
                throw Failure.missingClip("real-\(entry.id)")
            }
            return clip
        }
        let pinnedNames = Set(self.clips.map { "real-\($0.id)" })
        let rest = clips.filter { !pinnedNames.contains(name($0)) }.sorted { name($0) < name($1) }
        return pinned + rest
    }
}

enum LongTakeKind: String, Codable, CaseIterable {
    /// Pauses as the design describes: 0.2-0.6 s between clips, 1-2.5 s about every 45 s.
    case plain
    /// No pause longer than 0.6 s anywhere, so no cut rule can find a clean boundary.
    case noPause = "no-pause"
    /// Noise-only stretches (8-20 s every 60 s or so) that are loud enough to count as non-silence.
    case noiseStretches = "noise-stretches"
    /// A loud event late in the take, which raises the peak the head trim is measured against.
    case lateLoudEvent = "late-loud-event"
}

enum LongTakePauseKind: String, Codable, Equatable {
    case gap
    case paragraph
    case noise
    case loudEvent = "loud-event"
}

struct LongTakePause: Codable, Equatable {
    let kind: LongTakePauseKind
    let startSample: Int
    let sampleCount: Int
}

struct LongTakeFixture {
    let name: String
    let kind: LongTakeKind
    let targetSeconds: Double
    let seed: UInt64
    let samples: [Float]
    /// The reference words of every clip in the take, in order.
    let reference: String
    let clipNames: [String]
    let pauses: [LongTakePause]

    var seconds: Double { Double(samples.count) / Double(LongTakeBuilder.sampleRate) }

    /// SHA-256 of the samples' bit patterns, so two builds can be compared without keeping both.
    var digest: String {
        var hash = SHA256()
        samples.withUnsafeBytes { hash.update(bufferPointer: $0) }
        return DigestHex.string(hash.finalize())
    }
}

enum LongTakeBuilder {
    static let sampleRate = 16_000
    static let gapRange: ClosedRange<Double> = 0.2...0.6
    static let paragraphRange: ClosedRange<Double> = 1.0...2.5
    static let paragraphEvery = 45.0
    static let noiseEvery = 60.0
    static let noiseStretchRange: ClosedRange<Double> = 8...20
    static let eventSeconds = 0.3
    /// Where the loud event goes: the first gap at or after this fraction of the take.
    static let eventAt = 0.9
    /// Room tone in pauses, well under `SilenceTrimmer.minimumLevel` (0.003 RMS).
    static let roomTone: Float = 0.0004
    static let noiseAmplitude: Float = 0.05
    static let eventAmplitude: Float = 0.9

    /// Concatenates `sources` in order, cycling when they run out, with seeded pauses between clips. A clip that would push
    /// the take past `targetSeconds` is skipped, so the take lands just under the target and never cuts speech.
    static func build(
        kind: LongTakeKind, targetSeconds: Double, sources: [LongTakeSource], seed: UInt64 = 7, name: String? = nil
    ) -> LongTakeFixture {
        precondition(!sources.isEmpty, "a long take needs at least one clip")
        var random = LongTakeRandom(seed: seed)
        let target = Int((targetSeconds * Double(sampleRate)).rounded())
        var samples: [Float] = []
        samples.reserveCapacity(target + sampleRate * 4)
        var references: [String] = []
        var clipNames: [String] = []
        var pauses: [LongTakePause] = []
        var sinceParagraph = 0.0
        var sinceNoise = 0.0
        var eventPlaced = false
        let shortest = sources.map(\.samples.count).min() ?? 0
        var index = 0
        var skippedInARow = 0

        while skippedInARow < sources.count {
            let source = sources[index % sources.count]
            index += 1
            // Draw the pause first so a skipped clip does not shift the pauses that follow it.
            let gapSeconds = random.uniform(gapRange)
            let paragraphSeconds = random.uniform(paragraphRange)
            let noiseSeconds = random.uniform(noiseStretchRange)
            let gapSamples = seconds(gapSeconds)
            let isFirst = clipNames.isEmpty
            let needed = source.samples.count + (isFirst ? 0 : gapSamples)
            guard samples.count + needed <= target else {
                skippedInARow += 1
                if target - samples.count < shortest { break }
                continue
            }
            skippedInARow = 0
            if !isFirst {
                let elapsed = Double(samples.count) / Double(sampleRate)
                var pauseKind = LongTakePauseKind.gap
                var pauseSamples = gapSamples
                if kind != .noPause, sinceParagraph >= paragraphEvery {
                    pauseKind = .paragraph
                    pauseSamples = seconds(paragraphSeconds)
                    sinceParagraph = 0
                }
                if kind == .noiseStretches, sinceNoise >= noiseEvery, pauseKind == .paragraph {
                    appendNoise(seconds: noiseSeconds, into: &samples, pauses: &pauses, random: &random)
                    sinceNoise = 0
                }
                if kind == .lateLoudEvent, !eventPlaced, elapsed >= targetSeconds * eventAt {
                    appendEvent(into: &samples, pauses: &pauses, random: &random)
                    eventPlaced = true
                }
                pauses.append(LongTakePause(kind: pauseKind, startSample: samples.count, sampleCount: pauseSamples))
                appendRoomTone(count: pauseSamples, into: &samples, random: &random)
                sinceParagraph += Double(pauseSamples) / Double(sampleRate)
                sinceNoise += Double(pauseSamples) / Double(sampleRate)
            }
            samples.append(contentsOf: source.samples)
            references.append(source.reference)
            clipNames.append(source.name)
            let spoken = Double(source.samples.count) / Double(sampleRate)
            sinceParagraph += spoken
            sinceNoise += spoken
        }
        let label = name ?? "\(kind.rawValue)-\(Int(targetSeconds))s"
        return LongTakeFixture(
            name: label, kind: kind, targetSeconds: targetSeconds, seed: seed, samples: samples,
            reference: references.joined(separator: " "), clipNames: clipNames, pauses: pauses)
    }

    private static func seconds(_ value: Double) -> Int { Int((value * Double(sampleRate)).rounded()) }

    private static func appendRoomTone(count: Int, into samples: inout [Float], random: inout LongTakeRandom) {
        for _ in 0..<count { samples.append(random.unit() * roomTone) }
    }

    private static func appendNoise(seconds length: Double, into samples: inout [Float], pauses: inout [LongTakePause], random: inout LongTakeRandom) {
        let count = seconds(length)
        pauses.append(LongTakePause(kind: .noise, startSample: samples.count, sampleCount: count))
        for _ in 0..<count { samples.append(random.unit() * noiseAmplitude) }
    }

    private static func appendEvent(into samples: inout [Float], pauses: inout [LongTakePause], random: inout LongTakeRandom) {
        let count = seconds(eventSeconds)
        pauses.append(LongTakePause(kind: .loudEvent, startSample: samples.count, sampleCount: count))
        for step in 0..<count {
            let decay = Float(1.0 - Double(step) / Double(count))
            samples.append(random.unit() * eventAmplitude * decay)
        }
    }
}
