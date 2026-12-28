import CryptoKit
import FluidAudio
import Foundation
import HuggingFace
import MouthtypeCore

/// Candidate recognizers for the ASR bake-off. They exist only in the bench: nothing here is in `EngineCatalog`, so the
/// app and its default engine are untouched. Each one runs the model through FluidAudio's own manager on the whole clip,
/// with no VAD gate, so the table compares the models rather than the app's pipeline around them.
enum BenchEngines {
    static let extraIDs = [
        ParakeetVariantEngine.ultraID, NemotronUnifiedEngine.engineID, CohereNanoEngine.englishID, CohereNanoEngine.autoID,
        ParakeetVariantEngine.rawV3ID, FluidSpeechProEngine.engineID, RibbonEngine.Build.verbatim.rawValue, RibbonEngine.Build.clean.rawValue,
    ]

    static func make(id: String) throws -> any Transcriber {
        switch id {
        case ParakeetVariantEngine.ultraID: return ParakeetVariantEngine(version: .ultra, id: id, displayName: "Parakeet Ultra 0.6B (v3 post-trained)")
        case NemotronUnifiedEngine.engineID: return NemotronUnifiedEngine()
        case CohereNanoEngine.englishID: return CohereNanoEngine(language: .english)
        case CohereNanoEngine.autoID: return CohereNanoEngine(language: nil)
        case ParakeetVariantEngine.rawV3ID: return ParakeetVariantEngine(version: .v3, id: id, displayName: "Parakeet v3, model only (no VAD gate)")
        case FluidSpeechProEngine.engineID: return FluidSpeechProEngine()
        case RibbonEngine.Build.verbatim.rawValue: return RibbonEngine(build: .verbatim)
        case RibbonEngine.Build.clean.rawValue: return RibbonEngine(build: .clean)
        default: return try EngineCatalog.make(id: id)
        }
    }

    /// The app's Parakeet engines delete a model that fails to load and download it again, pins or not. If the app has a
    /// model folder, even a broken one, call this before preparing the engine: offline, FluidAudio does neither.
    static func protectInstalledModel(for id: String) {
        if hasModelFolder(id) { ModelHub.offlineMode = true }
    }

    static func hasModelFolder(_ id: String, directory: URL? = nil) -> Bool {
        let version: AsrModelVersion
        switch id {
        case "parakeet-tdt-v3": version = .v3
        case "parakeet-tdt-v2": version = .v2
        default: return false
        }
        return FileManager.default.fileExists(atPath: (directory ?? AsrModels.defaultCacheDirectory(for: version)).path)
    }
}

enum ParakeetVariantError: Error, LocalizedError {
    case appModelUnusable(String)

    var errorDescription: String? {
        switch self {
        case let .appModelUnusable(reason):
            return "Parakeet v3: \(reason). Install the model in Mouthtype; the bench never downloads or deletes it."
        }
    }
}

/// A Parakeet TDT checkpoint FluidAudio loads through `AsrModelVersion`, transcribed like the app's engine does.
///
/// Raw v3 reads the model the app installed, so it only uses `loadLocal`. `AsrModels.download` and `AsrModels.load` can
/// both delete a cache, the second after any failed load, pinned or not. Ultra has its own folder, which the app never uses.
actor ParakeetVariantEngine: MeasuredTranscriber {
    static let ultraID = "parakeet-ultra"
    /// v3 without the app's VAD gate, so the silence test compares model with model.
    static let rawV3ID = "parakeet-tdt-v3-raw"

    nonisolated let id: String
    nonisolated let displayName: String
    nonisolated let modelDirectory: URL
    private let version: AsrModelVersion
    private var manager: AsrManager?

    /// `modelDirectory` is for tests.
    init(version: AsrModelVersion, id: String, displayName: String, modelDirectory: URL? = nil) {
        ModelPins.installFluidAudioRevisions()
        self.version = version
        self.id = id
        self.displayName = displayName
        self.modelDirectory = modelDirectory ?? AsrModels.defaultCacheDirectory(for: version)
    }

    func prepare() async throws { _ = try await prepareMeasured() }

    func prepareMeasured() async throws -> PrepareTimings {
        if manager != nil { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        let clock = ContinuousClock()
        let isAppModel = version == .v3
        let alreadyPresent = AsrModels.modelsExist(at: modelDirectory, version: version)
        if isAppModel && !alreadyPresent {
            throw ParakeetVariantError.appModelUnusable("the files in \(modelDirectory.path) are missing or incomplete")
        }
        var directory = modelDirectory
        let downloadTime = try await clock.measure {
            if !isAppModel { directory = try await AsrModels.download(version: version) }
        }
        let next = AsrManager(config: .default)
        let loadTime = try await clock.measure {
            let models: AsrModels
            if isAppModel {
                do {
                    models = try AsrModels.loadLocal(from: directory, version: version)
                } catch {
                    throw ParakeetVariantError.appModelUnusable("the model didn't load (\(error.localizedDescription))")
                }
            } else {
                models = try await AsrModels.load(from: directory, version: version)
            }
            try await next.loadModels(models)
            var state = TdtDecoderState.make(decoderLayers: await next.decoderLayerCount)
            _ = try await next.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state, language: nil)
        }
        manager = next
        return PrepareTimings(downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds, loadSeconds: loadTime.seconds, downloaded: !alreadyPresent)
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        guard let manager else { throw EngineError.notPrepared(id: id) }
        let start = ContinuousClock.now
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &state, language: nil)
        return Transcription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), processingSeconds: (ContinuousClock.now - start).seconds,
            engineID: id,
            modelRevision: version == .v3 ? "FluidInference/parakeet-tdt-0.6b-v3-coreml" : "FluidInference/parakeet-ultra-coreml")
    }
}

/// NVIDIA Nemotron Unified ASR 0.6B in its offline mode (15 s windows, int8 encoder), English prompt. The same checkpoint
/// also streams, which is what a live preview would use; the bake-off measures the offline pass only.
actor NemotronUnifiedEngine: MeasuredTranscriber {
    static let engineID = "nemotron-unified"

    nonisolated let id = "nemotron-unified"
    nonisolated let displayName = "Nemotron Unified ASR 0.6B (offline, en)"
    nonisolated let modelDirectory: URL
    private let manager: UnifiedAsrManager
    private var loaded = false

    init() {
        let config = UnifiedConfig(family: .nemotronMultilingual(.en))
        manager = UnifiedAsrManager(config: config)
        modelDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent("nemotron-labs-unified-asr/coreml", isDirectory: true)
    }

    func prepare() async throws { _ = try await prepareMeasured() }

    func prepareMeasured() async throws -> PrepareTimings {
        if loaded { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        let alreadyPresent = FileManager.default.fileExists(atPath: modelDirectory.path)
        let clock = ContinuousClock()
        let time = try await clock.measure {
            try await manager.loadModels()
            _ = try await manager.transcribe([Float](repeating: 0, count: 16_000))
        }
        loaded = true
        // FluidAudio downloads and loads in one call, so the split is not observable; the whole time is reported as load.
        return PrepareTimings(downloadSeconds: 0, loadSeconds: time.seconds, downloaded: !alreadyPresent)
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        guard loaded else { throw EngineError.notPrepared(id: id) }
        let start = ContinuousClock.now
        let text = try await manager.transcribe(samples)
        return Transcription(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines), processingSeconds: (ContinuousClock.now - start).seconds,
            engineID: id, modelRevision: "FluidInference/nemotron-labs-unified-asr-0.6b-coreml")
    }
}

/// Cohere Transcribe 2.0 Nano (450M, Apache-2.0) through FluidAudio's `CoherePipeline`: INT8 encoder plus FP16 decoder from
/// the `q8` folder, verbatim transcript mode, plain greedy decoding. The language is fixed per engine id, so the same
/// checkpoint is measured with `en` passed and with detection (`nil`), whatever language request the harness sends.
/// The repo is fetched at a pinned commit, not `main`.
actor CohereNanoEngine: MeasuredTranscriber {
    static let englishID = "cohere-nano-en"
    static let autoID = "cohere-nano-auto"
    static let repo = Repo.cohereTranscribe2NanoCoreml
    /// The `main` commit of `FluidInference/cohere-transcribe-2.0-nano-coreml` on 2026-12-23. FluidAudio 0.18.8 downloads the
    /// v5 decoder and `cohere_cross_kv`, which the 12-10 pin (`98f452ae`) doesn't have.
    static let revision = "e7abe35295a4d6e7cea3d8c81655f7223f10b31f"
    /// A folder per revision: FluidAudio deletes a cached repo folder whose revision marker doesn't match the request.
    static let modelsDirectory = MLModelConfigurationUtils.defaultModelsDirectory()
        .appendingPathComponent("bench-\(revision.prefix(8))", isDirectory: true)

    nonisolated let id: String
    nonisolated let displayName: String
    nonisolated let modelDirectory: URL
    private let language: CohereAsrConfig.Language?
    private let pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?

    init(language: CohereAsrConfig.Language?) {
        self.language = language
        id = language == nil ? Self.autoID : Self.englishID
        displayName = "Cohere Transcribe 2.0 Nano (INT8, \(language == nil ? "auto language" : "en passed"))"
        modelDirectory = Self.modelsDirectory.appendingPathComponent(Self.repo.folderName, isDirectory: true)
    }

    func prepare() async throws { _ = try await prepareMeasured() }

    func prepareMeasured() async throws -> PrepareTimings {
        if models != nil { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        ModelRegistry.revisionOverrides[Self.repo.remotePath] = Self.revision
        let clock = ContinuousClock()
        let required = ModelNames.CohereTranscribe.requiredModelsNanoWithWordTimestamps
        let alreadyPresent = required.allSatisfy {
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }
        let downloadTime = try await clock.measure {
            try await ModelHub.download(Self.repo, to: Self.modelsDirectory)
        }
        var loaded: CoherePipeline.LoadedModels?
        let loadTime = try await clock.measure {
            // Dictation delivers text, so the word timestamp heads stay off, as in the 12-10 run.
            let next = try await CoherePipeline.loadModels(
                encoderDir: modelDirectory, decoderDir: modelDirectory, vocabDir: modelDirectory, model: .transcribe2Nano,
                wordTimestamps: false)
            _ = try await pipeline.transcribeLong(audio: [Float](repeating: 0, count: 16_000), models: next, language: language)
            loaded = next
        }
        models = loaded
        return PrepareTimings(downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds, loadSeconds: loadTime.seconds, downloaded: !alreadyPresent)
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        guard let models else { throw EngineError.notPrepared(id: id) }
        let start = ContinuousClock.now
        // A fresh task per call, so the objects CoreML autoreleases while decoding are freed when it ends. Called straight
        // from the worker's main-thread loop they pile up for the whole run, about 13 MB a call, until the IOSurface limit.
        let pipeline = pipeline
        let language = language
        let result = try await Task.detached {
            try await pipeline.transcribeLong(audio: samples, models: models, language: language, transcriptMode: .verbatim)
        }.value
        return Transcription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), processingSeconds: (ContinuousClock.now - start).seconds,
            engineID: id, modelRevision: "\(Self.repo.remotePath)@\(Self.revision)")
    }
}

/// Fluid Speech Pro (FluidVoice, CC BY 4.0), a post-training of Parakeet v3, loaded from a folder with FluidAudio's
/// `loadLocal` as a v3 model. Its card targets a FluidAudio fork, but the files follow the v3 contract with one
/// difference: the joint is named `JointDecision` and has no top-K outputs, so it takes no language hint.
actor FluidSpeechProEngine: MeasuredTranscriber {
    static let engineID = "fluid-speech-pro"
    static let repo = "FluidVoice-Labs/fluid-speech-pro-coreml"
    /// The `main` commit on 2026-12-27.
    static let revision = "3b9d38a93d606f84011e5a0a669b7ea146375a22"

    nonisolated let id = "fluid-speech-pro"
    nonisolated let displayName = "Fluid Speech Pro (int8 encoder)"
    nonisolated let modelDirectory = URL(fileURLWithPath: "bench-cache/models/fluid-speech-pro-\(revision.prefix(8))", isDirectory: true)
    private var manager: AsrManager?

    func prepare() async throws { _ = try await prepareMeasured() }

    func prepareMeasured() async throws -> PrepareTimings {
        if manager != nil { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        let clock = ContinuousClock()
        // FluidAudio looks for the v3 joint by name, so the folder gets a copy under that name.
        let joint = modelDirectory.appendingPathComponent("JointDecisionv3.mlmodelc")
        let alreadyPresent = FileManager.default.fileExists(atPath: joint.path)
        let downloadTime = try await clock.measure {
            guard !alreadyPresent, let repoID = HuggingFace.Repo.ID(rawValue: Self.repo) else { return }
            let client = HubClient(cache: HubCache(cacheDirectory: URL(fileURLWithPath: "bench-cache/hub", isDirectory: true)))
            // Data files only: the repo also carries example source, which stays where it is.
            _ = try await client.downloadSnapshot(
                of: repoID, to: modelDirectory, revision: Self.revision,
                matching: ["*.mil", "*.bin", "*.json", "README.md", "LICENSE", "NOTICE"])
            try FileManager.default.copyItem(at: modelDirectory.appendingPathComponent("JointDecision.mlmodelc"), to: joint)
        }
        let next = AsrManager(config: .default)
        let loadTime = try await clock.measure {
            try await next.loadModels(AsrModels.loadLocal(from: modelDirectory, version: .v3))
            var state = TdtDecoderState.make(decoderLayers: await next.decoderLayerCount)
            _ = try await next.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state, language: nil)
        }
        manager = next
        return PrepareTimings(downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds, loadSeconds: loadTime.seconds, downloaded: !alreadyPresent)
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        guard let manager else { throw EngineError.notPrepared(id: id) }
        let start = ContinuousClock.now
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &state, language: nil)
        return Transcription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), processingSeconds: (ContinuousClock.now - start).seconds,
            engineID: id, modelRevision: "\(Self.repo)@\(Self.revision)")
    }
}

enum RibbonError: Error, LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case let .failed(reason): return "Ribbon 1: \(reason)"
        }
    }
}

/// Ribbon 1 (OpenWhispr, AGPL-3.0), a post-training of Parakeet v3 with 8,198 vocabulary pieces, so its blank ID is 8198.
/// FluidAudio 0.18.8 forces 8192 and decodes it wrongly. These engines only run with the patched library in
/// `docs/benchmarks/2026-12-27-fluid-speech-ribbon.md`, and refuse to start unless the variable below says so.
actor RibbonEngine: MeasuredTranscriber {
    enum Build: String {
        case verbatim = "ribbon-1"
        case clean = "ribbon-1-clean"

        var folder: String { self == .verbatim ? "openwhispr-ribbon-1-coreml" : "openwhispr-ribbon-1-clean-coreml" }
        var zipSHA256: String {
            self == .verbatim
                ? "4bfb8d5697be8398c64ebb3bdb19c661ceb69719e977d277e52c08d4eae51022"
                : "314ec54016f7e34c4ee6e9360b03312b1deb10dbd45a680384e0e22d24a07408"
        }
    }

    static let patchedLibraryVariable = "MOUTHTYPE_BENCH_PATCHED_FLUIDAUDIO"
    /// The `main` commit on 2026-12-27.
    static let revision = "54e728bc1eaa755c71c825240fd751088f534d08"

    nonisolated let id: String
    nonisolated let displayName: String
    nonisolated let modelDirectory: URL
    private let build: Build
    private var manager: AsrManager?

    init(build: Build) {
        self.build = build
        id = build.rawValue
        displayName = "Ribbon 1\(build == .clean ? " Clean" : "") (int8 encoder, patched FluidAudio)"
        modelDirectory = URL(fileURLWithPath: "bench-cache/models/\(build.rawValue)-\(Self.revision.prefix(8))", isDirectory: true)
    }

    func prepare() async throws { _ = try await prepareMeasured() }

    func prepareMeasured() async throws -> PrepareTimings {
        guard ProcessInfo.processInfo.environment[Self.patchedLibraryVariable] == "1" else {
            throw RibbonError.failed("needs the patched FluidAudio; see the 2026-12-27 benchmark page")
        }
        if manager != nil { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        let clock = ContinuousClock()
        let alreadyPresent = FileManager.default.fileExists(atPath: modelDirectory.path)
        let downloadTime = try await clock.measure {
            if !alreadyPresent { try await download() }
        }
        let next = AsrManager(config: .default)
        let loadTime = try await clock.measure {
            try await next.loadModels(AsrModels.loadLocal(from: modelDirectory, version: .v3))
            var state = TdtDecoderState.make(decoderLayers: await next.decoderLayerCount)
            _ = try await next.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state, language: nil)
        }
        manager = next
        return PrepareTimings(downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds, loadSeconds: loadTime.seconds, downloaded: !alreadyPresent)
    }

    /// Fetches the published zip at the pinned commit, checks it, and unpacks only that.
    private func download() async throws {
        let fm = FileManager.default
        let address = "https://huggingface.co/OpenWhispr/ribbon-1/resolve/\(Self.revision)/coreml/\(build.folder).zip"
        guard let url = URL(string: address) else { throw RibbonError.failed("bad URL") }
        let staging = modelDirectory.appendingPathExtension("download-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let (file, _) = try await URLSession.shared.download(from: url)
        let digest = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        guard digest == build.zipSHA256 else { throw RibbonError.failed("zip SHA-256 is \(digest)") }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-xk", file.path, staging.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw RibbonError.failed("could not unpack the zip") }
        try fm.moveItem(at: staging.appendingPathComponent(build.folder, isDirectory: true), to: modelDirectory)
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        guard let manager else { throw EngineError.notPrepared(id: id) }
        let start = ContinuousClock.now
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &state, language: nil)
        return Transcription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), processingSeconds: (ContinuousClock.now - start).seconds,
            engineID: id, modelRevision: "OpenWhispr/ribbon-1@\(Self.revision)")
    }
}
