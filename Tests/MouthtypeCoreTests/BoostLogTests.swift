import Testing
@testable import MouthtypeCore
@testable import mouthtype_bench

@Suite struct BoostLogTests {
    @Test func theBenchReadsTheBoostersTimeoutLineAsATimeout() {
        let message = VocabularyBooster.timeoutMessage(audioSeconds: 30, limit: .seconds(2), elapsed: .seconds(3))
        #expect(BoostLog.outcome(messages: [message], applied: false) == "timed-out")
    }

    @Test func otherRunsAreBusyAppliedOrUnchanged() {
        #expect(BoostLog.outcome(messages: [VocabularyBooster.busyMessage], applied: false) == "skipped-busy")
        #expect(BoostLog.outcome(messages: [], applied: true) == "applied")
        #expect(BoostLog.outcome(messages: [], applied: false) == "no-change")
    }
}
