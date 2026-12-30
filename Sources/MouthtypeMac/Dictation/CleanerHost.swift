import Foundation
import MouthtypeCore
import Observation

/// What the host needs from the local model. `MLXCleaner` is the real one; tests use a fake.
protocol SmartModel: TextCleaner {
    var isDownloaded: Bool { get }
    var revision: String? { get }
    var downloadSizeMB: Int { get }
    func download(progress: @escaping @Sendable (Double) -> Void) async throws
    func downloadReporting(report: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws
    func load() async throws
    func unload() async
    /// Deletes what a cancelled download left on disk.
    func discardPartialDownload()
}

extension SmartModel {
    func discardPartialDownload() {}
}

extension MLXCleaner: SmartModel {
    nonisolated var downloadSizeMB: Int { spec.downloadSizeMB }
}

extension SmartModel {
    /// A model that reports only a fraction still gets a bar, sized from the catalog.
    func downloadReporting(report: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        let known = Int64(downloadSizeMB) * 1_000_000
        try await download(progress: { report(ModelDownloadProgress(fraction: $0, knownTotalBytes: known)) })
    }
}

/// What the dictation pipeline asks of the model pass, so tests can stand in for the host.
protocol SmartCleaning: Sendable {
    /// The model once it can generate, waiting up to `limit` for a load in progress. Nil when it can't be used.
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo?
    /// The model that cleans at `level` when it is on disk, loaded or not. Never loads it or waits for it.
    func installedCleaner(for level: CleanupLevel) async -> SmartCleanerInfo?
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult
    /// A recording began: load the model now so the first cleanup doesn't wait for it.
    func recordingStarted()
    /// The same, for a take whose rules resolve to `level` rather than the global one. The model stays demanded until
    /// `releasePrewarm(for:)`, and a second call for the same take replaces the level.
    func recordingStarted(level: CleanupLevel, take: String)
    /// The take's cleanup finished, or the take was cancelled, discarded or failed. Safe to call more than once.
    func releasePrewarm(for take: String)
    func runReady(_ request: SmartCleanupRequest, waitingUpTo limit: Duration) async -> ReadyCleanup?
}

struct ReadyCleanup: Sendable {
    var model: SmartCleanerInfo
    var result: SmartCleanupResult
}

extension SmartCleaning {
    func recordingStarted(level: CleanupLevel, take: String) { recordingStarted() }
    func releasePrewarm(for take: String) {}
    func installedCleaner(for level: CleanupLevel) async -> SmartCleanerInfo? { nil }

    func runReady(_ request: SmartCleanupRequest, waitingUpTo limit: Duration) async -> ReadyCleanup? {
        guard let model = await readiness(waitingUpTo: limit) else { return nil }
        return ReadyCleanup(model: model, result: await run(request))
    }
}

@MainActor
protocol CleanupModelManaging: SmartCleaning {
    var state: CleanerState { get }
    var modelName: String { get }
    var downloadSizeMB: Int { get }
    var downloadTarget: any CleanupModelManaging { get }
    func startDownload()
    func cancelDownload()
}

extension CleanupModelManaging {
    var downloadTarget: any CleanupModelManaging { self }
}

extension UserDefaults {
    /// The stored cleanup level, exposed so changes made outside the app can be observed.
    @objc dynamic var cleanupLevel: String? { string(forKey: CleanupSettings.Key.level) }
}

enum CleanerState: Equatable, Sendable {
    /// Not on disk. Nothing is fetched until the user asks.
    case absent
    case downloading(fraction: Double)
    case loading
    /// On disk, not in memory: the level doesn't need it, or memory pressure unloaded it.
    case unloaded
    case ready(loadSeconds: Double)
    case failed(message: String)
}

/// Owns the local cleanup model like `EngineHost` owns the speech engine: download on request, load when the level
/// needs it, warm it, drop it when the level doesn't or memory is short. State is published for the menu.
@MainActor
@Observable
final class CleanerHost: CleanupModelManaging {
    /// How long the model stays in memory with no cleanup use before its GPU memory is handed back.
    static let defaultIdleUnloadDelay: Duration = .seconds(10 * 60)
    /// How long a take waits for the model while it reloads after an unload, whatever its own budget is. The reload
    /// starts at key-down, so this is what is left of it at key-up.
    static let defaultReloadWait: Duration = .seconds(2)

    private(set) var state: CleanerState
    /// Bytes fetched so far while `state` is downloading, with a smoothed time remaining.
    private(set) var downloadProgress: ModelDownloadProgress?

    nonisolated let smart: SmartCleanup
    @ObservationIgnored private let model: any SmartModel
    @ObservationIgnored private let level: @MainActor () -> CleanupLevel
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var unloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var pressure: (any DispatchSourceMemoryPressure)?
    @ObservationIgnored private var defaultsObserver: NSKeyValueObservation?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var activeUses = 0
    /// The call for a meeting's notes that is generating, which anything else wanting the model cancels.
    @ObservationIgnored private var notesCall: Task<String, Error>?
    /// Why `notesCall` was cancelled: something else wanted the model, or it ran out of time.
    @ObservationIgnored private var notesGaveWay = false
    @ObservationIgnored private var notesTimedOut = false
    /// Something outside this host that meeting notes wait behind.
    @ObservationIgnored var notesMustWait: @MainActor () -> Bool = { false }
    /// Something wants the model left in memory without asking for it to be loaded.
    @ObservationIgnored var keepsModel: @MainActor () -> Bool = { false }
    @ObservationIgnored private let idleUnloadDelay: Duration
    @ObservationIgnored private let reloadWait: Duration
    /// The model was unloaded and hasn't finished loading again, so a take that needs it is waiting on a reload.
    @ObservationIgnored private var reloadingAfterUnload = false
    @ObservationIgnored private var loadWaiters: [UUID: LoadWaiter] = [:]
    @ObservationIgnored private var rateMeter = DownloadRateMeter()
    @ObservationIgnored private let uptime: () -> TimeInterval

    private struct LoadWaiter {
        let continuation: CheckedContinuation<Void, Never>
        let timeout: Task<Void, Never>
    }

    init(
        model: any SmartModel, level: @escaping @MainActor () -> CleanupLevel,
        budget: (@Sendable (Int) -> Duration)? = nil, languageDetector: (any LanguageDetector)? = NLLanguageDetector(),
        idleUnloadDelay: Duration = CleanerHost.defaultIdleUnloadDelay,
        reloadWait: Duration = CleanerHost.defaultReloadWait,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.uptime = uptime
        self.idleUnloadDelay = idleUnloadDelay
        self.reloadWait = reloadWait
        self.model = model
        self.level = level
        smart = SmartCleanup(cleaner: model, budget: budget, languageDetector: languageDetector)
        state = model.isDownloaded ? .unloaded : .absent
    }

    var modelName: String {
        switch model.id {
        case "superwhisper-s1-mini": "S1-mini by Superwhisper"
        case CleanerCatalog.smartCleanupID: CleanerCatalog.smartCleanupName
        default: model.displayName
        }
    }
    var downloadSizeMB: Int { model.downloadSizeMB }
    var isModelDownloaded: Bool { model.isDownloaded }

    /// What a download row shows. Nothing is fetched until the user asks, so a model not on disk is available, not pending.
    var downloadStatus: ModelDownloadStatus {
        switch state {
        case .absent: .available
        case let .downloading(fraction):
            .downloading(downloadProgress ?? ModelDownloadProgress(fraction: fraction, knownTotalBytes: Int64(model.downloadSizeMB) * 1_000_000))
        case .loading, .unloaded, .ready: .done
        case let .failed(message): .failed(message: message)
        }
    }

    /// Watches for memory pressure and loads the model if the level wants it and it is on disk.
    func start() {
        if pressure == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in self?.unloadForMemoryPressure() }
            }
            source.resume()
            pressure = source
        }
        if defaultsObserver == nil {
            // The level can change from the menu or from outside (`defaults write`); either way the model follows.
            defaultsObserver = UserDefaults.standard.observe(\.cleanupLevel, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.levelChanged() }
            }
        }
        levelChanged()
    }

    /// The level changed: load for light and medium, give the memory back for off and basic.
    func levelChanged() {
        if level().needsModel {
            if case .failed = state { state = model.isDownloaded ? .unloaded : .absent }
            ensureLoaded()
            // Selection routes a take's key-down and its cleanup here, so asking for the model counts as use.
            if case .ready = state { scheduleIdleUnload() }
        } else if !keepsModel() {
            unload(reason: "level \(level().rawValue)")
        }
    }

    /// Demand for this model dropped. Unloads it if the level no longer wants it; never loads.
    func demandDropped() {
        if !level().needsModel, !keepsModel() { unload(reason: "prewarm released") }
    }

    func ensureLoaded() {
        guard state == .unloaded, loadTask == nil else { return }
        guard model.isDownloaded else {
            state = .absent
            return
        }
        state = .loading
        let unloading = unloadTask
        loadTask = Task { [model] in
            await unloading?.value
            let clock = ContinuousClock()
            let start = clock.now
            do {
                try await model.load()
                let loadSeconds = (clock.now - start).seconds
                let warmStart = clock.now
                _ = try? await model.clean(Self.warmUpTranscript, context: CleanupContext())
                Log.cleaner.info(
                    "model \(model.id, privacy: .public) loaded in \(loadSeconds, format: .fixed(precision: 2))s, warm-up \((clock.now - warmStart).seconds, format: .fixed(precision: 3))s")
                await smart.resumeAfterModelLoad()
                finishLoad(.ready(loadSeconds: loadSeconds))
            } catch {
                Log.cleaner.error("model \(model.id, privacy: .public) failed to load: \(error.localizedDescription, privacy: .public)")
                finishLoad(.failed(message: error.localizedDescription))
            }
        }
    }

    /// Shaped like a real take, so the warm-up builds the shared prompt prefix and compiles the same kernels.
    private static let warmUpTranscript = "um so I was thinking we could move the meeting to three thirty, no wait, four, and send the notes to Sam after"

    private func finishLoad(_ result: CleanerState) {
        loadTask = nil
        state = result
        reloadingAfterUnload = false
        if case .ready = result { scheduleIdleUnload() }
        resumeLoadWaiters()
        // The level may have dropped to basic or off while it loaded.
        if case .ready = result, !level().needsModel, !keepsModel() { unload(reason: "level \(level().rawValue)") }
    }

    func unloadForMemoryPressure() {
        guard case .ready = state else { return }
        unload(reason: "memory pressure")
    }

    private func unload(reason: String) {
        guard case .ready = state else { return }
        state = .unloaded
        reloadingAfterUnload = true
        idleTask?.cancel()
        idleTask = nil
        unloadTask = Task { [model, smart] in
            await smart.pauseForModelUnload()
            await model.unload()
            unloadTask = nil
        }
        Log.cleaner.info("model unloaded: \(reason, privacy: .public)")
    }

    // MARK: Idle unload

    /// Restarts the idle countdown. Called when the model becomes ready and on every use of it.
    private func scheduleIdleUnload() {
        idleTask?.cancel()
        guard case .ready = state else { idleTask = nil; return }
        idleTask = Task { [weak self, idleUnloadDelay] in
            try? await Task.sleep(for: idleUnloadDelay)
            guard !Task.isCancelled else { return }
            self?.idleExpired()
        }
    }

    private func idleExpired() {
        idleTask = nil
        guard case .ready = state else { return }
        // A generation in flight is use. Its end restarts the countdown.
        guard activeUses == 0 else { return }
        // Notes still waiting their turn aren't a use. The countdown goes on, so the model leaves once nothing keeps it.
        guard !keepsModel() else { return scheduleIdleUnload() }
        unload(reason: "idle \(idleUnloadDelay)")
    }

    fileprivate func beginUse() {
        giveWay()
        countUse()
    }

    private func countUse() {
        activeUses += 1
        idleTask?.cancel()
        idleTask = nil
    }

    fileprivate func endUse() {
        activeUses = max(0, activeUses - 1)
        if activeUses == 0 { scheduleIdleUnload() }
    }

    /// A recording that will need this model is in progress. Counts as use, so a take longer than the idle delay
    /// can't have the model unloaded before its cleanup runs. Every call is paired with `endRecordingHold()`.
    func beginRecordingHold() { beginUse() }

    /// The take ended, cleaned up or was cancelled. The last release restarts the idle countdown.
    func endRecordingHold() { endUse() }

    // MARK: Meeting notes

    /// Stops the notes call that is generating, if one is, to be run again once the model is free.
    func giveWay() {
        guard let notesCall else { return }
        notesGaveWay = true
        notesCall.cancel()
    }

    /// One call for a meeting's notes, through `SmartCleanup` like a voice edit. Nobody is waiting at the keyboard for it, so
    /// unlike the others it gives way: it starts only when the model is free, and a use that begins while it generates
    /// cancels it, to be run again afterwards. Its time limit covers generating, not waiting.
    func generate(_ prompt: MeetingNotesPrompt) async throws -> String {
        while true {
            try await waitForNotesTurn()
            guard await loadedForNotes() else {
                try Task.checkCancellation()
                throw MeetingNotesError.modelUnavailable
            }
            // Something may have taken the model while it loaded.
            if notesBlocked { continue }
            let call = Task { [smart] in try await smart.meetingNotes(prompt) }
            notesCall = call
            notesGaveWay = false
            notesTimedOut = false
            countUse()
            let timer = Task { [weak self] in
                try await Task.sleep(for: prompt.timeLimit)
                self?.notesTimedOut = true
                call.cancel()
            }
            let result = await withTaskCancellationHandler {
                await call.result
            } onCancel: {
                call.cancel()
            }
            timer.cancel()
            notesCall = nil
            endUse()
            try Task.checkCancellation()
            if case let .success(output) = result { return output }
            if notesTimedOut { throw MeetingNotesError.timedOut }
            if !notesGaveWay { return try result.get() }
        }
    }

    private var notesBlocked: Bool { notesCall != nil || activeUses > 0 || notesMustWait() }

    private func waitForNotesTurn() async throws {
        while notesBlocked { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
    }

    /// Loads the model, only now that nothing the notes wait behind is running, and waits out the whole load. A take's short
    /// wait for a reload would fail notes that can simply wait.
    private func loadedForNotes() async -> Bool {
        let deadline = ContinuousClock.now + VoiceEditEngine.defaultReadinessWait
        // A load that failed earlier gets another go.
        if case .failed = state { state = model.isDownloaded ? .unloaded : .absent }
        ensureLoaded()
        while state == .loading, ContinuousClock.now < deadline, !Task.isCancelled { await waitForLoad(until: deadline) }
        if case .ready = state { return true }
        return false
    }

    // MARK: Download

    /// Fetches the model from Hugging Face. Runs only when the user asks; a stopped download resumes.
    func startDownload() {
        guard state == .absent || { if case .failed = state { return true } else { return false } }(), downloadTask == nil else { return }
        state = .downloading(fraction: 0)
        rateMeter.reset()
        downloadProgress = ModelDownloadProgress(fraction: 0, knownTotalBytes: Int64(model.downloadSizeMB) * 1_000_000)
        downloadTask = Task { [model] in
            do {
                try await model.downloadReporting(report: { progress in
                    Task { @MainActor in self.receive(progress) }
                })
                downloadTask = nil
                downloadProgress = nil
                state = .unloaded
                Log.cleaner.info("model \(model.id, privacy: .public) downloaded")
                levelChanged()
            } catch let error where error is CancellationError || Task.isCancelled {
                // The Hub client stops a transfer by cancelling its URLSession task, so a cancel arrives as
                // URLError.cancelled and not CancellationError. Only `cancelDownload()` cancels this task, which makes
                // its flag the record of what the user asked for. A URLError.cancelled without it is a real failure.
                model.discardPartialDownload()
                downloadTask = nil
                downloadProgress = nil
                state = model.isDownloaded ? .unloaded : .absent
            } catch {
                downloadTask = nil
                downloadProgress = nil
                Log.cleaner.error("model download failed: \(error.localizedDescription, privacy: .public)")
                state = .failed(message: error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// Reports hop to the main actor as separate tasks, so one that lands behind a later one is dropped rather than moving the bar back.
    private func receive(_ progress: ModelDownloadProgress) {
        guard case let .downloading(current) = state, progress.fraction >= current else { return }
        rateMeter.record(fraction: progress.fraction, at: uptime())
        var update = progress
        update.secondsRemaining = rateMeter.secondsRemaining
        downloadProgress = update
        state = .downloading(fraction: min(max(progress.fraction, 0), 1))
    }

    // MARK: SmartCleaning

    func installedCleaner(for level: CleanupLevel) async -> SmartCleanerInfo? {
        switch state {
        case .unloaded, .loading, .ready: SmartCleanerInfo(id: model.id, revision: model.revision)
        default: nil
        }
    }

    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? {
        var deadline = ContinuousClock.now + limit
        if state == .unloaded { ensureLoaded() }
        // A reload after an unload gets its own wait, not the caller's budget: long enough that the first take after a
        // break isn't handed Basic cleanup, short enough that a long take doesn't sit on it. A first load at launch keeps the caller's limit.
        if reloadingAfterUnload, state == .loading { deadline = ContinuousClock.now + reloadWait }
        while !Task.isCancelled {
            switch state {
            case .ready:
                return SmartCleanerInfo(id: model.id, revision: model.revision)
            case .loading:
                guard ContinuousClock.now < deadline else { return nil }
                await waitForLoad(until: deadline)
            default:
                return nil
            }
        }
        return nil
    }

    /// Suspends until the load in progress finishes, the deadline passes or the caller is cancelled.
    private func waitForLoad(until deadline: ContinuousClock.Instant) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled else { return continuation.resume() }
                let timeout = Task { [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    self?.resumeLoadWaiter(id)
                }
                loadWaiters[id] = LoadWaiter(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeLoadWaiter(id) }
        }
    }

    private func resumeLoadWaiter(_ id: UUID) {
        guard let waiter = loadWaiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume()
    }

    private func resumeLoadWaiters() {
        for id in Array(loadWaiters.keys) { resumeLoadWaiter(id) }
    }

    /// MainActor-isolated so a caller already on the main actor takes its use count before its first suspension.
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult {
        beginUse()
        let result = await smart.run(request)
        endUse()
        return result
    }

    /// Runs one explicit selected-text transform once the model is ready.
    func transform(_ kind: TextTransform, text: String, waitingUpTo limit: Duration) async throws -> String {
        let ready = await readiness(waitingUpTo: limit)
        try Task.checkCancellation()
        guard ready != nil else {
            throw CleanerError.unavailable(reason: "\(modelName) isn't loaded yet. Try again in a moment.")
        }
        // Through SmartCleanup so unload, dictation cleanup and a re-requested transform all wait for this generation.
        beginUse()
        defer { endUse() }
        return try await smart.transform(kind, text: text)
    }

    nonisolated func recordingStarted() {
        Task { @MainActor in
            guard self.level().needsModel else { return }
            self.ensureLoaded()
            // A key-down is use: don't unload under a take that is about to need the model.
            if case .ready = self.state { self.scheduleIdleUnload() }
        }
    }
}

extension CleanerHost: VoiceEditModel {
    nonisolated func isAvailable(waitingUpTo limit: Duration) async -> Bool {
        await readiness(waitingUpTo: limit) != nil
    }

    /// Through `SmartCleanup`, so a voice edit waits for dictation cleanup and holds the model like a transform does.
    nonisolated func generate(_ prompt: VoiceEditPrompt) async throws -> String {
        await beginUse()
        do {
            let output = try await smart.voiceEdit(prompt)
            await endUse()
            return output
        } catch {
            await endUse()
            throw error
        }
    }
}
