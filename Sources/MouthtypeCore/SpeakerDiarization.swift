import FluidAudio
import Foundation
import os

/// Finds who spoke when in decoded audio. The file window holds one behind this, so tests never load the model.
public protocol SpeakerDiarizing: Sendable {
    /// Downloads and loads the model. Reports `.cached` when the files are already on disk, so nothing is fetched.
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws
    /// Speaker spans for 16 kHz mono samples, in seconds from the start. Needs `prepare` to have finished.
    func spans(in samples: [Float]) async throws -> [SpeakerSpan]
}

public enum SpeakerDiarizationError: Error, Equatable {
    case notPrepared
}

extension SpeakerDiarizationError: LocalizedError {
    public var errorDescription: String? { "The speaker model is not ready." }
}

/// FluidAudio's offline diarizer (pyannote segmentation, WeSpeaker embeddings and VBx clustering), run locally on CoreML.
/// It downloads `FluidInference/speaker-diarization-coreml` at the commit in `ModelPins`, through FluidAudio's own
/// downloader, which takes the pin from `ModelRegistry.revisionOverrides`.
public actor FluidSpeakerDiarizer: SpeakerDiarizing {
    /// What the first download fetches: the four CoreML bundles and the PLDA parameters, about 22 MB.
    public static let downloadBytes: Int64 = 21_600_000

    /// FluidAudio's manager isn't Sendable and its `process` runs off this actor. It is written once, in `prepare`, before any
    /// run reads it, and `AudioFileTranscription` allows one run at a time.
    nonisolated(unsafe) private var manager: OfflineDiarizerManager?

    public init() {
        ModelPins.installFluidAudioRevisions()
    }

    public func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
        if manager != nil { return }
        let cached = Self.isCached()
        if cached {
            await report(.cached)
        } else {
            await report(.progress(ModelDownloadProgress(fraction: 0, knownTotalBytes: Self.downloadBytes)))
        }
        let compiling = OSAllocatedUnfairLock(initialState: false)
        let models = try await ModelKeeper.keeping(
            ModelCacheAdoption.cacheFolder(for: .diarizer), pin: ModelPins.diarizer, required: Self.requiredFiles
        ) {
            try await OfflineDiarizerModels.load(
                progressHandler: { progress in
                    switch progress.phase {
                    case .listing:
                        break
                    case .downloading:
                        // A repo load spends the first half of its fraction on the download and the rest on compiling.
                        guard !cached, !compiling.withLock({ $0 }) else { return }
                        let update = ModelDownloadProgress(fraction: min(progress.fractionCompleted / 0.5, 1), knownTotalBytes: Self.downloadBytes)
                        Task { await report(.progress(update)) }
                    case .compiling:
                        let first = compiling.withLock { settled -> Bool in
                            defer { settled = true }
                            return !settled
                        }
                        if first { Task { await report(.compiling) } }
                    }
                })
        }
        let loaded = OfflineDiarizerManager()
        loaded.initialize(models: models)
        manager = loaded
    }

    /// Nonisolated so the manager never crosses from this actor into FluidAudio's nonisolated `process`, which Xcode 26's
    /// region checker rejects as a data race.
    public nonisolated func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        guard let manager else { throw SpeakerDiarizationError.notPrepared }
        let result = try await manager.process(audio: samples)
        return result.segments.map {
            SpeakerSpan(speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        }
    }

    /// The files the offline diarizer loads.
    static let requiredFiles: [String] =
        ["plda-parameters.json"]
        + ["Segmentation", "FBank", "Embedding", "PldaRho"].flatMap { bundle in
            ["coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(bundle).mlmodelc/\($0)" }
        }

    /// True when every file the offline diarizer loads is on disk at the pinned commit, so a run fetches nothing. FluidAudio
    /// makes the real decision; this only decides whether to show a download.
    static func isCached(
        in folder: URL = MLModelConfigurationUtils.defaultModelsDirectory(for: .diarizer), revision: String = ModelPins.diarizer.revision
    ) -> Bool {
        ModelKeeper.recover(folder, pin: ModelPins.diarizer)
        guard let marker = try? String(contentsOf: folder.appendingPathComponent(ModelCacheAdoption.markerName), encoding: .utf8),
            marker.trimmingCharacters(in: .whitespacesAndNewlines) == revision
        else { return false }
        return requiredFiles.allSatisfy { HubDownloader.fileIsNonempty(folder.appendingPathComponent($0)) }
    }
}
