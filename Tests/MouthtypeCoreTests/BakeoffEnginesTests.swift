import FluidAudio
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

    @Test func cohereNanoRepoMatchesTheRevisionOverrideKey() {
        #expect(CohereNanoEngine.repo.remotePath == "FluidInference/cohere-transcribe-2.0-nano-coreml")
        #expect(CohereNanoEngine.repo.subPath == "q8")
    }
}
