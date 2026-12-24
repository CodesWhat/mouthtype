import Testing
@testable import MouthtypeCore
@testable import mouthtype_bench

@Suite struct BoostLogTests {
    @Test func theBenchReadsTheBoostersTimeoutLineAsATimeout() {
        let message = VocabularyBooster.timeoutMessage(audioSeconds: 30, limit: .seconds(2), elapsed: .seconds(3))
        #expect(BoostLog.outcome(messages: [message], applied: false) == "timed-out")
    }

    @Test func otherRunsAreBusyAppliedOrUnchanged() {
        let busy = "an earlier vocabulary rescoring is still running; using the plain transcript"
        #expect(BoostLog.outcome(messages: [busy], applied: false) == "skipped-busy")
        #expect(BoostLog.outcome(messages: [], applied: true) == "applied")
        #expect(BoostLog.outcome(messages: [], applied: false) == "no-change")
    }
}
