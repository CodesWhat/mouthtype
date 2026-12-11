import Foundation
import Testing

@testable import MouthtypeCore

@Suite struct CleanupPromptVocabularyTests {
    private let header = "\n\nCustom vocabulary (spell exactly like this): "

    private func vocabularyLine(_ terms: [String]) -> String? {
        let prompt = CleanupPrompt.system(for: CleanupContext(vocabulary: terms))
        guard let start = prompt.range(of: header) else { return nil }
        let rest = prompt[start.upperBound...]
        return String(rest.prefix { $0 != "\n" })
    }

    @Test func aThousandHintsStayWithinTheByteBudget() throws {
        let terms = (0..<1_000).map { "Hint\($0)" }
        let line = try #require(vocabularyLine(terms))
        #expect(line.utf8.count <= CleanupPrompt.vocabularyByteBudget)
        let kept = line.components(separatedBy: ", ")
        #expect(kept == Array(terms.prefix(kept.count)))
        #expect(kept.count > 50)
    }

    @Test func aShortListIsUnchanged() throws {
        #expect(try #require(vocabularyLine(["Sarah", "Drydock"])) == "Sarah, Drydock")
        #expect(vocabularyLine([]) == nil)
        #expect(vocabularyLine(["", ""]) == nil)
    }

    @Test func budgetCountsUTF8BytesAndSeparators() {
        let wide = String(repeating: "é", count: 500)  // 1,000 bytes
        #expect(CleanupPrompt.budgetedVocabulary([wide, "abc"]) == [wide, "abc"])
        // 1,000 + ", " + 22 = 1,024 exactly fits.
        let fits = String(repeating: "a", count: 22)
        #expect(CleanupPrompt.budgetedVocabulary([wide, fits]) == [wide, fits])
        #expect(CleanupPrompt.budgetedVocabulary([wide, fits + "a"]) == [wide])
    }

    @Test func aTermThatDoesNotFitIsSkippedAndLaterOnesStillCount() {
        let big = String(repeating: "x", count: 1_100)
        #expect(CleanupPrompt.budgetedVocabulary(["one", big, "two"]) == ["one", "two"])
    }
}
