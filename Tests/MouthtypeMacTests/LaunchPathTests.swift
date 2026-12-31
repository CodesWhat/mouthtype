import AppKit
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
import os
@testable import MouthtypeMac

@MainActor @Suite(.timeLimit(.minutes(1))) struct LaunchPathTests {
    private func defaults() -> UserDefaults {
        let name = TestDefaults.name("LaunchPathTests")
        let defaults = TestDefaults.suite(name)!
        return defaults
    }

    @Test func backgroundRegistrationFinishesBeforeADrawPathReturns() async {
        FontRegistry.registerInBackground()
        // Draw paths gate on ensureRegistered, which waits for the background pass instead of reading a half-registered set.
        FontRegistry.ensureRegistered()
        #expect(FontRegistry.registered == FontRegistry.families)
        #expect(Typography.systemaAvailable)
        #expect(NSFont(name: FontRegistry.monoName, size: 9) != nil)
    }

    @Test func theStatusItemStepNeverRegistersFontsOnTheMainThread() async {
        FontRegistry.resetForTesting()
        let delegate = AppDelegate.forTesting()
        var finished = false
        delegate.beginLaunch(finish: { _ in finished = true })
        // Straight after the status item: nothing has registered on main, and the rest of launch hasn't started.
        #expect(!FontRegistry.registeredOnMain)
        #expect(!finished)
        await pollUntil { finished }
        #expect(finished)
        #expect(FontRegistry.registered == FontRegistry.families)
    }

    /// Launch can't run under a test (it takes the shortcuts and the Fn key), so its lines are read from the source. What
    /// they start is covered by MicReadyWiringTests and ScreenLockTakeTests.
    @Test func launchStartsTheWatchForSleepAndScreenLock() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/MouthtypeMac/AppDelegate.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private func continueLaunch("))
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let launch = source[start.upperBound..<end.lowerBound].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(launch.contains("watchForMicInterruptions()"))
        #expect(launch.contains("let screenObserver = ScreenInterruptionObserver()"))
        #expect(launch.contains("screenInterruptions: screenObserver,"))
    }

    /// Read from the source like the lines above. The scrub itself is covered by CrashRecoveryTests.
    @Test func launchScrubsPasswordTakesAsHistoryOpens() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/MouthtypeMac/AppDelegate.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private func continueLaunch("))
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let launch = source[start.upperBound..<end.lowerBound].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(launch.contains("Task { [recovery] in await recovery?.scrubSecureTakes() }"))
    }

    @Test func registrationIsSafeFromOtherThreads() async {
        let results = await withTaskGroup(of: [String].self) { group in
            for _ in 0..<4 { group.addTask { FontRegistry.registerBundledFonts() } }
            var all: [[String]] = []
            for await result in group { all.append(result) }
            return all
        }
        #expect(results.allSatisfy { $0 == FontRegistry.families })
    }

    @Test func settingsModelsStayUnbuiltUntilFirstPresentAndThenGetTheStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let delegate = AppDelegate.forTesting()
        delegate.settingsStore = store
        #expect(!delegate.settingsWindowBuilt)
        let window = delegate.settingsWindow
        #expect(delegate.settingsWindowBuilt)
        #expect(window.model.home.store === store)
        #expect(window.model.stats.store === store)
        #expect(window.model.spellingSuggestions?.store === store)
        #expect(window.model.home.screen != nil, "Home hears of a lock or sleep")
    }

    @Test func aURLDuringLaunchIsQueuedThenReplayedAndALateWindowIsRewired() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let delegate = AppDelegate.forTesting()
        // Something builds the window before launch has a store.
        let window = delegate.settingsWindow
        #expect(window.model.home.store == nil)
        delegate.application(NSApp, open: [URL(string: "mouthtype://record/start")!])
        delegate.application(NSApp, open: [URL(string: "mouthtype://record/stop")!])
        #expect(delegate.pendingOpenCount == 2)
        delegate.settingsStore = store
        delegate.finishLaunch()
        #expect(delegate.launchComplete)
        #expect(delegate.pendingOpenCount == 0)
        #expect(window.model.home.store === store)
        #expect(window.model.stats.store === store)
    }

    private func url() -> [URL] { [URL(string: "mouthtype://record/start")!] }

    @Test func aQuitAfterAQueuedURLWaitsForTheReplayThenRepliesTrueOnce() async {
        let delegate = AppDelegate.forTesting()
        var replies: [Bool] = []
        delegate.application(NSApplication.shared, open: url())
        #expect(delegate.deferQuitForQueuedURLs(sender: NSApplication.shared))
        await withCheckedContinuation { done in
            delegate.replyToTermination = { _, ready in
                replies.append(ready); done.resume()
            }
            #expect(replies.isEmpty)
            delegate.finishLaunch()
        }
        await Task.yield()
        #expect(delegate.pendingOpenCount == 0)
        #expect(replies == [true])
    }

    @Test func anOrdinaryQuitRepliesTrueExactlyOnce() async {
        let delegate = AppDelegate.forTesting()
        let box = ReplyBox()
        delegate.replyToTermination = { _, ready in box.replies.append(ready) }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await replies(1, in: box)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(box.replies == [true])
    }

    @Test func aQuitWithAnEmptyQueueIsImmediate() {
        let delegate = AppDelegate.forTesting()
        #expect(!delegate.deferQuitForQueuedURLs(sender: NSApplication.shared))
    }

    @Test func aQuitThatOutlastsTheDeadlineDropsTheQueueAndRepliesOnce() async {
        let delegate = AppDelegate.forTesting()
        var replies: [Bool] = []
        delegate.quitDeadline = .zero
        delegate.application(NSApplication.shared, open: url())
        await withCheckedContinuation { done in
            delegate.replyToTermination = { _, ready in
                replies.append(ready); done.resume()
            }
            #expect(delegate.deferQuitForQueuedURLs(sender: NSApplication.shared))
        }
        await Task.yield()
        #expect(delegate.pendingOpenCount == 0)
        #expect(replies == [true])
        // A late finishLaunch has nothing held and doesn't reply again.
        delegate.finishLaunch()
        await Task.yield()
        #expect(replies == [true])
    }

    @Test func anAbandonedLaunchDropsTheQueueAndReleasesTheQuit() async {
        let delegate = AppDelegate.forTesting()
        var replies: [Bool] = []
        delegate.application(NSApplication.shared, open: url())
        #expect(delegate.deferQuitForQueuedURLs(sender: NSApplication.shared))
        await withCheckedContinuation { done in
            delegate.replyToTermination = { _, ready in
                replies.append(ready); done.resume()
            }
            delegate.abandonLaunch(reason: "test")
        }
        #expect(delegate.pendingOpenCount == 0)
        #expect(replies == [true])
    }

    @Test func theStoreOpensOffTheMainActorAndLaunchContinuesOnceWithIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(store: store))
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { held.open($0) }
        var outcomes: [StoreOpenOutcome] = []
        delegate.openStoreOffMain { outcomes.append($0) }
        // Back on the main actor with the open still held shut.
        #expect(outcomes.isEmpty)
        #expect(delegate.storeOpenInFlight)
        await pollUntil { held.started }
        #expect(held.started)
        #expect(!held.ranOnMainThread)
        // Main-actor work goes on meanwhile: a URL queues and a window built early has no store yet.
        delegate.application(NSApp, open: url())
        #expect(delegate.pendingOpenCount == 1)
        #expect(delegate.settingsWindow.model.home.store == nil)
        #expect(!delegate.launchComplete)
        #expect(outcomes.isEmpty)
        held.release()
        await pollUntil { !outcomes.isEmpty }
        // Give a second delivery the same chance to land.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.store === store)
        #expect(outcomes.first?.failure == nil)
        #expect(!held.timedOut)
        #expect(held.calls == 1)
        #expect(!delegate.storeOpenInFlight)
    }

    @Test func aFailedOpenStillContinuesLaunchOnceWithNoStore() async {
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(failure: "disk I/O error"))
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { held.open($0) }
        var outcomes: [StoreOpenOutcome] = []
        delegate.openStoreOffMain { outcomes.append($0) }
        #expect(outcomes.isEmpty)
        held.release()
        await pollUntil { !outcomes.isEmpty }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.store == nil)
        #expect(outcomes.first?.failure == "disk I/O error")
        #expect(!held.timedOut)
        #expect(!held.ranOnMainThread)
    }

    @Test func aQuitDuringTheOpenWaitsForItThenRepliesOnceAfterLaunchContinues() async {
        let held = HeldStoreOpen(outcome: StoreOpenOutcome())
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { held.open($0) }
        var events: [String] = []
        delegate.openStoreOffMain { _ in events.append("launch") }
        await withCheckedContinuation { done in
            delegate.replyToTermination = { _, ready in
                events.append("reply \(ready)"); done.resume()
            }
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
            // Asked again while it waits: still one reply.
            #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
            #expect(events.isEmpty)
            held.release()
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(events == ["launch", "reply true"])
        #expect(!held.timedOut)
    }

    /// Waits for `count` replies with its own bound, so a quit that is never answered fails the test instead of hanging it.
    private func replies(_ count: Int, in box: ReplyBox, within limit: Duration = .seconds(30)) async {
        await pollUntil(deadline: limit) { box.replies.count >= count }
    }

    @Test func aQuitOutwaitsAStuckOpenOnlyUntilTheDeadlineAndALateOpenChangesNothing() async {
        // Held far past this test's own bound: only the deadline can answer the quit.
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(), patience: .seconds(20))
        defer { held.release() }
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { held.open($0) }
        delegate.storeQuitDeadline = .milliseconds(50)
        let box = ReplyBox()
        var launches = 0
        delegate.replyToTermination = { _, ready in box.replies.append(ready) }
        delegate.openStoreOffMain { _ in launches += 1 }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        #expect(box.replies.isEmpty)
        await replies(1, in: box)
        #expect(box.replies == [true])
        #expect(delegate.storeOpenInFlight)
        #expect(launches == 0)
        // The open comes back after the quit was answered: no second reply and no launch on the way out.
        held.release()
        await pollUntil { !delegate.storeOpenInFlight }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!delegate.storeOpenInFlight)
        #expect(box.replies == [true])
        #expect(launches == 0)
        #expect(!held.timedOut)
    }

    @Test func theQueuedURLDeadlineDuringAStuckOpenStillEndsInOneReply() async {
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(), patience: .seconds(20))
        defer { held.release() }
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { held.open($0) }
        delegate.quitDeadline = .milliseconds(20)
        delegate.storeQuitDeadline = .milliseconds(50)
        let box = ReplyBox()
        delegate.replyToTermination = { _, ready in box.replies.append(ready) }
        delegate.openStoreOffMain { _ in }
        delegate.application(NSApplication.shared, open: url())
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await replies(1, in: box)
        #expect(box.replies == [true])
        #expect(delegate.pendingOpenCount == 0)
        #expect(delegate.storeOpenInFlight)
        held.release()
        await pollUntil { !delegate.storeOpenInFlight }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(box.replies == [true])
    }

    @Test func aDeadlineDuringAQuarantineWaitsForItToFinishThenRepliesOnce() async {
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(), patience: .seconds(20), quarantines: true)
        defer { held.releaseQuarantine(); held.release() }
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { held.open($0) }
        delegate.storeQuitDeadline = .milliseconds(30)
        let box = ReplyBox()
        delegate.replyToTermination = { _, ready in box.replies.append(ready) }
        delegate.openStoreOffMain { _ in }
        await pollUntil { held.started }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        // Well past the deadline, with the files still moving: no reply yet.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(box.replies.isEmpty)
        held.releaseQuarantine()
        await replies(1, in: box)
        #expect(box.replies == [true])
        #expect(delegate.storeOpenInFlight)
        held.release()
        await pollUntil { !delegate.storeOpenInFlight }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(box.replies == [true])
    }

    @Test func aQuitWithdrawnAfterTheOpenSkippedItsQuarantineRunsTheOpenAgain() async {
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(failure: "skipped"), patience: .seconds(20))
        defer { held.release() }
        let seen = OSAllocatedUnfairLock<[StoreOpenActivity]>(initialState: [])
        let delegate = AppDelegate.forTesting()
        let opens = OSAllocatedUnfairLock(initialState: 0)
        delegate.openStore = { activity in
            seen.withLock { $0.append(activity) }
            if opens.withLock({
                $0 += 1; return $0
            }) > 1 {
                return StoreOpenOutcome(quarantinedTo: URL(fileURLWithPath: "/tmp/moved"))
            }
            return held.open(activity)
        }
        delegate.storeQuitDeadline = .milliseconds(30)
        // The quit is committed when the app asks the updater whether it may go ahead; that is the moment the stuck open
        // reaches its quarantine step, so it is refused. The updater then says no, which cancels the quit.
        delegate.appUpdater = AppUpdater(
            driver: nil,
            activity: {
                if let activity = seen.withLock({ $0.first }), activity.state == .quitCommitted {
                    #expect(!activity.beginQuarantine())
                    held.release()
                }
                return .recovering
            })
        delegate.appUpdater.updateWillRelaunch()
        let box = ReplyBox()
        delegate.replyToTermination = { _, ready in box.replies.append(ready) }
        var finished: [StoreOpenOutcome] = []
        delegate.openStoreOffMain { finished.append($0) }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await replies(1, in: box)
        #expect(box.replies == [false])
        await pollUntil { !finished.isEmpty }
        #expect(opens.withLock { $0 } == 2)
        #expect(finished.count == 1)
        #expect(finished.first?.quarantinedTo != nil)
        #expect(!delegate.storeOpenInFlight)
    }

    @Test func anOpenThatSkippedItsQuarantineWhileTheQuitIsStillCommittedRunsAgainOnceTheQuitIsWithdrawn() async {
        let held = HeldStoreOpen(outcome: StoreOpenOutcome(failure: "skipped"), patience: .seconds(20))
        defer { held.release() }
        let seen = OSAllocatedUnfairLock<[StoreOpenActivity]>(initialState: [])
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let delegate = AppDelegate.forTesting()
        delegate.openStore = { activity in
            seen.withLock { $0.append(activity) }
            if opens.withLock({
                $0 += 1; return $0
            }) > 1 {
                return StoreOpenOutcome(quarantinedTo: URL(fileURLWithPath: "/tmp/moved"))
            }
            return held.open(activity)
        }
        var finished: [StoreOpenOutcome] = []
        delegate.openStoreOffMain { finished.append($0) }
        await pollUntil { !seen.withLock { $0.isEmpty } }
        guard let activity = seen.withLock({ $0.first }) else { Issue.record("open never started"); return }
        // The deadline committed the quit and a draft prompt is up; the open reaches its quarantine and is refused.
        #expect(activity.commitQuit())
        #expect(!activity.beginQuarantine())
        held.release()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(finished.isEmpty)
        #expect(opens.withLock { $0 } == 1)
        // Keep Editing.
        activity.withdrawQuit()
        await pollUntil { !finished.isEmpty }
        #expect(opens.withLock { $0 } == 2)
        #expect(finished.count == 1)
        #expect(finished.first?.quarantinedTo != nil)
        #expect(!delegate.storeOpenInFlight)
    }

    @Test func aQuitCancelledDuringAnUpdateInstallUnblocksNewWork() {
        let delegate = AppDelegate.forTesting()
        var activity = UpdateActivity.recovering
        delegate.appUpdater = AppUpdater(driver: nil, activity: { activity })
        delegate.appUpdater.updateWillRelaunch()
        #expect(delegate.appUpdater.blocksNewWork && !delegate.appUpdater.allowsTermination)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(!delegate.appUpdater.blocksNewWork && delegate.appUpdater.installDeferred)
        activity = .idle
        #expect(delegate.appUpdater.allowsTermination)
    }

    @Test func aRetriedInstallCannotQuitThroughBusyWork() {
        let delegate = AppDelegate.forTesting()
        var activity = UpdateActivity.idle
        delegate.appUpdater = AppUpdater(driver: nil, activity: { activity })
        delegate.appUpdater.updateWillRelaunch()
        delegate.appUpdater.installWasDeferred()
        activity = .fileTranscription
        delegate.appUpdater.installWillProceed()
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(!delegate.appUpdater.blocksNewWork && delegate.appUpdater.installDeferred)
    }

    @Test func aHeldQuitCancelledDuringAnUpdateInstallUnblocksNewWork() async {
        let delegate = AppDelegate.forTesting()
        var replies: [Bool] = []
        delegate.appUpdater = AppUpdater(driver: nil, activity: { .recovering })
        delegate.application(NSApplication.shared, open: url())
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        delegate.appUpdater.updateWillRelaunch()
        await withCheckedContinuation { done in
            delegate.replyToTermination = { _, ready in
                replies.append(ready); done.resume()
            }
            delegate.abandonLaunch(reason: "test")
        }
        #expect(replies == [false])
        #expect(!delegate.appUpdater.blocksNewWork && delegate.appUpdater.installDeferred)
    }

    @Test func burstsOfRefreshRequestsRunOnce() async {
        let defaults = defaults()
        let model = SettingsModel(defaults: defaults)
        let before = model.refreshCount
        for _ in 0..<20 { model.scheduleRefresh() }
        #expect(model.refreshCount == before)
        await pollUntil { model.refreshCount != before }
        // The burst is one refresh: give any extra one the same chance to land.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.refreshCount == before + 1)
    }

    @Test func anImmediateRefreshCoversAPendingRequest() async {
        let defaults = defaults()
        let model = SettingsModel(defaults: defaults)
        let before = model.refreshCount
        model.scheduleRefresh()
        model.refresh()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.refreshCount == before + 1)
    }

    @Test func fontFamiliesAreListedOnceUntilTheFontSetChanges() {
        FontFamilyCache.invalidate()
        let start = FontFamilyCache.loads
        let first = FontFamilyCache.families()
        #expect(FontFamilyCache.families() == first)
        #expect(FontFamilyCache.loads == start + 1)
        NotificationCenter.default.post(name: Notification.Name("NSFontSetChangedNotification"), object: nil)
        _ = FontFamilyCache.families()
        #expect(FontFamilyCache.loads == start + 2)
    }
}

/// A store open the test holds shut. It gives up after `patience`, so a launch that runs it on the main thread fails
/// its expectations instead of hanging the suite.
private final class HeldStoreOpen: Sendable {
    private struct State {
        var calls = 0
        var ranOnMainThread = false
        var timedOut = false
    }

    private let gate = DispatchSemaphore(value: 0)
    private let quarantineGate = DispatchSemaphore(value: 0)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let outcome: StoreOpenOutcome
    private let patience: DispatchTimeInterval
    private let quarantines: Bool

    /// With `quarantines`, the open first sits inside the quarantine step until `releaseQuarantine()`.
    init(outcome: StoreOpenOutcome, patience: DispatchTimeInterval = .seconds(2), quarantines: Bool = false) {
        self.outcome = outcome
        self.patience = patience
        self.quarantines = quarantines
    }

    var started: Bool { state.withLock { $0.calls > 0 } }
    var calls: Int { state.withLock { $0.calls } }
    var ranOnMainThread: Bool { state.withLock { $0.ranOnMainThread } }
    var timedOut: Bool { state.withLock { $0.timedOut } }

    func open(_ activity: StoreOpenActivity) -> StoreOpenOutcome {
        let onMain = Thread.isMainThread
        let quarantining = quarantines && activity.beginQuarantine()
        state.withLock {
            $0.calls += 1
            $0.ranOnMainThread = onMain
        }
        if quarantining {
            if quarantineGate.wait(timeout: .now() + patience) == .timedOut { state.withLock { $0.timedOut = true } }
            activity.endQuarantine()
        }
        if gate.wait(timeout: .now() + patience) == .timedOut { state.withLock { $0.timedOut = true } }
        return outcome
    }

    func release() { gate.signal() }
    func releaseQuarantine() { quarantineGate.signal() }
}

@MainActor private final class ReplyBox {
    var replies: [Bool] = []
}

@Suite struct PhrasesHealthTests {
    @Test func aTakeReadsThePhrasesOnlyWhenTheFileChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phrases-snippets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("phrases.json")
        let phrases = FilePhrases(url: url)
        #expect(phrases.snippets().isEmpty)
        #expect(phrases.snippets().isEmpty)
        #expect(phrases.snippetReads.withLock { $0 } == 1)
        try phrases.save(original: nil, phrase: Snippet(trigger: "my email", expansion: "a@b.co"))
        let saved = phrases.snippets()
        #expect(saved.count == 1)
        #expect(phrases.snippets() == saved)
        #expect(phrases.snippetReads.withLock { $0 } == 2)
        // A file broken by hand keeps the last good list and is not re-read until it changes again.
        try Data("not json at all".utf8).write(to: url)
        #expect(phrases.snippets() == saved)
        #expect(phrases.snippets() == saved)
        #expect(phrases.snippetReads.withLock { $0 } == 3)
    }

    @Test func theFileIsReadAgainOnlyWhenItChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phrases-health-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("phrases.json")
        let phrases = FilePhrases(url: url)
        #expect(phrases.healthError() == nil)
        #expect(phrases.healthError() == nil)
        #expect(phrases.healthReads.withLock { $0 } == 1)
        try Data("not json".utf8).write(to: url)
        #expect(phrases.healthError() != nil)
        #expect(phrases.healthError() != nil)
        #expect(phrases.healthReads.withLock { $0 } == 2)
        try Data("[]\n".utf8).write(to: url)
        #expect(phrases.healthError() == nil)
        #expect(phrases.healthReads.withLock { $0 } == 3)
    }
}
