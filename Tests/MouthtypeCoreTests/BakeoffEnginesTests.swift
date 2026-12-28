import FluidAudio
import Foundation
import MouthtypeCore
import Testing
@testable import mouthtype_bench

@Suite struct BakeoffEnginesTests {
    @Test func cohereNanoIsBenchOnlyAndListed() throws {
        #expect(BenchEngines.extraIDs.contains(CohereNanoEngine.englishID))
        #expect(BenchEngines.extraIDs.contains(CohereNanoEngine.autoID))
        #expect(try BenchEngines.make(id: CohereNanoEngine.englishID).id == CohereNanoEngine.englishID)
        #expect(try BenchEngines.make(id: CohereNanoEngine.autoID).id == CohereNanoEngine.autoID)
    }

    @Test func cohereNanoRevisionIsACommitHash() {
        let revision = CohereNanoEngine.revision
        #expect(revision.count == 40)
        #expect(revision.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase })
    }

    @Test func cohereNanoCacheFolderIsPerRevision() throws {
        let engine = try #require(try BenchEngines.make(id: CohereNanoEngine.englishID) as? CohereNanoEngine)
        #expect(engine.modelDirectory.path.contains("bench-\(CohereNanoEngine.revision.prefix(8))"))
    }

    @Test func cohereNanoRepoMatchesTheRevisionOverrideKey() {
        #expect(CohereNanoEngine.repo.remotePath == "FluidInference/cohere-transcribe-2.0-nano-coreml")
        #expect(CohereNanoEngine.repo.subPath == "q8")
    }

    @Test func fluidSpeechProIsBenchOnlyPinnedAndKeptInTheBenchCache() throws {
        #expect(BenchEngines.extraIDs.contains(FluidSpeechProEngine.engineID))
        let engine = try #require(try BenchEngines.make(id: FluidSpeechProEngine.engineID) as? FluidSpeechProEngine)
        #expect(FluidSpeechProEngine.revision.count == 40)
        #expect(engine.modelDirectory.path.hasSuffix("bench-cache/models/fluid-speech-pro-\(FluidSpeechProEngine.revision.prefix(8))"))
    }

    @Test func rawV3HasItsOwnIDSoTheAppEngineStaysAsItIs() throws {
        #expect(BenchEngines.extraIDs.contains(ParakeetVariantEngine.rawV3ID))
        #expect(try BenchEngines.make(id: ParakeetVariantEngine.rawV3ID) is ParakeetVariantEngine)
        #expect(try BenchEngines.make(id: "parakeet-tdt-v3") is ParakeetEngine)
    }

    @Test func ribbonBuildsAreListedAndRefuseToRunWithoutThePatchedLibrary() async throws {
        for build in [RibbonEngine.Build.verbatim, .clean] {
            #expect(BenchEngines.extraIDs.contains(build.rawValue))
            #expect(build.zipSHA256.count == 64)
            let engine = try BenchEngines.make(id: build.rawValue)
            await #expect(throws: RibbonError.self) { try await engine.prepare() }
        }
    }

    /// `complete` passes FluidAudio's completeness check but CoreML can't load it, which is what sets off its purge.
    @Test(arguments: [false, true]) func rawParakeetKeepsEveryFileOfAnAppModelItCannotUse(complete: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bench-parakeet-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("parakeet-tdt-0.6b-v3", isDirectory: true)
        for name in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            let bundle = folder.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
            try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
            try Data("not a model".utf8).write(to: bundle.appendingPathComponent("coremldata.bin"))
            try Data("not a program }".utf8).write(to: bundle.appendingPathComponent("model.mil"))
        }
        let vocabulary = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: (0..<8192).map { (String($0), "a") }))
        for name in ["parakeet_vocab.json", "parakeet_v3_vocab.json"] {
            try vocabulary.write(to: folder.appendingPathComponent(name))
        }
        try Data("7dd20fe6b1797d35f5e3307e8b1732d9a178edfe\n".utf8).write(to: folder.appendingPathComponent(".fluidaudio-revision"))
        if !complete { try fm.removeItem(at: folder.appendingPathComponent("Decoder.mlmodelc/coremldata.bin")) }
        let before = try fm.subpathsOfDirectory(atPath: root.path).sorted()

        let engine = ParakeetVariantEngine(version: .v3, id: ParakeetVariantEngine.rawV3ID, displayName: "raw", modelDirectory: folder)
        await #expect(throws: ParakeetVariantError.self) { try await engine.prepare() }

        #expect(try fm.subpathsOfDirectory(atPath: root.path).sorted() == before)
        // The app's own engine goes offline for this folder either way, broken or not.
        #expect(BenchEngines.hasModelFolder("parakeet-tdt-v3", directory: folder))
        #expect(!BenchEngines.hasModelFolder("parakeet-tdt-v3", directory: root.appendingPathComponent("absent")))
        #expect(AsrModels.modelsExist(at: folder, version: .v3) == complete)
    }
}
