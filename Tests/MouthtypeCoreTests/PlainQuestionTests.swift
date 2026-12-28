import Testing

@testable import MouthtypeCore

struct PlainQuestionTests {
    @Test(
        arguments: [
            ("what did I say about the budget", ["budget"]),
            ("What did I say about the budget?", ["budget"]),
            ("What’s the plan for Friday?", ["plan", "Friday"]),
            ("when did we talk about Priya and the agenda", ["Priya", "agenda"]),
            ("find my notes on “pricing”", ["notes", "pricing"]),
            ("what about the 予算", ["予算"]),
        ])
    func keepsOnlyTheWordsWorthSearching(query: String, words: [String]) {
        #expect(PlainQuestion.keywords(in: query) == words)
    }

    /// Nothing left, nothing to drop, or not English: there is no second search to make.
    @Test(
        arguments: [
            "what did I say", "what about the", "", "   ", "?!", "budget", "budget review", "in a meeting", "the",
            "que dije sobre el presupuesto", "was hat er über das Budget gesagt", "je suis à la maison on a dit",
            "wat is er in de vergadering gezegd", "予算について何と言った",
        ])
    func otherSearchesKeepEveryWord(query: String) {
        #expect(PlainQuestion.keywords(in: query) == nil)
    }
}
