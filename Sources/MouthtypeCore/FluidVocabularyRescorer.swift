import FluidAudio
import Foundation
import Synchronization

/// How strict the rescorer is. The defaults are the ones the app ships; the bench sets `current` to sweep them.
public struct VocabularyBoostTuning: Sendable, Equatable {
    /// Lowest string similarity between a spoken word and a saved spelling for a replacement. FluidAudio's own
    /// default is 0.52, which replaced ordinary words with saved names in 14 of 50 test clips; 0.70 replaced none
    /// at 10, 50 and 200 terms. See docs/evals/vocabulary-boosting-2026-10.md.
    public var minSimilarity: Float
    public var minCombinedConfidence: Float
    /// Terms with fewer CTC tokens than this get a smaller boost; 1 turns the taper off.
    public var shortTermTaperPivot: Int
    public var minTermLength: Int

    public init(
        minSimilarity: Float = 0.70,
        minCombinedConfidence: Float = ContextBiasingConstants.defaultMinCombinedConfidence,
        shortTermTaperPivot: Int = 1,
        minTermLength: Int = 3
    ) {
        self.minSimilarity = minSimilarity
        self.minCombinedConfidence = minCombinedConfidence
        self.shortTermTaperPivot = shortTermTaperPivot
        self.minTermLength = minTermLength
    }

    public static let standard = VocabularyBoostTuning()

    private static let state = Mutex(VocabularyBoostTuning.standard)

    /// Read when a session is built. Only the bench writes it.
    public static var current: VocabularyBoostTuning {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// FluidAudio's CTC keyword spotter plus constrained rescorer, behind `VocabularyRescoring`.
struct FluidVocabularyRescorer: VocabularyRescoring {
    let session: VocabularyBoostingSession

    /// Terms as FluidAudio vocabulary entries: the written form is the text, saved heard forms are aliases.
    static func context(for bias: VocabularyBias, tuning: VocabularyBoostTuning = .current) -> CustomVocabularyContext {
        CustomVocabularyContext(
            terms: bias.entries.map { CustomVocabularyTerm(text: $0.text, aliases: $0.aliases.isEmpty ? nil : $0.aliases) },
            minSimilarity: tuning.minSimilarity,
            minCombinedConfidence: tuning.minCombinedConfidence,
            minTermLength: tuning.minTermLength
        )
    }

    /// The spotter-anchored acoustic rescue is off: upstream measured far fewer short-term false positives without it.
    static func rescorerConfig(tuning: VocabularyBoostTuning = .current) -> VocabularyRescorer.Config {
        VocabularyRescorer.Config(shortTermCbwTaperPivot: tuning.shortTermTaperPivot, spotterRescueEnabled: false)
    }

    static func make(bias: VocabularyBias, models: CtcModels) async throws -> FluidVocabularyRescorer {
        try await DependencyLogging.quietingWarnings {
            FluidVocabularyRescorer(
                session: try await VocabularyBoostingSession(
                    vocabulary: context(for: bias), ctcModels: models, config: rescorerConfig()
                ))
        }
    }

    func rescore(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> VocabularyRescore? {
        guard let output = await session.rescore(text: text, tokenTimings: tokenTimings, audioSamples: samples) else { return nil }
        var seen = Set<String>()
        let applied = output.replacements.filter(\.shouldReplace).compactMap(\.replacementWord)
            .filter { seen.insert($0.lowercased()).inserted }
        let replaced = output.replacements.filter(\.shouldReplace).compactMap { result in
            result.replacementWord.map { VocabularyRescore.Replacement(heard: result.originalWord, term: $0) }
        }
        return VocabularyRescore(text: output.text, wasModified: output.wasModified, appliedTerms: applied, replacements: replaced)
    }
}

/// Holds a loaded model so a vocabulary change rebuilds only the session, not the 100 MB model. Callers that load
/// while another load is running share it, so two never fetch or move the same partial download.
actor ModelStore<Model: Sendable> {
    private let loader: @Sendable (@Sendable (VocabularyBoostStatus) -> Void) async throws -> Model
    private var models: Model?
    private var inFlight: Task<Model, Error>?
    private let listeners = ProgressListeners()
    /// Bumped by `release()`, so a load that was in flight across one doesn't leave the model resident.
    private var releases = 0

    init(loader: @escaping @Sendable (@Sendable (VocabularyBoostStatus) -> Void) async throws -> Model) {
        self.loader = loader
    }

    /// Progress goes to every caller waiting on the shared load, so whichever one is current still sees it.
    func load(report: @escaping @Sendable (VocabularyBoostStatus) -> Void) async throws -> Model {
        if let models { return models }
        let id = listeners.add(report)
        defer { listeners.remove(id) }
        if let inFlight { return try await inFlight.value }
        let generation = releases
        let loader = loader
        let listeners = listeners
        let task = Task { try await loader { listeners.send($0) } }
        inFlight = task
        defer { inFlight = nil }
        let loaded = try await task.value
        if generation == releases, !Task.isCancelled { models = loaded }
        return loaded
    }

    func release() {
        releases += 1
        models = nil
    }

    var isLoaded: Bool { models != nil }
}

private final class ProgressListeners: Sendable {
    private let reports = Mutex<[Int: @Sendable (VocabularyBoostStatus) -> Void]>([:])
    private let next = Mutex(0)

    func add(_ report: @escaping @Sendable (VocabularyBoostStatus) -> Void) -> Int {
        let id = next.withLock { value in
            value += 1
            return value
        }
        reports.withLock { $0[id] = report }
        return id
    }

    func remove(_ id: Int) { reports.withLock { _ = $0.removeValue(forKey: id) } }

    func send(_ status: VocabularyBoostStatus) {
        let current = reports.withLock { Array($0.values) }
        for report in current { report(status) }
    }
}

typealias CtcModelStore = ModelStore<CtcModels>

/// Whether the Names (CTC) model is already on disk.
public enum VocabularyBoostModel {
    public static var isCached: Bool { isCached(in: CtcModels.defaultCacheDirectory(for: .ctc110m)) }

    /// A clone still waiting counts: the next load puts it back. Views read this while drawing, so nothing is hashed here.
    static func isCached(in folder: URL) -> Bool {
        CtcModels.modelsExist(at: folder) || FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path)
    }
}

extension ModelStore where Model == CtcModels {
    init() {
        self.init(loader: { report in
            ModelPins.installFluidAudioRevisions()
            let folder = ModelCacheAdoption.cacheFolder(for: .parakeetCtc110m)
            ModelKeeper.recover(folder, pin: ModelPins.ctc110m)
            await ModelCacheAdoption.adoptCache(of: .parakeetCtc110m, pin: ModelPins.ctc110m)
            let directory = CtcModels.defaultCacheDirectory(for: .ctc110m)
            report(CtcModels.modelsExist(at: directory) ? .preparing : .downloading(fraction: nil))
            return try await ModelKeeper.keeping(folder, pin: ModelPins.ctc110m) {
                try await CtcModels.downloadAndLoad(variant: .ctc110m)
            }
        })
    }
}
