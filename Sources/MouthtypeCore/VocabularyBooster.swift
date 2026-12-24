import FluidAudio
import Foundation
import os
import Synchronization

/// Words from the booster's log lines that `mouthtype-bench` reads back, so the two can't drift apart.
public enum VocabularyBoostLogText {
    public static let timedOut = "vocabulary rescoring timed out"
    public static let stillRunning = "vocabulary rescoring is still running"
    public static let partial = "keeping the blocks already rescored"
}

/// Where recognition-time vocabulary boosting stands, for a status line in Settings.
public enum VocabularyBoostStatus: Sendable, Equatable {
    case off
    case downloading(fraction: Double?)
    case preparing
    case ready
    case failed(String)

    public var text: String {
        switch self {
        case .off: return ""
        case let .downloading(fraction):
            guard let fraction else { return "Downloading the vocabulary model\u{2026}" }
            return "Downloading the vocabulary model: \(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
        case .preparing: return "Preparing the vocabulary model\u{2026}"
        case .ready: return "Vocabulary model ready"
        case let .failed(message): return "Vocabulary model unavailable, dictating without it: \(message)"
        }
    }
}

extension Notification.Name {
    /// Posted (any thread) when `VocabularyBoostStatusCenter.current` changes.
    public static let vocabularyBoostStatusChanged = Notification.Name("MouthtypeVocabularyBoostStatusChanged")
}

/// Process-wide latest boost status. The engine writes it; Settings reads it and listens for the notification.
public enum VocabularyBoostStatusCenter {
    private static let state = Mutex<VocabularyBoostStatus>(.off)

    public static var current: VocabularyBoostStatus { state.withLock { $0 } }

    public static func set(_ status: VocabularyBoostStatus) {
        let changed = state.withLock { value -> Bool in
            guard value != status else { return false }
            value = status
            return true
        }
        if changed { NotificationCenter.default.post(name: .vocabularyBoostStatusChanged, object: nil) }
    }
}

/// What a rescoring pass decided. Text is only trusted when `wasModified`.
struct VocabularyRescore: Sendable, Equatable {
    /// One replacement the rescorer made: the words it heard and the saved spelling it put in their place.
    struct Replacement: Sendable, Equatable {
        var heard: String
        var term: String
    }

    var text: String
    var wasModified: Bool
    var appliedTerms: [String]
    var replacements: [Replacement]

    init(text: String, wasModified: Bool, appliedTerms: [String], replacements: [Replacement] = []) {
        self.text = text
        self.wasModified = wasModified
        self.appliedTerms = appliedTerms
        self.replacements = replacements
    }
}

/// The seam over FluidAudio's CTC session, so tests never load a model.
protocol VocabularyRescoring: Sendable {
    /// Nil means nothing to report. It must never throw: boosting cannot fail a take.
    func rescore(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> VocabularyRescore?
}

/// A boosted transcript: the new text and the terms that ended up in it.
struct BoostedText: Sendable, Equatable {
    /// One block of a long file: the token timings it came from and the text they read as after the boost.
    struct Block: Sendable, Equatable {
        var tokens: Range<Int>
        var text: String
    }

    var text: String
    var appliedTerms: [String]
    /// Covers every token in order when the audio was rescored in blocks. Empty when it was rescored whole.
    var blocks: [Block] = []
}

/// Builds and caches one rescoring session per vocabulary and runs it, bounded, after the primary transcript.
/// Every failure path returns nil so the caller keeps the unboosted text.
actor VocabularyBooster {
    typealias Prepare =
        @Sendable (VocabularyBias, @escaping @Sendable (VocabularyBoostStatus) -> Void) async throws
        -> any VocabularyRescoring

    /// The floor, and the whole budget for a short take. Rescoring costs about 90 ms at 60 s of audio, so a few seconds
    /// of speech finishes far inside it.
    static let defaultTimeout: Duration = .milliseconds(1500)
    /// Added per minute of audio. Measured cost is about 75 ms a minute at 5 min, so this leaves roughly 2x headroom.
    static let defaultTimeoutPerMinute: Duration = .milliseconds(150)
    /// Upper bound for a take. Covers the longest one (60 min, about 5 s measured) and still ends the wait in a few seconds.
    /// Longer audio is a file, which `defaultLongTimeoutPerMinute` covers instead.
    static let defaultTimeoutCap: Duration = .seconds(8)
    static let defaultRetryAfter: Duration = .seconds(300)

    private static let log = Logger(subsystem: "com.codeswhat.mouthtype", category: "vocabulary-boost")

    private let prepare: Prepare
    private let release: @Sendable () async -> Void
    private let prefetchModel: (@Sendable (@escaping @Sendable (VocabularyBoostStatus) -> Void) async throws -> Void)?
    private let timeout: Duration
    private let timeoutPerMinute: Duration
    private let timeoutCap: Duration
    private let longTimeoutPerMinute: Duration
    private let retryAfter: Duration
    private let report: @Sendable (VocabularyBoostStatus) -> Void

    private var bias: VocabularyBias?
    private var session: (any VocabularyRescoring)?
    private var building: Task<Void, Never>?
    private var failedAt: ContinuousClock.Instant?
    private var generation = 0
    /// True while a rescoring call is still running, including one its caller already gave up on. FluidAudio's
    /// scoring is synchronous and cancelling the task does not stop it, so a new take must not stack another on top.
    private var rescoring = false
    /// How many sessions were built, for tests and the log.
    private(set) var sessionsBuilt = 0

    init(
        timeout: Duration = VocabularyBooster.defaultTimeout,
        timeoutPerMinute: Duration = VocabularyBooster.defaultTimeoutPerMinute,
        timeoutCap: Duration = VocabularyBooster.defaultTimeoutCap,
        longTimeoutPerMinute: Duration = VocabularyBooster.defaultLongTimeoutPerMinute,
        retryAfter: Duration = VocabularyBooster.defaultRetryAfter,
        prepare: @escaping Prepare,
        release: @escaping @Sendable () async -> Void = {},
        prefetch: (@Sendable (@escaping @Sendable (VocabularyBoostStatus) -> Void) async throws -> Void)? = nil,
        report: @escaping @Sendable (VocabularyBoostStatus) -> Void = { VocabularyBoostStatusCenter.set($0) }
    ) {
        self.timeout = timeout
        self.timeoutPerMinute = timeoutPerMinute
        self.timeoutCap = timeoutCap
        self.longTimeoutPerMinute = longTimeoutPerMinute
        self.retryAfter = retryAfter
        self.prepare = prepare
        self.release = release
        self.prefetchModel = prefetch
        self.report = report
        DependencyLogging.keepTermsOutOfLogs()
    }

    /// Sets the vocabulary. An unchanged one keeps the cached session; a changed one rebuilds it in the background;
    /// nil or empty releases everything. Never waits for a download, so a take is not held up by one.
    /// With `settleWithin`, a changed vocabulary also waits that long for its session, so a take whose terms differ
    /// from the last one's (editor hints) is still boosted. A slow build is left running and the take goes unboosted.
    func setBias(_ new: VocabularyBias?, settleWithin: Duration? = nil) async {
        let new = new?.isEmpty == false ? new : nil
        if new == bias {
            // Already building (started early, e.g. at key-down): the budget still applies, but only to what is left of the build.
            if new != nil, let settleWithin, let building {
                _ = await Self.withTimeout(settleWithin) { await building.value }
                return
            }
            guard new != nil, session == nil, building == nil, let failedAt,
                ContinuousClock.now - failedAt >= retryAfter
            else { return }
        }
        generation += 1
        building?.cancel()
        building = nil
        session = nil
        failedAt = nil
        bias = new
        guard let new else {
            report(.off)
            await release()
            return
        }
        start(new, generation: generation)
        if let settleWithin, let building {
            _ = await Self.withTimeout(settleWithin) { await building.value }
        }
    }

    /// Turns the boost off for good: cancels a build or prefetch in flight and releases the model. Unlike `setBias(nil)`,
    /// which is a no-op when there was no bias, this also stops a prefetch that never set one.
    func disable() async {
        generation += 1
        building?.cancel()
        building = nil
        session = nil
        failedAt = nil
        bias = nil
        report(.off)
        await release()
    }

    /// Downloads and loads the model with no vocabulary, so turning Names on before any word is saved still fetches it.
    /// Reports preparing, then ready or failed, and releases the model again: a session loads it when words arrive.
    /// Does nothing while a vocabulary is set or a build is running, since those already fetch it.
    func prefetch() {
        guard let prefetchModel, bias == nil, building == nil else { return }
        generation += 1
        let generation = generation
        failedAt = nil
        report(.preparing)
        let report = report
        let release = release
        building = Task { [weak self] in
            do {
                try await prefetchModel(report)
                try Task.checkCancellation()
                await release()
                await self?.prefetchFinished(generation: generation)
            } catch is CancellationError {
                return
            } catch {
                await self?.fail(error, generation: generation)
            }
        }
    }

    private func prefetchFinished(generation: Int) {
        guard generation == self.generation else { return }
        building = nil
        report(.ready)
    }

    /// Resolves once the session for the current vocabulary is built or has failed. For tests and the bench.
    func waitUntilSettled() async {
        await building?.value
    }

    var isReady: Bool { session != nil }

    /// The rescored text, or nil to keep the unboosted one: not ready, nothing changed, timed out, or the rescorer had nothing.
    /// Audio longer than `longAudioSeconds` is rescored in blocks, and cancelling the caller stops it after the current one.
    func boost(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> BoostedText? {
        let seconds = Double(samples.count) / Double(SilenceTrimmer.sampleRate)
        guard let session, !tokenTimings.isEmpty, !samples.isEmpty else {
            if seconds > Self.longAudioSeconds, bias != nil, session == nil {
                Self.log.warning("the vocabulary model isn't ready for \(Int(seconds.rounded()), privacy: .public) s of audio; using the plain transcript")
            }
            return nil
        }
        guard !rescoring else {
            Self.log.warning("\(Self.busyMessage, privacy: .public)")
            return nil
        }
        rescoring = true
        let limit = Self.timeout(
            forAudioSeconds: seconds, floor: timeout, perMinute: timeoutPerMinute, cap: timeoutCap,
            longPerMinute: longTimeoutPerMinute, isFile: Self.rescoringFile)
        guard seconds <= Self.longAudioSeconds else {
            return await boostInBlocks(session, text: text, tokenTimings: tokenTimings, samples: samples, limit: limit)
        }
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = await Self.withTimeout(limit) { [weak self] in
            let result = await session.rescore(text: text, tokenTimings: tokenTimings, samples: samples)
            await self?.rescoringFinished()
            return result
        }
        guard let outcome else {
            Self.log.warning("\(Self.timeoutMessage(audioSeconds: seconds, limit: limit, elapsed: clock.now - started), privacy: .public)")
            return nil
        }
        guard let rescore = outcome else { return nil }
        return Self.boosted(rescore, over: text, bias: bias)
    }

    /// Runs the blocks in their own task, so a cancelled caller or a passed limit can stop it between blocks. A cancelled
    /// caller waits for the block in hand, which leaves nothing running to hold up the next take.
    private func boostInBlocks(
        _ session: any VocabularyRescoring, text: String, tokenTimings: [TokenTiming], samples: [Float], limit: Duration
    ) async -> BoostedText? {
        let bias = bias
        let progress = BlockProgress()
        let work = Task { [weak self] in
            let result = await Self.rescoreInBlocks(
                session, bias: bias, text: text, tokenTimings: tokenTimings, samples: samples, progress: progress)
            await self?.rescoringFinished()
            return result
        }
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = await withTaskCancellationHandler {
            await Self.withTimeout(limit) { await work.value }
        } onCancel: {
            work.cancel()
        }
        guard let outcome else {
            work.cancel()
            guard !Task.isCancelled else { return nil }
            let seconds = Double(samples.count) / Double(SilenceTrimmer.sampleRate)
            let elapsed = clock.now - started
            let kept = progress.partial()
            guard kept.done > 0 else {
                Self.log.warning("\(Self.timeoutMessage(audioSeconds: seconds, limit: limit, elapsed: elapsed), privacy: .public)")
                return nil
            }
            let message = Self.partialMessage(audioSeconds: seconds, limit: limit, elapsed: elapsed, done: kept.done, total: kept.total)
            Self.log.warning("\(message, privacy: .public)")
            return kept.boosted
        }
        return Task.isCancelled ? nil : outcome
    }

    /// The rescorer's answer for `text` with its punctuation put back, or nil when it changes nothing.
    static func boosted(_ rescore: VocabularyRescore, over text: String, bias: VocabularyBias?) -> BoostedText? {
        guard rescore.wasModified else { return nil }
        let rebuilt = rescore.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rebuilt.isEmpty else { return nil }
        let known = knownTerms(bias: bias, replacements: rescore.replacements)
        let boosted = restoringPunctuation(original: text, boosted: rebuilt, known: known)
        guard boosted != text else { return nil }
        return BoostedText(text: boosted, appliedTerms: rescore.appliedTerms)
    }

    /// A take's budget is the floor plus `perMinute` for each minute, never above `cap` (a floor above the cap wins).
    /// A file longer than `longAudioSeconds` gets the floor plus `longPerMinute` for each minute, with no cap. A take that
    /// long stays on the take budget, since its paste is waiting.
    static func timeout(
        forAudioSeconds seconds: Double, floor: Duration, perMinute: Duration, cap: Duration,
        longPerMinute: Duration = VocabularyBooster.defaultLongTimeoutPerMinute, isFile: Bool = false
    ) -> Duration {
        guard !isFile || seconds <= longAudioSeconds else { return floor + longPerMinute * (seconds / 60) }
        let extra = perMinute * (max(0, seconds) / 60)
        return min(floor + extra, max(cap, floor))
    }

    static let busyMessage = "an earlier \(VocabularyBoostLogText.stillRunning); using the plain transcript"

    /// Durations only, never transcript text.
    static func timeoutMessage(audioSeconds: Double, limit: Duration, elapsed: Duration) -> String {
        "\(VocabularyBoostLogText.timedOut) on \(Int(audioSeconds.rounded())) s of audio after \(elapsed.description) (limit \(limit.description)); using the plain transcript"
    }

    /// Counts and durations only, never transcript text.
    static func partialMessage(audioSeconds: Double, limit: Duration, elapsed: Duration, done: Int, total: Int) -> String {
        "\(VocabularyBoostLogText.timedOut) on \(Int(audioSeconds.rounded())) s of audio after \(elapsed.description) (limit \(limit.description)); \(VocabularyBoostLogText.partial), \(done) of \(total)"
    }

    private func rescoringFinished() { rescoring = false }

    private func start(_ bias: VocabularyBias, generation: Int) {
        report(.preparing)
        let prepare = prepare
        let report = report
        building = Task { [weak self] in
            do {
                let built = try await prepare(bias, report)
                try Task.checkCancellation()
                await self?.finish(built, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                await self?.fail(error, generation: generation)
            }
        }
    }

    private func finish(_ built: any VocabularyRescoring, generation: Int) {
        guard generation == self.generation else { return }
        session = built
        sessionsBuilt += 1
        building = nil
        report(.ready)
    }

    private func fail(_ error: Error, generation: Int) {
        guard generation == self.generation else { return }
        Self.log.error("vocabulary model unavailable: \(error.localizedDescription, privacy: .public)")
        failedAt = .now
        building = nil
        report(.failed(error.localizedDescription))
    }

    /// Runs `operation` and returns its value, or nil if `limit` passes first. The slow call is abandoned, not awaited.
    static func withTimeout<T: Sendable>(_ limit: Duration, _ operation: @escaping @Sendable () async -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = Once(continuation)
            let work = Task { once.resolve(await operation()) }
            Task {
                try? await Task.sleep(for: limit)
                once.resolve(nil)
                work.cancel()
            }
        }
    }
}

/// Resumes a continuation exactly once, from whichever racer gets there first.
private final class Once<T: Sendable>: Sendable {
    private let slot: Mutex<CheckedContinuation<T?, Never>?>

    init(_ continuation: CheckedContinuation<T?, Never>) { slot = Mutex(continuation) }

    func resolve(_ value: T?) {
        let waiting = slot.withLock { slot -> CheckedContinuation<T?, Never>? in
            defer { slot = nil }
            return slot
        }
        waiting?.resume(returning: value)
    }
}

extension VocabularyBooster {
    /// One stretch of an alignment between the original words and the rescored words.
    enum Run: Equatable {
        case same(old: Int, new: Int)
        case changed(old: Range<Int>, new: Range<Int>)
    }

    /// Longest-common-subsequence alignment of two word lists, as shared words and the changed stretches between them.
    /// The common prefix is matched directly. When no word repeats across the rest, the common suffix is matched too
    /// and the middle goes through a Myers diff, which is near linear when the rescorer changed a few words. Repeated
    /// shared words make the tie-break between equal-length alignments matter, so those go through a banded copy of
    /// the full table with its original forward traversal. A middle with too many edits falls back to the full table.
    static func align(_ old: [String], _ new: [String]) -> [Run] {
        var head = 0
        while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
        if hasRepeatedSharedWord(old[head...], new[head...]) {
            let rest =
                alignWidening(old, head..<old.count, new, head..<new.count)
                ?? alignTable(old, head..<old.count, new, head..<new.count)
            return (0..<head).map { .same(old: $0, new: $0) } + rest
        }
        var tail = 0
        while tail < old.count - head, tail < new.count - head,
            old[old.count - 1 - tail] == new[new.count - 1 - tail]
        { tail += 1 }
        let oldEnd = old.count - tail, newEnd = new.count - tail
        var runs: [Run] = (0..<head).map { .same(old: $0, new: $0) }
        runs += alignMiddle(old, head..<oldEnd, new, head..<newEnd)
        runs += (0..<tail).map { .same(old: oldEnd + $0, new: newEnd + $0) }
        return runs
    }

    private static func hasRepeatedSharedWord(_ old: ArraySlice<String>, _ new: ArraySlice<String>) -> Bool {
        var oldCounts: [String: Int] = [:]
        for word in old { oldCounts[word, default: 0] += 1 }
        var newCounts: [String: Int] = [:]
        for word in new { newCounts[word, default: 0] += 1 }
        return oldCounts.contains { word, count in
            guard let other = newCounts[word] else { return false }
            return count > 1 || other > 1
        }
    }

    /// Edit-distance cap for the Myers pass. Past it the trace storage grows quadratically, so the table takes over.
    private static let myersEditCap = 512

    /// Matched (old, new) index pairs of a minimal alignment, or nil when it needs more than `myersEditCap` edits.
    private static func myersMatches(_ old: [String], _ oldRange: Range<Int>, _ new: [String], _ newRange: Range<Int>) -> [(Int, Int)]? {
        let (o, n) = (oldRange.lowerBound, newRange.lowerBound)
        let rows = oldRange.count, cols = newRange.count
        let cap = min(myersEditCap, rows + cols)
        let offset = cap + 1
        var v = [Int](repeating: 0, count: 2 * cap + 3)
        var trace: [[Int]] = []
        var found = -1
        search: for d in 0...cap {
            trace.append(v)
            for k in stride(from: -d, through: d, by: 2) {
                var x = (k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1])) ? v[offset + k + 1] : v[offset + k - 1] + 1
                var y = x - k
                while x < rows, y < cols, old[o + x] == new[n + y] { x += 1; y += 1 }
                v[offset + k] = x
                if x >= rows, y >= cols { found = d; break search }
            }
        }
        guard found >= 0 else { return nil }
        var matches: [(Int, Int)] = []
        var x = rows, y = cols
        for d in stride(from: found, through: 1, by: -1) {
            let vd = trace[d]
            let k = x - y
            let prevK = (k == -d || (k != d && vd[offset + k - 1] < vd[offset + k + 1])) ? k + 1 : k - 1
            let prevX = vd[offset + prevK], prevY = prevX - prevK
            while x > prevX, y > prevY { matches.append((o + x - 1, n + y - 1)); x -= 1; y -= 1 }
            x = prevX
            y = prevY
        }
        while x > 0, y > 0 { matches.append((o + x - 1, n + y - 1)); x -= 1; y -= 1 }
        matches.reverse()
        return matches
    }

    private static func alignMiddle(_ old: [String], _ oldRange: Range<Int>, _ new: [String], _ newRange: Range<Int>) -> [Run] {
        let rows = oldRange.count, cols = newRange.count
        guard rows > 0 || cols > 0 else { return [] }
        if let matches = myersMatches(old, oldRange, new, newRange) {
            var runs: [Run] = []
            var r = oldRange.lowerBound, c = newRange.lowerBound
            for (mo, mn) in matches {
                if mo > r || mn > c { runs.append(.changed(old: r..<mo, new: c..<mn)) }
                runs.append(.same(old: mo, new: mn))
                (r, c) = (mo + 1, mn + 1)
            }
            if r < oldRange.upperBound || c < newRange.upperBound {
                runs.append(.changed(old: r..<oldRange.upperBound, new: c..<newRange.upperBound))
            }
            return runs
        }
        return alignTable(old, oldRange, new, newRange)
    }

    /// Most insertions plus deletions the banded alignment handles. A path that cheap never leaves 16 diagonals either side.
    static let alignBandEdits = 16
    /// Table columns kept per row by the banded alignment.
    static var alignBandColumns: Int { 2 * alignBandEdits + 1 }

    /// The banded alignment, widened until the edits fit. The full table for a two-hour file's 20,000 words is
    /// gigabytes, and a long file with saved words in it easily passes 16 edits.
    static func alignWidening(_ old: [String], _ oldRange: Range<Int>, _ new: [String], _ newRange: Range<Int>) -> [Run]? {
        for edits in [alignBandEdits, 128, 1_024, 4_096] {
            if let runs = alignBanded(old, oldRange, new, newRange, edits: edits) { return runs }
            // A band wider than the table saves nothing.
            if edits >= newRange.count { break }
        }
        return nil
    }

    /// The full table's alignment, computed only on the diagonals within `edits` of the start. Any alignment
    /// of at most that many edits stays inside the band, so the table values on the traceback match the full table
    /// and the same traversal gives identical runs. Returns nil when the band finds a longer distance.
    static func alignBanded(
        _ old: [String], _ oldRange: Range<Int>, _ new: [String], _ newRange: Range<Int>, edits: Int = alignBandEdits
    ) -> [Run]? {
        let rows = oldRange.count, cols = newRange.count
        guard rows > 0 || cols > 0 else { return [] }
        guard abs(rows - cols) <= edits else { return nil }
        let (o, n) = (oldRange.lowerBound, newRange.lowerBound)
        let half = edits, width = 2 * edits + 1
        let unreachable = Int.min / 2
        var table = [Int](repeating: unreachable, count: (rows + 1) * width)
        // Cell (r, c) lives at r * width + (c - r + half), and only exists while |c - r| <= half and c <= cols.
        @inline(__always) func index(_ r: Int, _ c: Int) -> Int? {
            let d = c - r
            guard d >= -half, d <= half, c >= 0, c <= cols else { return nil }
            return r * width + d + half
        }
        @inline(__always) func value(_ r: Int, _ c: Int) -> Int {
            guard let i = index(r, c) else { return unreachable }
            return table[i]
        }
        for r in stride(from: rows, through: 0, by: -1) {
            for c in stride(from: min(cols, r + half), through: max(0, r - half), by: -1) {
                let i = index(r, c)!
                if r == rows || c == cols {
                    table[i] = 0
                } else if old[o + r] == new[n + c] {
                    table[i] = value(r + 1, c + 1) + 1
                } else {
                    table[i] = max(value(r + 1, c), value(r, c + 1))
                }
            }
        }
        let lcs = value(0, 0)
        guard lcs >= 0, rows + cols - 2 * lcs <= edits else { return nil }
        var runs: [Run] = []
        var r = 0, c = 0
        while r < rows || c < cols {
            if r < rows, c < cols, old[o + r] == new[n + c] {
                runs.append(.same(old: o + r, new: n + c))
                r += 1
                c += 1
                continue
            }
            let (startOld, startNew) = (r, c)
            while r < rows || c < cols {
                if r < rows, c < cols, old[o + r] == new[n + c] { break }
                if c >= cols || (r < rows && value(r + 1, c) >= value(r, c + 1)) { r += 1 } else { c += 1 }
            }
            runs.append(.changed(old: (o + startOld)..<(o + r), new: (n + startNew)..<(n + c)))
        }
        return runs
    }

    private static func alignTable(_ old: [String], _ oldRange: Range<Int>, _ new: [String], _ newRange: Range<Int>) -> [Run] {
        let rows = oldRange.count, cols = newRange.count
        guard rows > 0 || cols > 0 else { return [] }
        let (o, n) = (oldRange.lowerBound, newRange.lowerBound)
        var table = [[Int]](repeating: [Int](repeating: 0, count: cols + 1), count: rows + 1)
        for r in stride(from: rows - 1, through: 0, by: -1) {
            for c in stride(from: cols - 1, through: 0, by: -1) {
                table[r][c] = old[o + r] == new[n + c] ? table[r + 1][c + 1] + 1 : max(table[r + 1][c], table[r][c + 1])
            }
        }
        var runs: [Run] = []
        var r = 0, c = 0
        while r < rows || c < cols {
            if r < rows, c < cols, old[o + r] == new[n + c] {
                runs.append(.same(old: o + r, new: n + c))
                r += 1
                c += 1
                continue
            }
            let (startOld, startNew) = (r, c)
            while r < rows || c < cols {
                if r < rows, c < cols, old[o + r] == new[n + c] { break }
                if c >= cols || (r < rows && table[r + 1][c] >= table[r][c + 1]) { r += 1 } else { c += 1 }
            }
            runs.append(.changed(old: (o + startOld)..<(o + r), new: (n + startNew)..<(n + c)))
        }
        return runs
    }

    /// A saved spelling and the spoken forms it replaces, as normalized word lists.
    struct KnownTerm: Equatable {
        var words: [String]
        var spoken: [[String]]
    }

    /// Lowercased letters and digits only, so "Guard)," and "guard" compare equal.
    static func normalizedWord(_ word: String) -> String {
        String(word.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func normalizedWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { normalizedWord(String($0)) }.filter { !$0.isEmpty }
    }

    /// The vocabulary's spellings with their saved heard forms, plus what the rescorer actually replaced this take.
    static func knownTerms(bias: VocabularyBias?, replacements: [VocabularyRescore.Replacement]) -> [KnownTerm] {
        var order: [[String]] = []
        var spoken: [[String]: [[String]]] = [:]
        func add(_ term: String, heard: [String]) {
            let words = normalizedWords(term)
            guard !words.isEmpty else { return }
            if spoken[words] == nil { order.append(words) }
            for form in heard {
                let formWords = normalizedWords(form)
                if !formWords.isEmpty, !(spoken[words] ?? []).contains(formWords) { spoken[words, default: []].append(formWords) }
            }
            if spoken[words] == nil { spoken[words] = [] }
        }
        for entry in bias?.entries ?? [] { add(entry.text, heard: entry.aliases) }
        for replacement in replacements { add(replacement.term, heard: [replacement.heard]) }
        return order.map { KnownTerm(words: $0, spoken: spoken[$0] ?? []) }
    }

    private static func isWordChar(_ character: Character?) -> Bool {
        character.map { $0.isLetter || $0.isNumber } ?? false
    }

    /// One piece of a changed span of rescored words: a saved term of one or more words, or a single other word.
    private struct Segment {
        var range: Range<Int>
        var term: KnownTerm?
    }

    /// Cuts the rescored words of a changed span into saved terms (longest first) and single leftover words.
    /// A term never spans a word that has punctuation after it, so a comma cannot end up inside a name.
    private static func segment(_ words: [String], range: Range<Int>, known: [KnownTerm]) -> [Segment] {
        let byLength = known.sorted { $0.words.count > $1.words.count }
        var segments: [Segment] = []
        var at = range.lowerBound
        while at < range.upperBound {
            let match = byLength.first { term in
                let end = at + term.words.count
                guard end <= range.upperBound else { return false }
                return (0..<term.words.count).allSatisfy { k in
                    normalizedWord(words[at + k]) == term.words[k]
                        && (k == term.words.count - 1 || isWordChar(words[at + k].last))
                }
            }
            let length = match?.words.count ?? 1
            segments.append(Segment(range: at..<(at + length), term: match))
            at += length
        }
        return segments
    }

    /// How many original words each segment replaced, or nil when that can't be settled. Terms are matched to the
    /// original words through their spoken forms; with no spoken form to go on, a span that is one segment, or has
    /// one original word per segment, is still unambiguous.
    private static func partition(_ segments: [Segment], over old: [String]) -> [Int]? {
        // Spans this large are never real speech; keep the original words rather than risk a slow search.
        guard segments.count <= 64, old.count <= 64 else { return nil }
        let total = old.count
        func lengths(_ index: Int, _ position: Int) -> [Int] {
            guard let term = segments[index].term else { return position + 1 <= total ? [1] : [] }
            return Set(term.spoken.map(\.count)).sorted().filter { length in
                position + length <= total
                    && term.spoken.contains { $0.count == length && Array(old[position..<(position + length)]) == $0 }
            }
        }
        // ways[i][p]: how many ways segments i... cover old[p...] exactly, saturating at 2 (none, one, many).
        var ways = [[Int]](repeating: [Int](repeating: 0, count: total + 1), count: segments.count + 1)
        ways[segments.count][total] = 1
        for index in stride(from: segments.count - 1, through: 0, by: -1) {
            for position in 0...total {
                var count = 0
                for length in lengths(index, position) { count = min(2, count + ways[index + 1][position + length]) }
                ways[index][position] = count
            }
        }
        var found: [[Int]] = []
        if ways[0][0] == 1 {
            var current: [Int] = []
            var position = 0
            for index in 0..<segments.count {
                guard let length = lengths(index, position).first(where: { ways[index + 1][position + $0] > 0 }) else { break }
                current.append(length)
                position += length
            }
            found = [current]
        } else if ways[0][0] > 1 {
            found = [[], []]
        }
        if found.count == 1 { return found[0] }
        if !found.isEmpty { return nil }
        if segments.count == 1 { return [old.count] }
        if segments.count == old.count { return [Int](repeating: 1, count: segments.count) }
        return nil
    }

    private static func coveringKnownTerms(_ runs: [Run], words: [String], known: [KnownTerm]) -> [Run] {
        guard !known.isEmpty else { return runs }
        let terms = segment(words, range: words.indices, known: known).filter { $0.term != nil && $0.range.count > 1 }
        guard !terms.isEmpty else { return runs }
        func ranges(_ run: Run) -> (old: Range<Int>, new: Range<Int>) {
            switch run {
            case let .same(old, new): return (old..<(old + 1), new..<(new + 1))
            case let .changed(old, new): return (old, new)
            }
        }
        var combined: [Run] = []
        var term = 0
        for run in runs {
            let current = ranges(run)
            let boundary = current.new.lowerBound
            while term < terms.count, terms[term].range.upperBound <= boundary { term += 1 }
            if term < terms.count, terms[term].range.lowerBound < boundary,
                boundary < terms[term].range.upperBound, let previous = combined.last
            {
                let start = ranges(previous)
                combined[combined.count - 1] = .changed(
                    old: start.old.lowerBound..<current.old.upperBound, new: start.new.lowerBound..<current.new.upperBound)
            } else {
                combined.append(run)
            }
        }
        return combined
    }

    /// The rescorer rebuilds its text from word timings and can drop the punctuation attached to a word it replaced
    /// ("next to fluid audio." came back as "FluidAudio"). Each changed span is cut into saved terms and the original
    /// words are matched to them; a term takes the opening punctuation of its first original word and the closing
    /// punctuation of its last, and punctuation on words inside it is dropped. A span that can't be matched
    /// unambiguously keeps its original words, so punctuation never lands inside a name.
    static func restoringPunctuation(original: String, boosted: String, known: [KnownTerm] = []) -> String {
        let old = original.split(whereSeparator: \.isWhitespace).map(String.init)
        let new = boosted.split(whereSeparator: \.isWhitespace).map(String.init)
        let oldNormalized = old.map(normalizedWord)
        var result: [String] = []
        for run in coveringKnownTerms(align(old, new), words: new, known: known) {
            switch run {
            case let .same(_, n):
                result.append(new[n])
            case let .changed(oldRange, newRange):
                guard !oldRange.isEmpty, !newRange.isEmpty else {
                    result.append(contentsOf: newRange.map { new[$0] })
                    continue
                }
                let segments = segment(new, range: newRange, known: known)
                guard let counts = partition(segments, over: Array(oldNormalized[oldRange])) else {
                    result.append(contentsOf: oldRange.map { old[$0] })
                    continue
                }
                var position = oldRange.lowerBound
                for (piece, count) in zip(segments, counts) {
                    var words = piece.range.map { new[$0] }
                    let first = old[position], last = old[position + count - 1]
                    position += count
                    let head = first.prefix { !$0.isLetter && !$0.isNumber }
                    if !head.isEmpty, isWordChar(words[0].first) {
                        words[0] = String(head) + words[0]
                    }
                    let tail = last.reversed().prefix { !$0.isLetter && !$0.isNumber }
                    if !tail.isEmpty, isWordChar(words[words.count - 1].last) {
                        words[words.count - 1] += String(tail.reversed())
                    }
                    result.append(contentsOf: words)
                }
            }
        }
        return result.joined(separator: " ")
    }

    /// Re-times `words` to `text` after a replacement. Words that survive keep their own times. A changed run
    /// takes the span of the words it replaced, shared evenly among its new words, with the lowest confidence
    /// of the originals. A run that replaces nothing (pure insertion) is placed zero-width after the word before it.
    static func realign(_ words: [WordTiming], to text: String) -> [WordTiming] {
        let new = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, !new.isEmpty else { return [] }
        var result: [WordTiming] = []
        for run in align(words.map(\.word), new) {
            switch run {
            case let .same(old, _):
                result.append(words[old])
            case let .changed(oldRange, newRange):
                guard !newRange.isEmpty else { continue }
                let replaced = Array(words[oldRange])
                guard let first = replaced.first, let last = replaced.last else {
                    let at = result.last?.end ?? 0
                    result.append(contentsOf: newRange.map { WordTiming(word: new[$0], start: at, end: at, confidence: 0) })
                    continue
                }
                let step = (last.end - first.start) / Double(newRange.count)
                let confidence = replaced.map(\.confidence).min() ?? first.confidence
                for (offset, index) in newRange.enumerated() {
                    result.append(
                        WordTiming(
                            word: new[index], start: first.start + step * Double(offset),
                            end: first.start + step * Double(offset + 1), confidence: confidence
                        ))
                }
            }
        }
        return result
    }
}

/// FluidAudio's boosting code logs terms and replacements below warning level, and its logger defaults to debug with
/// console mirroring. Editor code names must not reach any log, so the library's logger keeps warnings and up. The
/// warnings that do name a term are all raised while a session is built (a term that "produced no CTC tokens", a
/// term dropped by sanitizing), so `quietingWarnings` lifts the floor to errors just for that build. That leaves
/// "Vocabulary rescoring failed", which names no term, visible at take time.
enum DependencyLogging {
    static let minimumLevel = AppLogger.Level.warning
    static let buildLevel = AppLogger.Level.error

    private struct Quiet {
        var depth = 0
        var saved = AppLogger.Level.debug
    }
    private static let quiet = Mutex(Quiet())

    static func keepTermsOutOfLogs() {
        if AppLogger.minimumLevel < minimumLevel { AppLogger.minimumLevel = minimumLevel }
    }

    /// Runs `body` with FluidAudio's logger at errors only, then puts the level back. Overlapping calls share one
    /// saved level, restored when the last one finishes.
    static func quietingWarnings<T>(_ body: () async throws -> T) async rethrows -> T {
        quiet.withLock { state in
            if state.depth == 0 { state.saved = AppLogger.minimumLevel }
            state.depth += 1
            if AppLogger.minimumLevel < buildLevel { AppLogger.minimumLevel = buildLevel }
        }
        defer {
            quiet.withLock { state in
                state.depth -= 1
                if state.depth == 0 { AppLogger.minimumLevel = state.saved }
            }
        }
        return try await body()
    }
}
