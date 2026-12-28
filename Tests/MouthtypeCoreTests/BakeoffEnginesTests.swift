import FluidAudio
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
}
