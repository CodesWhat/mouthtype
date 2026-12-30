import Foundation
import MouthtypeCore
import Observation

@MainActor
@Observable
private final class CleanupDemand {
    var fastRequests = 0
    var thoroughRequests = 0
    /// Meetings having notes made. They keep Thorough once it is loaded but don't load it: the notes do that when their turn comes.
    var noteRequests = 0
    let level: @MainActor () -> CleanupLevel

    init(level: @escaping @MainActor () -> CleanupLevel) { self.level = level }

    func wanted(_ candidate: CleanupLevel) -> CleanupLevel {
        let pending = candidate == .light ? fastRequests : thoroughRequests
        return level() == candidate || pending > 0 ? candidate : .basic
    }
}

@MainActor
final class CleanupSelection: CleanupModelManaging, CleanupModelListing {
    private let fast: CleanerHost
    private let thorough: CleanerHost
    private let demand: CleanupDemand
    /// The level each take is holding a model for, from its recording start until its cleanup ends.
    private var holds: [String: CleanupLevel] = [:]
    fileprivate var thoroughHolds = 0

    init(
        fast: any SmartModel, thorough: any SmartModel, level: @escaping @MainActor () -> CleanupLevel,
        budget: (@Sendable (Int) -> Duration)? = nil,
        idleUnloadDelay: Duration = CleanerHost.defaultIdleUnloadDelay
    ) {
        let demand = CleanupDemand(level: level)
        self.demand = demand
        self.fast = CleanerHost(model: fast, level: { demand.wanted(.light) }, budget: budget, idleUnloadDelay: idleUnloadDelay)
        self.thorough = CleanerHost(model: thorough, level: { demand.wanted(.medium) }, budget: budget, idleUnloadDelay: idleUnloadDelay)
        // A take on either model shares the GPU with Thorough, so meeting notes wait until no take holds one.
        self.thorough.notesMustWait = { [weak self] in self?.holds.isEmpty == false }
        self.thorough.keepsModel = { demand.noteRequests > 0 }
    }

    private func host(for level: CleanupLevel) -> CleanerHost { level == .medium ? thorough : fast }
    private var selected: CleanerHost { host(for: demand.level()) }
    var state: CleanerState {
        let fastState = fast.state
        let thoroughState = thorough.state
        return demand.level() == .medium ? thoroughState : fastState
    }
    var modelName: String { selected.modelName }
    var downloadSizeMB: Int { selected.downloadSizeMB }
    var downloadTarget: any CleanupModelManaging { selected }

    func cleanupModels() -> [CleanupModelStatus] {
        [CleanupLevel.light, .medium].map { level in
            let host = host(for: level)
            return CleanupModelStatus(
                level: level, name: host.modelName, sizeMB: host.downloadSizeMB,
                status: host.downloadStatus, selected: demand.level() == level)
        }
    }

    func downloadCleanupModel(_ level: CleanupLevel) { host(for: level).startDownload() }
    func cancelCleanupDownload(_ level: CleanupLevel) { host(for: level).cancelDownload() }

    func unloadThoroughForMemoryPressure() { thorough.unloadForMemoryPressure() }
    func start() { fast.start(); thorough.start() }
    func levelChanged() { fast.levelChanged(); thorough.levelChanged() }
    func startDownload() { selected.startDownload() }
    func cancelDownload() { selected.cancelDownload() }
    nonisolated func recordingStarted() { Task { @MainActor in self.selected.recordingStarted() } }

    /// A rule can ask for a model level while the global one is Off or Basic. Hold demand for that model for the
    /// take, from recording start until `releasePrewarm(for:)`, or the host unloads it the moment its load finishes.
    /// A second call for the same take (the website rule resolving) replaces its hold rather than adding one.
    nonisolated func recordingStarted(level: CleanupLevel, take: String) {
        Task { @MainActor in
            let previous = self.holds.removeValue(forKey: take)
            if let previous {
                self.adjust(previous, by: -1)
                self.host(for: previous).endRecordingHold()
            }
            guard level.needsModel else {
                if let previous, previous != level { self.host(for: previous).demandDropped() }
                self.selected.recordingStarted()
                return
            }
            self.holds[take] = level
            self.thorough.giveWay()
            self.adjust(level, by: 1)
            self.host(for: level).beginRecordingHold()
            self.host(for: level).levelChanged()
            if let previous, previous != level { self.host(for: previous).demandDropped() }
        }
    }

    /// The take's cleanup finished or the take ended another way. Drops its demand and unloads the model only when
    /// nothing else wants it; it never loads one, so a model memory pressure unloaded stays unloaded.
    nonisolated func releasePrewarm(for take: String) {
        Task { @MainActor in
            guard let level = self.holds.removeValue(forKey: take) else { return }
            self.adjust(level, by: -1)
            self.host(for: level).endRecordingHold()
            self.host(for: level).demandDropped()
        }
    }

    private func adjust(_ level: CleanupLevel, by delta: Int) {
        if level == .light { demand.fastRequests += delta } else { demand.thoroughRequests += delta }
    }

    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? {
        await selected.readiness(waitingUpTo: limit)
    }
    func installedCleaner(for level: CleanupLevel) async -> SmartCleanerInfo? {
        await host(for: level).installedCleaner(for: level)
    }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult {
        await host(for: request.level).run(request)
    }

    func runReady(_ request: SmartCleanupRequest, waitingUpTo limit: Duration) async -> ReadyCleanup? {
        guard request.level.needsModel else { return nil }
        let host = host(for: request.level)
        if request.level == .light { demand.fastRequests += 1 } else { demand.thoroughRequests += 1 }
        defer {
            if request.level == .light { demand.fastRequests -= 1 } else { demand.thoroughRequests -= 1 }
            levelChanged()
        }
        host.levelChanged()
        return await host.runReady(request, waitingUpTo: limit)
    }
}

/// Explicit selected-text transforms run on the Thorough model. S1-mini only normalizes transcripts.
extension CleanupSelection: SelectionTransforming {
    var transformModelStatus: TransformModelStatus { TransformModelStatus(state: thorough.state, modelName: thorough.modelName) }
    var transformUnavailableReason: String? { transformModelStatus.unavailableReason }

    func transform(_ transform: TextTransform, text: String) async throws -> String {
        if let reason = transformUnavailableReason { throw CleanerError.unavailable(reason: reason) }
        demand.thoroughRequests += 1
        defer {
            demand.thoroughRequests -= 1
            levelChanged()
        }
        thorough.levelChanged()
        return try await thorough.transform(transform, text: text, waitingUpTo: .seconds(60))
    }

    /// A custom transform is a voice edit whose instruction was typed and saved: the same prompt, engine and guard, so the
    /// selection stays data and the model's reply is judged before it can become a preview. A refusal reaches the panel as
    /// the reason it can show, since the panel has no preview to fall back to.
    func transform(custom: CustomTransform, text: String) async throws -> String {
        if let reason = transformUnavailableReason { throw CleanerError.unavailable(reason: reason) }
        switch await run(custom.request(for: text)) {
        case let .preview(replacement, _): return replacement
        case let .refused(refusal): throw CleanerError.unavailable(reason: VoiceEditEnd.message(for: refusal))
        case .cancelled: throw CancellationError()
        case .timedOut: throw CleanerError.unavailable(reason: VoiceEditEnd.timedOut.message)
        case .modelUnavailable: throw CleanerError.unavailable(reason: VoiceEditEnd.modelUnavailable.message)
        case .modelFailed: throw CleanerError.failed(VoiceEditEnd.modelFailed.message)
        }
    }
}

/// Explicit voice edits run on the Thorough model, like the transforms.
extension CleanupSelection: VoiceEditing {
    func holdModel() {
        thoroughHolds += 1
        demand.thoroughRequests += 1
        thorough.levelChanged()
    }

    func releaseModel() {
        guard thoroughHolds > 0 else { return }
        thoroughHolds -= 1
        demand.thoroughRequests -= 1
        levelChanged()
    }

    func run(_ request: VoiceEditRequest) async -> VoiceEditResult {
        demand.thoroughRequests += 1
        defer {
            demand.thoroughRequests -= 1
            levelChanged()
        }
        thorough.levelChanged()
        return await VoiceEditEngine(model: thorough).run(request)
    }
}

/// A meeting's notes are made on the Thorough model too, and give way to everything else it does.
extension CleanupSelection: MeetingNotesModel {
    var notesModelName: String { thorough.modelName }
    var notesModelSizeMB: Int { thorough.downloadSizeMB }

    var notesModelStatus: NotesModelStatus {
        let state = thorough.state
        if case let .downloading(fraction) = state { return .downloading(fraction: fraction) }
        if thorough.isModelDownloaded { return .downloaded }
        if case let .failed(message) = state { return .missing(failure: message) }
        return .missing(failure: nil)
    }

    func downloadNotesModel() { thorough.startDownload() }
    func cancelNotesModelDownload() { thorough.cancelDownload() }

    func holdNotesModel() { demand.noteRequests += 1 }

    func releaseNotesModel() {
        demand.noteRequests -= 1
        levelChanged()
    }

    func generate(_ prompt: MeetingNotesPrompt) async throws -> String { try await thorough.generate(prompt) }
}
