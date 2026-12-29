import Foundation
import MouthtypeCore
import Observation

public enum EngineState: Equatable, Sendable {
    case loading
    case ready(engineID: String, loadSeconds: Double)
    case failed(message: String)

    public var statusText: String {
        switch self {
        case .loading:
            return "Loading model\u{2026}"
        case let .ready(engineID, _):
            let name = EngineCatalog.entries.first { $0.id == engineID }?.displayName ?? engineID
            return "\(name.components(separatedBy: " (")[0]) ready"
        case let .failed(message):
            return "The speech model didn't load: \(message)"
        }
    }
}

@MainActor
@Observable
public final class EngineHost {
    public static let defaultEngineID = "parakeet-tdt-v3"
    /// How long an engine that isn't selected stays loaded without a take using it.
    public static let defaultIdleUnloadDelay: Duration = .seconds(10 * 60)

    public private(set) var state: EngineState = .loading
    public private(set) var engine: (any Transcriber)?
    public private(set) var preparation: EnginePreparation = .loadingModel
    /// Bytes fetched so far, with a smoothed time remaining. Nil until a download reports.
    public private(set) var downloadProgress: ModelDownloadProgress?
    private var warmingUp = false
    /// The model is on disk (cached, or its download finished), so only compiling and loading are left.
    private var downloadSettled = false

    public var statusText: String {
        guard state == .loading else { return state.statusText }
        if warmingUp { return "Warming up speech model…" }
        switch preparation {
        case let .downloading(fraction):
            return "Downloading speech model: \(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
        case let .progress(progress):
            return "Downloading speech model: \(Int((progress.fraction * 100).rounded()))%"
        case .cached: return state.statusText
        case .compiling: return "Preparing downloaded speech model…"
        case .loadingModel: return state.statusText
        }
    }

    /// What the setup bar shows for the speech model.
    public var downloadStatus: ModelDownloadStatus {
        switch state {
        case .ready: .done
        case let .failed(message): .failed(message: message)
        case .loading:
            if downloadSettled { .done } else if let downloadProgress { .downloading(downloadProgress) } else { .preparing }
        }
    }

    @ObservationIgnored private var rateMeter = DownloadRateMeter()
    @ObservationIgnored private let uptime: () -> TimeInterval
    public private(set) var engineID: String
    // Keep prepared models for earlier takes whose captured language differs from the current setting.
    @ObservationIgnored private var prepared: [String: any Transcriber] = [:]
    @ObservationIgnored private var generation = 0
    /// Loads started by `prepareEngine`, so concurrent callers for one engine share a single load.
    @ObservationIgnored private var preparing: [String: Task<any Transcriber, Error>] = [:]
    @ObservationIgnored private let makeEngine: @Sendable (String) throws -> any Transcriber
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let idleUnloadDelay: Duration
    @ObservationIgnored private let idleSleep: @Sendable (Duration) async throws -> Void
    /// One countdown per prepared engine that isn't selected; a use restarts it.
    @ObservationIgnored private var idleTasks: [String: Task<Void, Never>] = [:]
    /// Engines released after sitting idle. A take that needs one loads it again from disk.
    @ObservationIgnored private var released: Set<String> = []

    public init(
        engineID: String = EngineHost.defaultEngineID,
        makeEngine: @escaping @Sendable (String) throws -> any Transcriber = { try EngineCatalog.make(id: $0) },
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        idleUnloadDelay: Duration = EngineHost.defaultIdleUnloadDelay,
        idleSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.idleSleep = idleSleep
        self.uptime = uptime
        self.engineID = engineID
        self.makeEngine = makeEngine
        self.idleUnloadDelay = idleUnloadDelay
    }

    func select(language: DictationLanguageRequest) {
        let selectedID = language.speechEngineID
        guard selectedID != engineID else { start(); return }
        generation += 1
        task?.cancel()
        task = nil
        let previousID = engineID
        engineID = selectedID
        engine = nil
        state = .loading
        idleTasks[selectedID]?.cancel()
        idleTasks[selectedID] = nil
        if prepared[previousID] != nil { scheduleIdleRelease(of: previousID) }
        start()
    }

    func preparedEngine(for language: DictationLanguageRequest) -> (any Transcriber)? {
        let id = prepared[language.speechEngineID] != nil ? language.speechEngineID : WhisperEngine.turboID
        guard let found = prepared[id] else { return nil }
        noteUse(of: id)
        return found
    }

    /// Whether the engine a take in `language` reads with is loaded now. One released after sitting idle isn't, even when
    /// the Whisper engine that could stand in for it is, because `transcriber(for:)` loads the take's own engine again.
    func hasLoadedEngine(for language: DictationLanguageRequest) -> Bool {
        readingEngineID(for: language) != nil
    }

    /// The loaded engine a take in `language` would be read by right now: its own, or the Whisper engine standing in for
    /// it. Nil when neither is loaded.
    func readingEngineID(for language: DictationLanguageRequest) -> String? {
        let id = language.speechEngineID
        if prepared[id] != nil { return id }
        return !released.contains(id) && prepared[WhisperEngine.turboID] != nil ? WhisperEngine.turboID : nil
    }

    /// Whether the selection is still loading engine `id`, the one a take reads with.
    func isSelecting(_ id: String) -> Bool {
        state == .loading && engineID == id
    }

    /// The engine a take in `language` reads with. One released after sitting idle is loaded again from disk, so a take
    /// recorded on it still gets its own engine. `reloaded` says that happened, so the caller can reapply what a fresh
    /// instance doesn't have.
    func transcriber(for language: DictationLanguageRequest) async throws -> (engine: any Transcriber, reloaded: Bool) {
        let id = language.speechEngineID
        if released.contains(id), prepared[id] == nil {
            return (try await prepareEngine(for: language), true)
        }
        guard let found = preparedEngine(for: language) else { throw EngineError.notPrepared(id: id) }
        return (found, false)
    }

    // MARK: Idle release

    private func noteUse(of id: String) {
        guard id != engineID, idleTasks[id] != nil else { return }
        scheduleIdleRelease(of: id)
    }

    /// Starts (or restarts) the countdown after which a prepared engine that isn't selected is dropped.
    private func scheduleIdleRelease(of id: String) {
        idleTasks[id]?.cancel()
        idleTasks[id] = Task { [weak self, idleUnloadDelay, idleSleep] in
            try? await idleSleep(idleUnloadDelay)
            guard !Task.isCancelled else { return }
            self?.releaseIdle(id)
        }
    }

    private func releaseIdle(_ id: String) {
        idleTasks[id] = nil
        // The selection may have come back to it, or a load of it may be under way.
        guard id != engineID, preparing[id] == nil, prepared[id] != nil else { return }
        prepared[id] = nil
        released.insert(id)
        Log.engine.info("engine \(id, privacy: .public) released after sitting idle")
    }

    private func store(_ transcriber: any Transcriber, as id: String) {
        prepared[id] = transcriber
        released.remove(id)
        if id != engineID { scheduleIdleRelease(of: id) }
    }

    /// The engine a take in `language` needs, loaded now if this session hasn't prepared it. Only the cache changes:
    /// `engine`, `state`, the selection and its generation stay as they are, so a take recorded on the other engine can
    /// be read without moving live dictation. Callers that must never start a download don't call this.
    func prepareEngine(for language: DictationLanguageRequest) async throws -> any Transcriber {
        let id = language.speechEngineID
        if let cached = prepared[id] {
            noteUse(of: id)
            return cached
        }
        if let running = preparing[id] { return try await running.value }
        // The selection is already loading this engine: join it instead of starting a second instance.
        if id == engineID, state == .loading, let selecting = task {
            await selecting.value
            if let cached = prepared[id] {
                noteUse(of: id)
                return cached
            }
            if let running = preparing[id] { return try await running.value }
        }
        let make = makeEngine
        let load = Task { @MainActor () throws -> any Transcriber in
            defer { preparing[id] = nil }
            Log.engine.info("engine \(id, privacy: .public) loading for a saved take")
            let transcriber = try make(id)
            try await transcriber.prepare()
            _ = try await transcriber.transcribe(samples: [Float](repeating: 0, count: 16_000))
            // A selection that loaded the same engine meanwhile already filled the cache; keep one instance.
            if let existing = prepared[id] { return existing }
            store(transcriber, as: id)
            Log.engine.info("engine \(id, privacy: .public) prepared for a saved take")
            return transcriber
        }
        preparing[id] = load
        return try await load.value
    }

    var preparedEngines: [any Transcriber] { Array(prepared.values) }

    public func start() {
        guard task == nil else { return }
        if case .ready = state { return }
        state = .loading
        let id = generation
        task = Task {
            guard id == generation, !Task.isCancelled else { return }
            await load()
            if id == generation { task = nil }
        }
    }

    func load() async {
        let engineID = self.engineID
        let loadGeneration = generation
        state = .loading
        preparation = .loadingModel
        downloadProgress = nil
        downloadSettled = false
        rateMeter.reset()
        warmingUp = false
        if let cached = prepared[engineID] {
            engine = cached
            downloadSettled = true
            state = .ready(engineID: engineID, loadSeconds: 0)
            return
        }
        if let running = preparing[engineID] {
            // A recovery is already loading this engine; share it instead of starting a second load.
            do {
                let shared = try await running.value
                try Task.checkCancellation()
                guard loadGeneration == generation else { return }
                downloadSettled = true
                engine = shared
                state = .ready(engineID: engineID, loadSeconds: 0)
            } catch {
                guard loadGeneration == generation, !Task.isCancelled else { return }
                state = .failed(message: error.localizedDescription)
                Log.engine.error("engine \(engineID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        Log.engine.info("engine \(engineID, privacy: .public) loading")
        let clock = ContinuousClock()
        do {
            let transcriber = try makeEngine(engineID)
            let loadStart = clock.now
            if let reporting = transcriber as? any PreparationReporting {
                try await reporting.prepare { [weak self] stage in await self?.report(stage, generation: loadGeneration) }
            } else {
                try await transcriber.prepare()
            }
            try Task.checkCancellation()
            guard loadGeneration == generation else { return }
            let loadSeconds = (clock.now - loadStart).seconds
            Log.engine.info("engine \(engineID, privacy: .public) prepared in \(loadSeconds, format: .fixed(precision: 2))s")

            let warmStart = clock.now
            warmingUp = true
            _ = try await transcriber.transcribe(samples: [Float](repeating: 0, count: 16_000))
            let warmSeconds = (clock.now - warmStart).seconds
            Log.engine.info("engine \(engineID, privacy: .public) warm-up in \(warmSeconds, format: .fixed(precision: 2))s")

            try Task.checkCancellation()
            guard loadGeneration == generation else { return }
            store(transcriber, as: engineID)
            engine = transcriber
            state = .ready(engineID: engineID, loadSeconds: loadSeconds)
            Log.engine.info("engine \(engineID, privacy: .public) ready, load \(loadSeconds, format: .fixed(precision: 2))s")
        } catch {
            guard loadGeneration == generation, !Task.isCancelled else { return }
            state = .failed(message: error.localizedDescription)
            Log.engine.error("engine \(engineID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func report(_ stage: EnginePreparation, generation loadGeneration: Int) {
        guard loadGeneration == generation, state == .loading, !warmingUp else { return }
        switch stage {
        case let .progress(progress):
            record(progress)
        case let .downloading(fraction):
            record(ModelDownloadProgress(fraction: fraction))
        case .cached, .compiling, .loadingModel:
            downloadSettled = true
            preparation = stage
        }
    }

    /// Reports are delivered from unordered tasks, so one that arrives behind a later one is dropped rather than moving the bar back.
    private func record(_ progress: ModelDownloadProgress) {
        guard !downloadSettled, progress.fraction >= (downloadProgress?.fraction ?? 0) else { return }
        rateMeter.record(fraction: progress.fraction, at: uptime())
        var update = progress
        update.secondsRemaining = rateMeter.secondsRemaining
        downloadProgress = update
        preparation = .progress(update)
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
