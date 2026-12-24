import Foundation
import Testing
import Translation

@testable import MouthtypeMac

/// The Apple translator's own rules, with its two framework calls replaced.
@Suite struct TakeTranslationTests {
    private let english = Locale.Language(identifier: "en")
    private let french = Locale.Language(identifier: "fr")

    private func translator(
        status: LanguageAvailability.Status = .installed, calls: TestCell<Int> = TestCell(0), cancels: TestCell<Int> = TestCell(0),
        limit: Duration = .seconds(10), _ translate: @escaping @Sendable (String) async throws -> String = { _ in "Bonjour." }
    ) -> AppleTakeTranslator {
        AppleTakeTranslator(
            status: { _, _ in
                calls.value += 1
                return status
            },
            session: { _, _ in
                calls.value += 1
                return .init(translate: translate, cancel: { cancels.value += 1 })
            },
            limit: limit)
    }

    @Test func theSameLanguageAndScriptIsReturnedUnchangedWithoutTheFramework() async throws {
        for (source, target) in [("en", "en"), ("en", "en-GB"), ("pt", "pt-BR"), ("en", "en-Latn")] {
            let calls = TestCell(0)
            let result = try await translator(calls: calls).translate(
                " Hello. ", from: Locale.Language(identifier: source), to: Locale.Language(identifier: target))
            #expect(result == " Hello. ")
            #expect(calls.value == 0)
        }
        #expect(!AppleTakeTranslator.isSameLanguage(Locale.Language(identifier: "zh"), Locale.Language(identifier: "zh-TW")))
    }

    @Test func theSurroundingWhitespaceIsKept() async throws {
        let seen = TestCell("")
        let result = try await translator { text in
            seen.value = text
            return "  Bonjour.\n"
        }.translate("\n Hello. \n\n", from: english, to: french)
        #expect(seen.value == "Hello.")
        #expect(result == "\n Bonjour. \n\n")
    }

    @Test func aPairThatIsNotInstalledOrSupportedThrowsWithoutASession() async {
        for (status, expected) in [
            (LanguageAvailability.Status.supported, TakeTranslationError.notInstalled), (.unsupported, .unsupported),
        ] {
            let calls = TestCell(0)
            await #expect(throws: expected) {
                try await translator(status: status, calls: calls).translate("Hello.", from: english, to: french)
            }
            #expect(calls.value == 1)
        }
    }

    @Test func anEmptyTranslationOrAThrownErrorIsAFailure() async {
        await #expect(throws: TakeTranslationError.failed) {
            try await translator { _ in "  " }.translate("Hello.", from: english, to: french)
        }
        struct Broken: Error {}
        await #expect(throws: TakeTranslationError.failed) {
            try await translator { _ in throw Broken() }.translate("Hello.", from: english, to: french)
        }
    }

    @Test func aTranslationPastTheLimitTimesOutAndCancelsTheSession() async {
        let cancels = TestCell(0)
        await #expect(throws: TakeTranslationError.timedOut) {
            try await translator(cancels: cancels, limit: .milliseconds(100)) { _ in
                // Ignores cancellation, as a stuck framework call would.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume() }
                }
                return "Late."
            }.translate("Hello.", from: english, to: french)
        }
        #expect(cancels.value == 1)
    }

    @Test func theLimitGrowsWithTheTextFromItsBaseToTwoMinutes() {
        func budget(_ characters: Int) -> Duration { AppleTakeTranslator.budget(base: .seconds(10), characters: characters) }
        #expect(budget(0) == .seconds(10))
        #expect(budget(500) == .seconds(11))
        #expect(budget(50_000) == .seconds(110))
        #expect(budget(55_000) == .seconds(120))
        #expect(budget(1_000_000) == .seconds(120))
    }

    @Test func aLongTextIsGivenLongerThanTheBase() async throws {
        let result = try await translator(limit: .milliseconds(100)) { _ in
            try await Task.sleep(for: .milliseconds(600))
            return "Long."
        }.translate(String(repeating: "word ", count: 500), from: english, to: french)
        #expect(result == "Long. ")
    }

    @Test func aStuckAvailabilityCheckOnALongTextGivesUpAtTheBase() async {
        var subject = translator(limit: .milliseconds(100))
        subject.status = { _, _ in
            // Ignores cancellation, as a stuck framework call would.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 20) { continuation.resume() }
            }
            return .installed
        }
        let started = ContinuousClock.now
        await #expect(throws: TakeTranslationError.timedOut) {
            try await subject.translate(String(repeating: "word ", count: 10_000), from: english, to: french)
        }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func cancellingTheTaskStaysACancellationAndCancelsTheSession() async {
        let cancels = TestCell(0)
        let entered = TestCell(false)
        let subject = translator(cancels: cancels) { _ in
            entered.value = true
            try await Task.sleep(for: .seconds(30))
            return "Late."
        }
        let task = Task { try await subject.translate("Hello.", from: english, to: french) }
        await pollUntil { entered.value }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cancels.value == 1)
    }
}
