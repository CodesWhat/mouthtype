import Foundation
import Testing
@testable import MouthtypeCore

private struct StubMeasuredCleaner: MeasuredCleaner {
    let id = "stub"
    let displayName = "Stub"
    let modelDirectory: URL? = nil
    func prepareMeasured() async throws -> PrepareTimings {
        PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false)
    }
    func cleanMeasured(_ transcript: String, context: CleanupContext) async throws -> CleanupResult {
        CleanupResult(text: transcript.uppercased() + (context.appName ?? ""), firstOutputSeconds: 1, totalSeconds: 2)
    }
}

private struct PlainCleaner: TextCleaner {
    let id = "plain"
    let displayName = "Plain"
    func clean(_ transcript: String, context: CleanupContext) async throws -> String { transcript }
}

@Suite struct TextCleanerTypesTests {
    @Test func cleanerErrorsDescribeThemselves() {
        #expect(CleanerError.notPrepared(id: "m").errorDescription == "Cleaner 'm' used before prepare()")
        #expect(CleanerError.unavailable(reason: "Needs macOS 26").errorDescription == "Needs macOS 26")
        #expect(CleanerError.failed("boom").errorDescription == "boom")
        #expect(CleanerError.outputTruncated.errorDescription == "The model hit its length limit before it finished.")
        #expect(CleanerError.outputTooLong.errorDescription == "The model returned far more text than it was given.")
        #expect(CleanerError.failed("x").localizedDescription == "x")
    }

    @Test func cleanupResultOptionalFieldsDefaultToNil() {
        let result = CleanupResult(text: "hi", firstOutputSeconds: 0.5, totalSeconds: 1.5)
        #expect(result.outputTokens == nil)
        #expect(result.generationSeconds == nil)
        let full = CleanupResult(text: "hi", firstOutputSeconds: 0.5, totalSeconds: 1.5, outputTokens: 7, generationSeconds: 0.25)
        #expect(full.outputTokens == 7)
        #expect(full.generationSeconds == 0.25)
        #expect(result != full)
    }

    @Test func measuredCleanerDefaultsAndCleanForwardTheMeasuredText() async throws {
        let cleaner = StubMeasuredCleaner()
        #expect(cleaner.timingsAreRepresentative)
        #expect(cleaner.usesSharedPrompt)
        #expect(cleaner.license == nil)
        #expect(!cleaner.usesNativeControls)
        let text = try await cleaner.clean("hello", context: CleanupContext(appName: "Notes"))
        #expect(text == "HELLONotes")
    }

    @Test func plainCleanersDoNotUseNativeControls() {
        #expect(!PlainCleaner().usesNativeControls)
    }

    @Test func outputTokenAllowanceScalesWithWordsAndEncodedInput() {
        #expect(CleanupLimits.maxOutputTokens(for: "one two three") == 3 * 3 + 48)
        // Unspaced text has one word but many tokens, so the encoded length wins.
        #expect(CleanupLimits.maxOutputTokens(for: "こんにちは世界", inputTokens: 100) == 264)
        // Never below the word-based allowance.
        #expect(CleanupLimits.maxOutputTokens(for: "a b c d e f g h i j", inputTokens: 1) == 78)
        #expect(CleanupLimits.maxOutputTokens(for: "x", inputTokens: 1_000_000) == CleanupLimits.outputTokenCeiling)
    }

    @Test func implausiblyLongOutputIsMeasuredAgainstTheInput() {
        let input = String(repeating: "a", count: 10)
        #expect(!CleanupLimits.isImplausiblyLong(output: String(repeating: "b", count: 240), input: input))
        #expect(CleanupLimits.isImplausiblyLong(output: String(repeating: "b", count: 241), input: input))
    }
}
