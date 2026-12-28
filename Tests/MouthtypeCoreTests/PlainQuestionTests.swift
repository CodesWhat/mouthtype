import Testing

@testable import MouthtypeCore

struct PlainQuestionTests {
    @Test(
        arguments: [
            ("what did I say about the budget", ["budget"]),
            ("What did I say about the budget?", ["budget"]),
            ("when did I mention Priya and the agenda", ["Priya", "agenda"]),
            ("When did I mention the launch?", ["launch"]),
            ("When did I mention aboutness?", ["aboutness"]),
            ("when did we talk about our pricing", ["pricing"]),
            ("where did I talk about my trip to Oslo", ["trip", "Oslo"]),
            ("find the take about “pricing”", ["pricing"]),
            ("show me takes about the plan for Friday", ["plan", "Friday"]),
            ("Show me the takes about hiring", ["hiring"]),
            ("find takes about the 予算", ["予算"]),
            // Nothing but small words is left, so they are what was meant.
            ("What did I say about The Who?", ["The", "Who"]),
            ("show me takes about it", ["it"]),
        ])
    func keepsOnlyTheWordsWorthSearching(query: String, words: [String]) {
        #expect(PlainQuestion.keywords(in: query) == words)
    }

    /// No question or request phrase at the start, or nothing after it: there is no second search to make.
    @Test(
        arguments: [
            "what did I say", "what did I say about", "find the take about?", "", "   ", "?!", "budget", "budget review",
            "show de cocina", "the budget", "what about the budget", "What’s the plan for Friday?", "find my notes on pricing",
            "I asked what did I say about the budget", "find the takeaway about lunch", "what did I say aboutness",
            "que dije sobre el presupuesto", "was hat er über das Budget gesagt", "予算について何と言った",
        ])
    func otherSearchesKeepEveryWord(query: String) {
        #expect(PlainQuestion.keywords(in: query) == nil)
    }
}
