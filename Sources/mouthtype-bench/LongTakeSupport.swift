import Darwin
import Foundation

/// Word-level diff that keeps case and punctuation, so a boundary period or capital shows up where WER normalizes it away.
enum ExactTextDiff {
    struct Edit: Codable, Equatable {
        /// Index into the first text's words where the edit applies.
        let at: Int
        let removed: String
        let added: String
    }

    /// Whitespace-separated tokens, exactly as written.
    static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Edits (substitution, insertion, deletion) that turn `a` into `b`, from a longest-common-subsequence table.
    static func edits(_ a: String, _ b: String, limit: Int = 50) -> (count: Int, sample: [Edit]) {
        let x = tokens(a)
        let y = tokens(b)
        if x == y { return (0, []) }
        let columns = y.count + 1
        var table = [UInt32](repeating: 0, count: (x.count + 1) * columns)
        for i in stride(from: x.count - 1, through: 0, by: -1) {
            for j in stride(from: y.count - 1, through: 0, by: -1) {
                table[i * columns + j] =
                    x[i] == y[j] ? table[(i + 1) * columns + j + 1] + 1 : max(table[(i + 1) * columns + j], table[i * columns + j + 1])
            }
        }
        var i = 0
        var j = 0
        var count = 0
        var sample: [Edit] = []
        var pendingRemoved: [String] = []
        var pendingAdded: [String] = []
        var pendingAt = 0
        func flush() {
            guard !pendingRemoved.isEmpty || !pendingAdded.isEmpty else { return }
            count += max(pendingRemoved.count, pendingAdded.count)
            if sample.count < limit {
                sample.append(Edit(at: pendingAt, removed: pendingRemoved.joined(separator: " "), added: pendingAdded.joined(separator: " ")))
            }
            pendingRemoved = []
            pendingAdded = []
        }
        while i < x.count || j < y.count {
            if i < x.count, j < y.count, x[i] == y[j] {
                flush()
                i += 1
                j += 1
            } else if j < y.count, i == x.count || table[i * columns + j + 1] >= table[(i + 1) * columns + j] {
                if pendingRemoved.isEmpty, pendingAdded.isEmpty { pendingAt = i }
                pendingAdded.append(y[j])
                j += 1
            } else {
                if pendingRemoved.isEmpty, pendingAdded.isEmpty { pendingAt = i }
                pendingRemoved.append(x[i])
                i += 1
            }
        }
        flush()
        return (count, sample)
    }
}

/// Stands in for the capture path: audio arrives in real-time-sized chunks, optionally held until it would have been spoken.
/// The chunk cut and delivery times come from `StreamingBenchSupport`, the same ones the streaming bench uses.
enum LongTakeFeeder {
    /// Hands each chunk to `sink` and returns when the last one has been delivered, which is key-up.
    /// `speed` above 1 plays faster than real time, for checking a paced run without waiting for it.
    static func feed(
        samples: [Float], chunkMs: Int = 160, paced: Bool, speed: Double = 1,
        sleepUntil: (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) },
        sink: (ArraySlice<Float>) -> Void
    ) async throws -> ContinuousClock.Instant {
        let clock = ContinuousClock()
        let start = clock.now
        var delivered = start
        for range in StreamingBenchSupport.chunkRanges(sampleCount: samples.count, chunkMs: chunkMs) {
            if paced {
                let due = start + .seconds(StreamingBenchSupport.deliverySeconds(of: range) / max(speed, 0.01))
                try await sleepUntil(due)
            }
            sink(samples[range])
            delivered = clock.now
        }
        return delivered
    }
}

/// Process CPU time (user plus system) from the kernel, for CPU use over a stretch of a run.
enum ProcessCPU {
    static func seconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func value(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return value(usage.ru_utime) + value(usage.ru_stime)
    }

    static func loadAverage1m() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) > 0 else { return 0 }
        return loads[0]
    }
}

struct LongTakeRun: Codable {
    var run: Int
    var captureCPUSeconds: Double
    var featuresMs: Double
    var wavMs: Double
    var voicedRangeMs: Double
    var trimMs: Double
    /// `engine.transcribe`: ASR and VAD together, plus boost when a bias is set.
    var engineMs: Double
    /// Key-up to text: features, WAV, voiced range, trim and the engine call, in the order the app runs them.
    var releaseToFinalMs: Double
    var releaseCPUSeconds: Double
    var footprintMB: Double
    var text: String
}

struct LongTakeSplitRun: Codable {
    var run: Int
    var asrMs: Double
    var vadMs: Double
}

struct LongTakeBoostRun: Codable {
    var run: Int
    var engineMs: Double
    /// `applied`, `timed-out`, `skipped-busy`, `no-change` or `unknown` when the process log could not be read.
    var outcome: String
    var appliedTerms: [String]
    var exactDiffsVsUnboosted: Int
    /// How long the abandoned rescoring from an earlier run kept the booster busy before this run could start.
    var busyWaitSeconds: Double
}

struct LongTakeFixtureResult: Codable {
    var name: String
    var kind: String
    var targetSeconds: Double
    var audioSeconds: Double
    var digest: String
    var clipCount: Int
    var referenceWords: Int
    var pauseCounts: [String: Int]
    var longestPauseSeconds: Double
    var runs: [LongTakeRun] = []
    var splits: [LongTakeSplitRun] = []
    var boostRuns: [LongTakeBoostRun] = []
    var edits = 0
    var wer = 0.0
    /// Exact-text edits between each run and run 1 (all zero means the whole-take path is deterministic).
    var runToRunDiffs: [Int] = []
    var text = ""
    var diffSampleVsFirstRun: [ExactTextDiff.Edit] = []
    var boostDiffSample: [ExactTextDiff.Edit] = []
}

struct LongTakeReportData: Codable {
    var date: String
    var machine: MachineInfo
    var mode: String
    var engine: String
    var seed: UInt64
    var runsPerFixture: Int
    var paced: Bool
    var corpus: String
    var corpusClips: Int
    var manifestRevision: String
    var loadAverageBefore: Double
    var loadAverageAfter: Double
    var boostTerms: [String]
    var boostTimeoutMs: Int
    var peakFootprintMB: Double
    var fixtures: [LongTakeFixtureResult]
}
