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
        ParakeetVariantEngine.rawV3ID, FluidSpeechProEngine.engineID,
    ]

    static func make(id: String) throws -> any Transcriber {
        switch id {
        case ParakeetVariantEngine.ultraID: return ParakeetVariantEngine(version: .ultra, id: id, displayName: "Parakeet Ultra 0.6B (v3 post-trained)")
        case NemotronUnifiedEngine.engineID: return NemotronUnifiedEngine()
        case CohereNanoEngine.englishID: return CohereNanoEngine(language: .english)
        case CohereNanoEngine.autoID: return CohereNanoEngine(language: nil)
        case ParakeetVariantEngine.rawV3ID: return ParakeetVariantEngine(version: .v3, id: id, displayName: "Parakeet v3, model only (no VAD gate)")
        case FluidSpeechProEngine.engineID: return FluidSpeechProEngine()
        default: return try EngineCatalog.make(id: id)
        }
    }
}

/// A Parakeet TDT checkpoint FluidAudio loads through `AsrModelVersion`, transcribed like the app's engine does.
actor ParakeetVariantEngine: MeasuredTranscriber {
    static let ultraID = "parakeet-ultra"
    /// v3 without the app's VAD gate, so the silence test compares model with model.
    static let rawV3ID = "parakeet-tdt-v3-raw"

    nonisolated let id: String
    nonisolated let displayName: String
    nonisolated let modelDirectory: URL
    private let version: AsrModelVersion
    private var manager: AsrManager?

    init(version: AsrModelVersion, id: String, displayName: String) {
        self.version = version
        self.id = id
        self.displayName = displayName
        modelDirectory = AsrModels.defaultCacheDirectory(for: version)
    }

    func prepare() async throws { _ = try await prepareMeasured() }

    func prepareMeasured() async throws -> PrepareTimings {
        if manager != nil { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        let clock = ContinuousClock()
        let alreadyPresent = AsrModels.modelsExist(at: modelDirectory, version: version)
        var directory = modelDirectory
        let downloadTime = try await clock.measure { directory = try await AsrModels.download(version: version) }
        let next = AsrManager(config: .default)
        let loadTime = try await clock.measure {
            let models = try await AsrModels.load(from: directory, version: version)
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
