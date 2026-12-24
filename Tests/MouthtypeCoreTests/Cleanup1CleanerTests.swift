import MouthtypeCore
import Testing
@testable import mouthtype_bench

@Suite struct Cleanup1CleanerTests {
    @Test func promptFollowsTheModelCardKeyOrder() {
        let context = CleanupContext(appName: "Slack", before: "I think we should", after: "today")
        #expect(
            Cleanup1Cleaner.prompt("ship it", context: context)
                == "app: Slack\nbefore: I think we should\nafter: today\ntext: ship it\nout:")
    }

    @Test func promptOmitsKeysWithNoValue() {
        #expect(Cleanup1Cleaner.prompt("um hello there", context: CleanupContext()) == "text: um hello there\nout:")
    }

    @Test func candidateIsBenchOnly() throws {
        #expect(!CleanerCatalog.ids.contains(Cleanup1Cleaner.cleanerID))
        #expect(try BenchCleaners.make(id: Cleanup1Cleaner.cleanerID).id == Cleanup1Cleaner.cleanerID)
        #expect(try BenchCleaners.make(id: "superwhisper-s1-mini").id == "superwhisper-s1-mini")
        #expect(throws: (any Error).self) { try BenchCleaners.make(id: "no-such-cleaner") }
    }

    @Test func downloadIsPinnedAndCarriesNoPickledFiles() {
        let revision = Cleanup1Cleaner.revision
        #expect(revision.count == 40)
        #expect(revision.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase })
        #expect(Cleanup1Cleaner.files.allSatisfy { $0.hasSuffix(".json") || $0.hasSuffix(".safetensors") })
    }

    @Test func nativeControlsCanBeReportedOffForTheLanguageRun() {
        let cleaner = Cleanup1Cleaner()
        #expect(ObservedCleaner(cleaner).usesNativeControls)
        #expect(!ObservedCleaner(cleaner, nativeControls: false).usesNativeControls)
    }

    @Test func reportNoteOnlyGivesS1MiniItsControlLine() {
        let other = CleanupReportBuilder.nativePromptNote(cleanerID: Cleanup1Cleaner.cleanerID, displayName: "Cleanup 1")
        #expect(other.contains("`out:`"))
        #expect(!other.contains(S1MiniPrompt.controlLine))
        let s1 = CleanupReportBuilder.nativePromptNote(cleanerID: "superwhisper-s1-mini", displayName: "S1-mini")
        #expect(s1.contains(S1MiniPrompt.controlLine))
    }
}
