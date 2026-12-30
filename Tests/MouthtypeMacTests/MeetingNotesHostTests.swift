import Foundation
import MouthtypeCore
import Testing

@testable import MouthtypeMac

/// Counts the notes calls a fake model gets. The first can be made to run until it is cancelled.
private final class NotesCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _started = 0
    private var _cancelled = 0
    let hangFirst: Bool

    init(hangFirst: Bool = true) { self.hangFirst = hangFirst }

    var started: Int { lock.withLock { _started } }
    var cancelled: Int { lock.withLock { _cancelled } }

    var reply: @Sendable (MeetingNotesPrompt) async throws -> String {
        { _ in
            let number = self.lock.withLock {
                self._started += 1
                return self._started
            }
            if self.hangFirst, number == 1 {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    self.lock.withLock { self._cancelled += 1 }
                    throw error
                }
            }
            return "call \(number)"
        }
    }
}

@MainActor @Suite struct MeetingNotesHostTests {
    private final class Chosen { var level = CleanupLevel.medium }

    private func selection(
        level: CleanupLevel = .medium, downloaded: Bool = true, calls: NotesCalls, idle: Duration = .seconds(600),
        budget: @escaping @Sendable (Int) -> Duration = { _ in .seconds(60) }
    ) -> (CleanupSelection, FakeSmartModel) {
        let chosen = Chosen()
        chosen.level = level
        let thorough = FakeSmartModel(downloaded: downloaded, id: "thorough")
        thorough.notesReply = calls.reply
        thorough.voiceEditOutput = "Edited."
        let selection = CleanupSelection(
            fast: FakeSmartModel(downloaded: true, id: "fast"), thorough: thorough, level: { chosen.level }, budget: budget,
            idleUnloadDelay: idle)
        return (selection, thorough)
    }

    private var prompt: MeetingNotesPrompt { MeetingNotesPrompt.block("Speaker 1: Hello.") }

    private func pause() async { try? await Task.sleep(for: .milliseconds(350)) }

    private func notes(_ selection: CleanupSelection) -> Task<String, Error> {
        let prompt = prompt
        return Task { try await selection.generate(prompt) }
    }

    @Test func theModelIsHeldForTheNotesAndLetGoAfter() async throws {
        let calls = NotesCalls(hangFirst: false)
        let (selection, model) = selection(level: .off, calls: calls)
        selection.holdNotesModel()
        #expect(try await selection.generate(prompt) == "call 1")
        #expect(try await selection.generate(prompt) == "call 2")
        #expect(model.loads == 1 && model.isLoaded)
        selection.releaseNotesModel()
        await pollUntil { model.unloads == 1 }
        #expect(model.downloads == 0)
    }

    @Test(arguments: [CleanupLevel.medium, .light])
    func aDictationThatStartsWhileNotesGenerateGoesFirstAndTheCallIsRunAgain(level: CleanupLevel) async throws {
        let calls = NotesCalls()
        let (selection, _) = selection(calls: calls)
        selection.holdNotesModel()
        let notes = notes(selection)
        await pollUntil { calls.started == 1 }

        selection.recordingStarted(level: level, take: "take")
        await pollUntil { calls.cancelled == 1 }
        await pause()
        // Held back for as long as the take is, not just until the cancelled call settles.
        #expect(calls.started == 1)
        let cleaned = await selection.run(SmartCleanupRequest(text: "keep this take", level: level))
        #expect(cleaned.outcome == .ok)
        await pause()
        #expect(calls.started == 1)

        selection.releasePrewarm(for: "take")
        #expect(try await notes.value == "call 2")
        selection.releaseNotesModel()
    }

    @Test func notesAskedForDuringADictationWaitForIt() async throws {
        let calls = NotesCalls(hangFirst: false)
        let (selection, _) = selection(calls: calls)
        selection.recordingStarted(level: .medium, take: "take")
        await pause()
        selection.holdNotesModel()
        let notes = notes(selection)
        await pause()
        #expect(calls.started == 0)
        selection.releasePrewarm(for: "take")
        #expect(try await notes.value == "call 1")
        selection.releaseNotesModel()
    }

    /// Takes on the Fast model share the GPU with Thorough, so notes don't load it until they are over.
    @Test func notesAskedForDuringAFastDictationDontLoadTheModelUntilItEnds() async throws {
        let calls = NotesCalls(hangFirst: false)
        let (selection, model) = selection(level: .light, calls: calls)
        selection.recordingStarted(level: .light, take: "take")
        await pause()
        selection.holdNotesModel()
        let notes = notes(selection)
        await pause()
        // Everything a take does while it runs: its cleanup, and the level being looked at again after it.
        let ready = await selection.runReady(SmartCleanupRequest(text: "keep this take", level: .light), waitingUpTo: .seconds(5))
        #expect(ready?.result.outcome == .ok)
        selection.levelChanged()
        await pause()
        #expect(model.loadsStarted == 0 && calls.started == 0)
        selection.releasePrewarm(for: "take")
        #expect(try await notes.value == "call 1")
        #expect(model.loads == 1)
        // Still held, so a level that doesn't want it leaves it loaded.
        selection.levelChanged()
        await pause()
        #expect(model.unloads == 0)
        selection.releaseNotesModel()
        await pollUntil { model.unloads == 1 }
    }

    /// The take's cleanup gets its model back even when the call it interrupted is slow to stop.
    @Test func aThoroughTakeDuringNotesStillGetsItsCleanup() async throws {
        let calls = NotesCalls(hangFirst: false)
        let (selection, model) = selection(calls: calls, budget: { _ in .milliseconds(500) })
        let count = calls.reply
        model.notesReply = { prompt in
            let reply = try await count(prompt)
            guard reply == "call 1" else { return reply }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            // Three times the take's budget.
            await Task.detached { try? await Task.sleep(for: .milliseconds(1_500)) }.value
            throw CancellationError()
        }
        selection.holdNotesModel()
        let notes = notes(selection)
        await pollUntil { calls.started == 1 }
        selection.recordingStarted(level: .medium, take: "take")
        let cleaned = await selection.run(SmartCleanupRequest(text: "keep this take", level: .medium))
        #expect(cleaned.outcome == .ok)
        selection.releasePrewarm(for: "take")
        #expect(try await notes.value == "call 2")
        selection.releaseNotesModel()
    }

    @Test func aVoiceEditDoesntWaitForNotes() async throws {
        let calls = NotesCalls()
        let (selection, _) = selection(calls: calls)
        selection.holdNotesModel()
        let notes = notes(selection)
        await pollUntil { calls.started == 1 }
        let edited = await selection.run(VoiceEditRequest(selection: "Some words.", instruction: "Change them."))
        guard case .preview("Edited.", _) = edited else {
            Issue.record("voice edit ended \(edited)")
            return
        }
        #expect(calls.cancelled == 1)
        #expect(try await notes.value == "call 2")
        selection.releaseNotesModel()
    }

    @Test func twoMeetingsTakeTurns() async throws {
        let calls = NotesCalls(hangFirst: false)
        let (selection, _) = selection(calls: calls)
        selection.holdNotesModel()
        let first = notes(selection), second = notes(selection)
        let replies = try await [first.value, second.value]
        #expect(Set(replies) == ["call 1", "call 2"])
        selection.releaseNotesModel()
    }

    @Test func cancellingTheCallerCancelsTheModel() async {
        let calls = NotesCalls()
        let (selection, _) = selection(calls: calls)
        selection.holdNotesModel()
        let notes = notes(selection)
        await pollUntil { calls.started == 1 }
        notes.cancel()
        await #expect(throws: CancellationError.self) { try await notes.value }
        await pause()
        #expect(calls.cancelled == 1 && calls.started == 1)
        selection.releaseNotesModel()
    }

    @Test func aCallPastItsTimeLimitIsCancelledAndSaysSo() async {
        let calls = NotesCalls()
        let (selection, _) = selection(calls: calls)
        selection.holdNotesModel()
        var short = prompt
        short.timeLimit = .milliseconds(100)
        await #expect(throws: MeetingNotesError.timedOut) { try await selection.generate(short) }
        #expect(calls.cancelled == 1 && calls.started == 1)
        selection.releaseNotesModel()
    }

    @Test func withoutTheModelNothingRunsAndNothingIsDownloaded() async {
        let calls = NotesCalls(hangFirst: false)
        let (selection, model) = selection(downloaded: false, calls: calls)
        #expect(selection.notesModelStatus == .missing(failure: nil))
        #expect(selection.notesModelSizeMB == model.downloadSizeMB)
        selection.holdNotesModel()
        await #expect(throws: MeetingNotesError.modelUnavailable) { try await selection.generate(prompt) }
        selection.releaseNotesModel()
        #expect(calls.started == 0 && model.downloads == 0 && model.loads == 0)
        selection.downloadNotesModel()
        await pollUntil { selection.notesModelStatus == .downloaded }
        #expect(model.downloads == 1 && calls.started == 0)
    }
}
