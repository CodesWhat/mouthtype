// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import ApplicationServices
import Foundation
import MouthtypeTestSupport
import Testing
import MouthtypeCore
@testable import MouthtypeMac

private func text(_ s: String) -> PasteboardRepresentation {
    PasteboardRepresentation(type: "public.utf8-plain-text", data: Data(s.utf8))
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int
    init(_ count: Int) { self.count = count }
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@MainActor
private final class FakePasteboard: PasteboardAccess {
    var changeCount = 0
    var contents = PasteboardSnapshot(items: [])
    var writes: [(text: String, markers: [String])] = []
    var snapshots = 0
    var publishedText: String? {
        guard let value = contents.items.first?.first(where: { $0.type == "public.utf8-plain-text" }) else { return nil }
        return String(data: value.data, encoding: .utf8)
    }
    /// The callback of the promise now on the pasteboard, as the system would run it.
    var onRead: (@Sendable () -> Void)?

    func currentString() -> String? { publishedText }

    func snapshot() -> PasteboardSnapshot {
        snapshots += 1
        return contents
    }

    /// What the last bounded read was told it could spend.
    var limitsSeen: PasteboardSnapshotLimits?
    /// Parks the bounded read until the test opens it, as a source app that is slow to hand over its data would.
    var snapshotGate: SnapshotGate?
    /// Replaces what the bounded read reports, to stand in for a timeout.
    var forcedOutcome: PasteboardSnapshotOutcome?
    /// From this bounded read on (1 is the first), the provider hangs: a real off-main read that blocks until `releaseHang`
    /// and is cut off by the budget, as a stuck lazy provider would be.
    var hangFromRead: Int?
    let releaseHang = DispatchSemaphore(value: 0)
    private(set) var boundedReads = 0
    /// Runs as each bounded read starts, with its 1-based number.
    var onBoundedRead: ((Int) -> Void)?

    func snapshot(limits: PasteboardSnapshotLimits) async -> PasteboardSnapshotOutcome {
        limitsSeen = limits
        boundedReads += 1
        onBoundedRead?(boundedReads)
        if let hangFromRead, boundedReads >= hangFromRead {
            let release = releaseHang
            return await BoundedBackgroundRead.run(budget: limits.budget, timedOut: PasteboardSnapshotOutcome.timedOut) { _ in
                _ = release.wait(timeout: .now() + 30)
                return .snapshot(PasteboardSnapshot(items: []))
            }
        }
        // What the read saw is what was there when it started, however long the wait that follows.
        let taken = snapshot()
        await snapshotGate?.wait()
        if let forcedOutcome { return forcedOutcome }
        return taken.byteCount > limits.maxBytes ? .tooLarge : .snapshot(taken)
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        contents = snapshot
        changeCount += 1
    }

    func write(_ string: String, markers: [String]) {
        writes.append((string, markers))
        contents = PasteboardSnapshot(items: [[text(string)] + markers.map { PasteboardRepresentation(type: $0, data: Data()) }])
        changeCount += 1
    }

    func writePromise(_ string: String, markers: [String], onRead: @escaping @Sendable () -> Void) {
        write(string, markers: markers)
        self.onRead = onRead
    }

    /// No test here lists an app for formatting, so a formatted write is a bug.
    func writePromise(_ formatted: FormattedPaste, markers: [String], onRead: @escaping @Sendable () -> Void) {
        Issue.record("an unlisted app got a formatted paste")
    }

    /// Something reads the promised text.
    func read() { onRead?() }

    func externalCopy(_ string: String) {
        contents = PasteboardSnapshot(items: [[text(string)]])
        changeCount += 1
    }
}

/// Holds a read until the test lets it go.
@MainActor
private final class SnapshotGate {
    private(set) var parked = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        parked = true
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class FakePoster: PasteEventPosting {
    var posts = 0
    var keyCodes: [CGKeyCode] = []
    var targetPIDs: [pid_t?] = []
    var succeeds = true
    /// What the clipboard held when the paste event went out.
    var onPost: (() -> Void)?
    var returns: [pid_t?] = []
    var sentChords: [SendChord] = []
    var onReturn: (() -> Void)?

    func postReturn(chord: SendChord, targetPID: pid_t?) -> Bool {
        sentChords.append(chord)
        onReturn?()
        returns.append(targetPID)
        return true
    }

    func postPaste(keyCode: CGKeyCode, targetPID: pid_t?) -> Bool {
        targetPIDs.append(targetPID)
        return postPaste(keyCode: keyCode)
    }

    func postPaste(keyCode: CGKeyCode) -> Bool {
        posts += 1
        keyCodes.append(keyCode)
        onPost?()
        return succeeds
    }
}

@MainActor
private final class FakeKeys: PasteKeyResolving {
    var code: CGKeyCode? = 9
    /// Runs when the paste key is resolved: after the clipboard was saved, before the chord.
    var onResolve: (() -> Void)?
    func pasteKeyCode() -> CGKeyCode? {
        onResolve?()
        return code
    }
}

@MainActor
private final class FakeFocus: FocusReading {
    var current = FocusSnapshot(pid: 100, bundleID: "com.example.app", appName: "Example")
    var before: TextBeforeCursor = .unknown
    var isSecureInputEnabled = false
    var beforeReads = 0
    var afterBeforeRead: (() -> Void)?
    var afterFieldRead: (() -> Void)?
    /// What the field reads as on each call, the last one repeating. Empty reads as unreadable.
    var readings: [FieldReading] = []
    var reads = 0
    var snapshots = 0
    var rechecks = 0
    /// What the cheap recheck reports when it should disagree with the full snapshot.
    var recheckResult: FocusSnapshot?
    var contexts = 0
    var context: InsertionContext? = InsertionContext(before: "Hello", after: "")

    var lockScreenElements: [FocusedElement] = []
    func isLockScreenField(_ element: FocusedElement) -> Bool { lockScreenElements.contains(element) }

    var onSnapshot: (() -> Void)?
    func snapshot() -> FocusSnapshot {
        snapshots += 1
        onSnapshot?()
        return current
    }

    var onRecheck: (() -> Void)?
    func recheck() -> FocusSnapshot { rechecks += 1; onRecheck?(); return recheckResult ?? current }

    /// The read-back's cheap check: no role, ownership or window title, so not a snapshot.
    var probes = 0
    func probe() -> FocusProbe {
        probes += 1
        return FocusProbe(pid: current.pid, element: current.element, isSecure: current.isSecure)
    }

    /// The frontmost app alone, which takes no Accessibility call and so isn't a snapshot.
    var applicationReads = 0
    func snapshotApplication() -> FocusSnapshot {
        applicationReads += 1
        return FocusSnapshot(pid: current.pid, bundleID: current.bundleID, appName: current.appName)
    }

    func insertionContext(of element: FocusedElement) -> InsertionContext? { contexts += 1; return context }

    func readField(of element: FocusedElement) -> FieldReading {
        defer { afterFieldRead?() }
        defer { reads += 1 }
        guard !readings.isEmpty else { return FieldReading() }
        return readings[min(reads, readings.count - 1)]
    }

    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor {
        beforeReads += 1
        afterBeforeRead?()
        return before
    }
}

private func element(_ pid: pid_t) -> FocusedElement {
    FocusedElement(AXUIElementCreateApplication(pid))
}

@MainActor
private final class TestClock {
    var instant = ContinuousClock.now
    /// A wall clock the inserter never sees; tests move it to prove the deadlines don't follow it.
    var wall = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { instant = instant + .seconds(seconds) }
}

@MainActor
private final class InputCounter {
    var value: UInt64? = 0
}

@MainActor
private final class BatchPauses {
    var observe: ((TimeInterval) -> Void)?
    func pause(_ delay: TimeInterval) async {
        observe?(delay)
        await Task.yield()
    }
}

/// Holds the read-back's sleeps until the test opens it, so a verdict can be pending on purpose.
@MainActor
private final class VerifyGate {
    var closed = false
    /// Holds the unconfirmed-send delay, apart from the read-back's sleeps.
    var delayClosed = false
    /// Parks the next read-back sleep only, then opens. The receipt settle (0.2s) is also one of the read-back's gaps,
    /// so a gate that stays closed would stall a delivery waiting on the previous paste as well.
    var parksOneSleep = false
    var parkedCount: Int { waiters.count }
    var delayParkedCount: Int { delayWaiters.count }
    /// Sees every sleep before it's held or passed, so a test can change the world at a chosen moment.
    var onSleep: ((TimeInterval) -> Void)?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var delayWaiters: [CheckedContinuation<Void, Never>] = []
    private static let delays: Set<TimeInterval> = {
        var previous = 0.0
        var out = Set<TimeInterval>()
        for offset in TextInserter.verifyOffsets {
            out.insert(offset - previous)
            previous = offset
        }
        return out
    }()

    func pass(_ delay: TimeInterval) async {
        onSleep?(delay)
        if delay == TextInserter.unconfirmedSendDelay || delay == TextInserter.unconfirmedSendPoll {
            guard delayClosed else { return }
            await withCheckedContinuation { delayWaiters.append($0) }
            return
        }
        guard closed, Self.delays.contains(delay) else { return }
        if parksOneSleep { closed = false; parksOneSleep = false }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        openVerification()
        openDelay()
    }

    func openVerification() {
        closed = false
        let held = waiters
        waiters = []
        held.forEach { $0.resume() }
    }

    func openDelay() {
        delayClosed = false
        let held = delayWaiters
        delayWaiters = []
        held.forEach { $0.resume() }
    }
}

@MainActor
private struct Rig {
    let input = InputCounter()
    let clock = TestClock()
    let pasteboard = FakePasteboard()
    let poster = FakePoster()
    let focus = FakeFocus()
    let keys = FakeKeys()
    let pending = Pending()
    let pauses = BatchPauses()
    let gate = VerifyGate()
    let trust = Trust()
    let inserter: TextInserter

    /// The Accessibility grant, granted unless a test takes it away, so no test reads this Mac's own.
    final class Trust {
        var granted = true
    }

    final class Pending {
        /// Every delay ever scheduled, in order.
        var delays: [TimeInterval] = []
        var works: [@MainActor () -> Void] = []
        private var waiting: [(delay: TimeInterval, work: @MainActor () -> Void)] = []

        func add(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
            delays.append(delay)
            works.append(work)
            waiting.append((delay, work))
        }

        @MainActor func runAll() {
            let current = waiting
            works = []
            waiting = []
            current.forEach { $0.work() }
        }

        /// Fires only the earliest timer scheduled for `delay`, then runs `after`.
        @MainActor func runFirst(_ delay: TimeInterval, after: () -> Void) {
            guard let index = waiting.firstIndex(where: { $0.delay == delay }) else { return }
            let due = waiting.remove(at: index)
            works = waiting.map(\.work)
            due.work()
            after()
        }

        /// Fires what was scheduled for `delay`, as if that much time had passed.
        @MainActor func run(_ delay: TimeInterval) {
            let due = waiting.filter { $0.delay == delay }
            waiting.removeAll { $0.delay == delay }
            works = waiting.map(\.work)
            due.forEach { $0.work() }
        }
    }

    init(
        restrictedToPID: pid_t? = nil, chunks: Bool = false, sendsReturn: @escaping @MainActor (String) -> Bool = { _ in false },
        sendChord: @escaping @MainActor () -> SendChord = { .returnKey }, gated: Bool = false,
        observeBoundary: @escaping @MainActor (PasteBoundaryDiagnostic) -> Void = { _ in }, advancesSleepClock: Bool = false,
        reader: (any FocusReading)? = nil, snapshotLimits: PasteboardSnapshotLimits = .standard
    ) {
        let pauses = pauses
        let gate = gate
        gate.closed = gated
        gate.delayClosed = gated
        let pending = pending
        let clock = clock
        let input = input
        let trust = trust
        inserter = TextInserter(
            focus: reader ?? focus, pasteboard: pasteboard, poster: poster, keys: keys,
            schedule: { delay, work in
                pending.add(delay, work)
            },
            sleep: { delay in
                await gate.pass(delay)
                if chunks { await pauses.pause(delay) }
                if advancesSleepClock { await clock.advance(delay) }
            }, now: { clock.instant }, inputGeneration: { input.value },
            restrictedToPID: restrictedToPID, chunkedPaste: { _ in chunks }, sendsReturn: sendsReturn, sendChord: sendChord, observeBoundary: observeBoundary,
            snapshotLimits: snapshotLimits, isTrusted: { trust.granted })
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct TextInserterTests {
    /// A delivery after the cleanup's context read: one full snapshot, two cheap rechecks, a fresh text-before-cursor read.
    private func primed(_ rig: Rig, bundleID: String = "com.example.app") {
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: bundleID, element: element(100))
        rig.focus.before = .character("o")
        rig.focus.readings = [FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))]
        rig.inserter.observeVerification { _ in }
    }

    @Test func aDeliveryAfterTheCleanupReadMakesFewerAccessibilityCalls() async {
        let rig = Rig()
        primed(rig)
        _ = rig.inserter.insertionContext()
        let result = await rig.inserter.deliver("world", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste)
        #expect(result.finalText == " world")
        #expect(rig.focus.snapshots == 1 && rig.focus.rechecks == 2)
        #expect(rig.focus.beforeReads == 1 && rig.focus.reads == 1 && rig.focus.contexts == 1)
    }

    @Test func withoutACleanupReadDeliverReadsTheTextBeforeTheCursorItself() async {
        let rig = Rig()
        primed(rig)
        let result = await rig.inserter.deliver("world", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && result.finalText == " world")
        #expect(rig.focus.snapshots == 1 && rig.focus.rechecks == 1 && rig.focus.beforeReads == 1)
    }

    @Test func aFieldEditedAfterTheCleanupReadIsReadFreshBeforeInsertion() async {
        let rig = Rig()
        primed(rig)
        _ = rig.inserter.insertionContext()
        // Changed with no key or click, so the input count is the same as at the cleanup read.
        rig.focus.before = .character(" ")
        let result = await rig.inserter.deliver("world", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(rig.focus.beforeReads == 1)
        #expect(result.finalText == "world")
    }

    @Test(arguments: [false, true]) func aLightRecheckThatSawSecureOrAnotherOwnerStandsOverTheFullSnapshot(owner: Bool) async {
        let rig = Rig()
        primed(rig)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        var light = rig.focus.current
        if owner { light.focusedOwnerPID = 101; light.focusedApplicationPID = 101 } else { light.isSecure = true }
        rig.focus.recheckResult = light
        // The full snapshot's secure and ancestry reads failed, so it looks fine.
        let result = await rig.inserter.deliver("keep this", startFocus: nil)
        #expect(rig.poster.posts == 0 && !rig.inserter.isRestorePending)
        #expect(result.method == (owner ? .clipboardOnly : .none))
        if !owner { #expect(result.outcome == .secureDiscard) }
        #expect(rig.focus.snapshots == 2)
    }

    @Test func noReadBackListenerMeansNoBaselineRead() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))]
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.method == .paste)
        #expect(rig.focus.reads == 0)
    }

    @Test func noAccessibilityElementOnEitherSideStillPastes() async {
        let rig = Rig()
        primed(rig, bundleID: "com.apple.Terminal")
        rig.focus.current.element = nil
        let result = await rig.inserter.deliver("world", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste)
        #expect(rig.focus.reads == 0 && rig.focus.beforeReads == 0)
        // The recheck still reads the focused element, finds none, and keeps to app identity.
        #expect(rig.focus.snapshots == 1 && rig.focus.rechecks == 1)
    }

    @Test(arguments: [false, true]) func anElementThatAppearsAfterNoneWasReadStopsThePaste(secure: Bool) async {
        let rig = Rig()
        primed(rig, bundleID: "com.apple.Terminal")
        rig.focus.current.element = nil
        rig.keys.onResolve = {
            rig.keys.onResolve = nil
            rig.focus.current.element = element(101)
            rig.focus.current.isSecure = secure
        }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(result.method == .none)
        if secure {
            #expect(result.outcome == .secureDiscard)
        } else {
            #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
            #expect(DeliveryCard.forDelivery(result, transcript: "world")?.kind == .pasteFailed)
        }
    }

    /// The start snapshot is whatever `rig.focus.current` is at delivery; the light recheck then answers `light`.
    private func lightRead(_ rig: Rig, element: FocusedElement? = nil, failed: Bool = false, secure: Bool = false) -> FocusSnapshot {
        var read = rig.focus.current
        read.element = element
        read.lookupFailed = failed
        read.isSecure = secure
        return read
    }

    @Test func aLightReadThatSeesTheTransitionStandsWhenTheFullReadTimesOut() async {
        let rig = Rig()
        primed(rig)
        rig.focus.current.element = nil
        rig.focus.recheckResult = lightRead(rig, element: element(101))
        // The full read finds no element and says its lookup failed, which on its own looks like the start.
        rig.focus.onSnapshot = { if rig.focus.snapshots >= 2 { rig.focus.current.lookupFailed = true } }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(rig.focus.snapshots == 2)
    }

    @Test func aKeyUpFieldStillCountsWhenDeliverysFirstLookupTimedOut() async {
        let rig = Rig()
        primed(rig)
        let keyUp = rig.focus.current
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        // The user moved to another field of the same app; the pre-paste read is the first to see it.
        rig.focus.recheckResult = lightRead(rig, element: element(101))
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: keyUp, take: nil)
        #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
        #expect(DeliveryCard.forDelivery(result, transcript: "world")?.kind == .pasteFailed)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
    }

    @Test func aKeyUpFieldThatTheRecheckFindsAgainStillPastes() async {
        let rig = Rig()
        primed(rig)
        let keyUp = rig.focus.current
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.recheckResult = lightRead(rig, element: keyUp.element)
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: keyUp, take: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
    }

    @Test func aKeyUpFieldThePreviousPasteWaitFindsAgainStillPastes() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        primed(rig)
        let keyUp = rig.focus.current
        _ = await rig.inserter.deliver("first", startFocus: nil)
        // The second delivery's first lookup times out; the post-wait snapshot finds the key-up field.
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        var released = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !released {
                released = true
                rig.pasteboard.read()
                rig.focus.current = keyUp
            }
        }
        let result = await rig.inserter.deliver("second", startFocus: nil, releaseFocus: keyUp, take: nil)
        // The wait really ran and was released, so the key-up field came from the post-wait read and not from the recheck.
        #expect(released)
        #expect(result.method == .paste && rig.poster.posts == 2)
    }

    @Test func aKeyUpFieldTheRecheckFindsAgainStillPastesEveryPartOfASplitPaste() async {
        let rig = Rig(chunks: true)
        defer { rig.inserter.cancelVerification() }
        primed(rig)
        let keyUp = rig.focus.current
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.onRecheck = { rig.focus.current = keyUp }
        let passage = String(repeating: "word ", count: 600)
        let count = PasteChunks.parts(passage)?.count ?? 0
        #expect(count > 1)
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        let result = await rig.inserter.deliver(passage, startFocus: nil, releaseFocus: keyUp, take: nil)
        #expect(rig.poster.posts == count && result.method == .paste)
    }

    @Test func aTakeStartedInAnotherFieldDoesNotReturnIntoTheKeyUpFieldTheRecheckFound() async {
        let rig = Rig(sendsReturn: { _ in true })
        defer { rig.inserter.cancelVerification() }
        primed(rig)
        let keyUp = rig.focus.current
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(101))
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.recheckResult = lightRead(rig, element: keyUp.element)
        let result = await rig.inserter.deliver("world", startFocus: start, releaseFocus: keyUp, take: nil)
        #expect(result.method == .paste && result.focusMoved && result.startTargetKnown)
        rig.inserter.armReturn(after: result)
        rig.pasteboard.read()
        #expect(rig.poster.returns.isEmpty && rig.inserter.unconfirmedSend == nil)
    }

    @Test func aWindowTitleTheTimedOutStartNeverReadDoesNotStopASplitPaste() async {
        let rig = Rig(chunks: true)
        defer { rig.inserter.cancelVerification() }
        primed(rig)
        var keyUp = rig.focus.current
        keyUp.windowTitle = "Draft"
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.onRecheck = { rig.focus.current = keyUp }
        let passage = String(repeating: "word ", count: 600)
        let count = PasteChunks.parts(passage)?.count ?? 0
        #expect(count > 1)
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        let result = await rig.inserter.deliver(passage, startFocus: nil, releaseFocus: keyUp, take: nil)
        #expect(rig.poster.posts == count && result.method == .paste)
    }

    @Test func aFullReadThatFindsAnotherFieldAfterAnInconclusiveLightReadPastesNothing() async {
        let rig = Rig()
        primed(rig)
        let keyUp = rig.focus.current
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        // The light read answers nothing and Secure Input is on, so the bounded full read runs and sees another field.
        rig.focus.onRecheck = { rig.focus.isSecureInputEnabled = true }
        rig.focus.onSnapshot = {
            if rig.focus.snapshots >= 2 {
                rig.focus.isSecureInputEnabled = false
                rig.focus.current.element = element(101)
                rig.focus.current.lookupFailed = false
            }
        }
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: keyUp, take: nil)
        #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
    }

    @Test func aKeyUpFieldTheRecheckCannotReadAgainStillPastesOnAMatchingApp() async {
        let rig = Rig()
        primed(rig)
        let keyUp = rig.focus.current
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        // Every read times out, including the recheck: nothing contradicts the app, so the paste goes ahead.
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: keyUp, take: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
    }

    @Test func aSecureFieldTheLightReadSawStandsWhenTheFullReadTimesOut() async {
        let rig = Rig()
        primed(rig)
        rig.focus.recheckResult = lightRead(rig, element: rig.focus.current.element, secure: true)
        rig.focus.onSnapshot = {
            if rig.focus.snapshots >= 2 { rig.focus.current.isSecure = false; rig.focus.current.readsFailed = true }
        }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .secureDiscard && rig.poster.posts == 0)
    }

    @Test func aLookupThatTimesOutWhileSecureInputTurnsOnPastesNothing() async {
        let rig = Rig()
        primed(rig)
        rig.focus.current.element = nil
        rig.focus.recheckResult = lightRead(rig, failed: true)
        rig.focus.onRecheck = { rig.focus.isSecureInputEnabled = true }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .secureDiscard && result.secureInputBlocked)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
    }

    @Test func noElementThenAFailedLookupPastesOnAppIdentity() async {
        let rig = Rig()
        primed(rig, bundleID: "com.apple.Terminal")
        rig.focus.current.element = nil
        rig.focus.recheckResult = lightRead(rig, failed: true)
        let result = await rig.inserter.deliver("world", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
        // A failed lookup is not evidence of anything, so it costs no second read.
        #expect(rig.focus.snapshots == 1)
    }

    @Test(arguments: [false, true]) func aStartWhoseLookupFailedIsNotMovedByAnElementAppearing(secure: Bool) async {
        let rig = Rig()
        primed(rig, bundleID: "com.apple.Terminal")
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.recheckResult = lightRead(rig, element: element(101), secure: secure)
        let result = await rig.inserter.deliver("world", startFocus: nil)
        rig.inserter.cancelVerification()
        if secure {
            #expect(result.outcome == .secureDiscard && rig.poster.posts == 0)
        } else {
            #expect(result.method == .paste && rig.poster.posts == 1)
        }
    }

    @Test func aLightReadThatCouldNotFinishItsSecureStatusPastesNothing() async {
        let rig = Rig()
        primed(rig)
        var light = lightRead(rig, element: rig.focus.current.element)
        light.secureUnread = true
        rig.focus.recheckResult = light
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .failed("Couldn't confirm the field is safe to paste into"))
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(DeliveryCard.forDelivery(result, transcript: "world")?.kind == .pasteFailed)
    }

    @Test func anotherOwnerWithAnUnreadSecureStatusLeavesNothingOnTheClipboard() async {
        let rig = Rig()
        primed(rig)
        var light = lightRead(rig, element: rig.focus.current.element)
        light.focusedOwnerPID = 101
        light.focusedApplicationPID = 101
        light.secureUnread = true
        rig.focus.recheckResult = light
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .failed("Couldn't confirm the field is safe to paste into"))
        #expect(result.method == .none && rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(DeliveryCard.forDelivery(result, transcript: "world")?.kind == .pasteFailed)
    }

    @Test func aFullReadThatCouldNotFinishItsSecureStatusPastesNothing() async {
        let rig = Rig()
        primed(rig)
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        // Unsteady because Secure Input came on, and the full read finds an element it never finished reading.
        rig.focus.onRecheck = { rig.focus.isSecureInputEnabled = true }
        rig.focus.onSnapshot = {
            guard rig.focus.snapshots >= 2 else { return }
            rig.focus.current.element = element(100)
            rig.focus.current.role = "AXTextField"
            rig.focus.current.secureUnread = true
        }
        rig.focus.recheckResult = lightRead(rig, failed: true)
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.method == .none && rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(result.outcome == .failed("Couldn't confirm the field is safe to paste into"))
    }

    @Test func aStartWhoseLookupFailedWithSecureInputOnStillDiscards() async {
        let rig = Rig()
        primed(rig)
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.recheckResult = lightRead(rig, failed: true)
        rig.focus.onRecheck = { rig.focus.isSecureInputEnabled = true }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .secureDiscard && result.secureInputBlocked && rig.poster.posts == 0)
    }

    @Test func anElementThatChangesBetweenTwoReadsAfterAnUnknownStartStopsThePaste() async {
        let rig = Rig()
        primed(rig)
        rig.focus.current.element = nil
        rig.focus.current.lookupFailed = true
        rig.focus.recheckResult = lightRead(rig, element: element(101))
        // Secure Input on makes the light read unsteady; the full read then finds a different, confirmed ordinary field.
        rig.focus.onRecheck = { rig.focus.isSecureInputEnabled = true }
        rig.focus.onSnapshot = {
            guard rig.focus.snapshots >= 2 else { return }
            rig.focus.current.element = element(102)
            rig.focus.current.role = "AXTextField"
        }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
    }

    @Test(arguments: [false, true]) func anElementTheStartHadThatIsGoneStopsThePaste(failed: Bool) async {
        let rig = Rig()
        primed(rig)
        rig.focus.recheckResult = lightRead(rig, failed: failed)
        rig.focus.onSnapshot = {
            if rig.focus.snapshots >= 2 { rig.focus.current.element = nil; rig.focus.current.lookupFailed = failed }
        }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.outcome == .failed("Focus changed before paste") && rig.poster.posts == 0)
    }

    @Test func aDifferentElementAtTheRecheckStopsThePasteEvenWhenTheStartHadOne() async {
        let rig = Rig()
        primed(rig)
        rig.keys.onResolve = {
            rig.keys.onResolve = nil
            rig.focus.current.element = element(101)
        }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
    }

    @Test func aDiscardedTakeDoesNotForgetAnEarlierTakeWithTheSameText() async {
        let rig = Rig()
        primed(rig)
        let a = LastTranscriptTake(id: "take-a", startedAt: Date(timeIntervalSince1970: 1_000), text: "yes")
        let b = LastTranscriptTake(id: "take-b", startedAt: Date(timeIntervalSince1970: 2_000), text: "yes")
        _ = await rig.inserter.deliver("yes", startFocus: nil, releaseFocus: nil, take: a)
        rig.pasteboard.read()
        rig.pending.runAll()
        rig.inserter.cancelVerification()
        #expect(rig.inserter.lastDeliveredTakeID == "take-a")
        rig.keys.onResolve = {
            rig.keys.onResolve = nil
            rig.focus.current.isSecure = true
        }
        let result = await rig.inserter.deliver("yes", startFocus: nil, releaseFocus: nil, take: b)
        #expect(result.outcome == .secureDiscard)
        #expect(rig.inserter.lastDelivered == "yes" && rig.inserter.lastDeliveredTakeID == "take-a")
    }

    @Test(arguments: [0, 1, 2]) func focusGuardsStillHoldAfterTheBoundaryRead(change: Int) async {
        let rig = Rig()
        primed(rig)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        _ = rig.inserter.insertionContext()
        rig.focus.afterFieldRead = {
            switch change {
            case 0: rig.focus.current.element = element(101)
            case 1: rig.focus.current.isSecure = true
            default: rig.focus.current.focusedOwnerPID = 101; rig.focus.current.focusedApplicationPID = 101
            }
        }
        let result = await rig.inserter.deliver("keep this", startFocus: nil)
        #expect(rig.poster.posts == 0 && !rig.inserter.isRestorePending)
        // An owner mismatch leaves the transcript on the clipboard, never in the field.
        #expect(rig.pasteboard.writes.isEmpty == (change != 2))
        #expect(result.method == (change == 2 ? .clipboardOnly : .none))
        if change == 1 { #expect(result.outcome == .secureDiscard) }
        if change == 0 { #expect(result.outcome == .failed("Focus changed before paste")) }
        // An unsteady recheck is upgraded to a full snapshot.
        #expect(rig.focus.snapshots == 2)
    }

    @Test func prePasteReadsGetTheShortAccessibilityTimeout() {
        let reader = AccessibilityFocusReader()
        #expect(AccessibilityFocusReader.callTimeout() == AccessibilityFocusReader.messagingTimeout)
        let inside = reader.prePaste { AccessibilityFocusReader.callTimeout() }
        #expect(inside == AccessibilityFocusReader.prePasteTimeout)
        #expect(AccessibilityFocusReader.prePasteTimeout < AccessibilityFocusReader.messagingTimeout)
        #expect(AccessibilityFocusReader.callTimeout() == AccessibilityFocusReader.messagingTimeout)
    }

    @Test func terminationCancelsAWaitingSecondDeliveryWithoutReplacingTheFirst() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var shutdown: Task<Void, Never>?
        rig.pauses.observe = { delay in
            if delay == 0.02, shutdown == nil {
                shutdown = Task { await rig.inserter.prepareForTermination() }
            }
        }
        let next = await rig.inserter.deliver("second", startFocus: nil)
        let finished = try #require(shutdown)
        await finished.value
        #expect(next.method == .none && next.finalText == "second")
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.publishedText == "original")
    }

    @Test(arguments: [-3600.0, 3600.0])
    func wallClockJumpDuringTheTerminationWaitNeitherExpiresNorStretchesTheDeadline(jump: TimeInterval) async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var waits = 0
        var waitsAtExpiry = 0
        rig.pauses.observe = { delay in
            guard delay == 0.02 else { return }
            waits += 1
            if waits == 1 { rig.clock.wall = rig.clock.wall.addingTimeInterval(jump) }
            if waits == 5 {
                waitsAtExpiry = waits
                rig.clock.advance(PasteboardSession.receiptCap + 1)
            }
        }
        await rig.inserter.prepareForTermination()
        // Five polls ran despite a forward jump, and the wait ended right after the monotonic deadline despite a backward one.
        #expect(waitsAtExpiry == 5)
        #expect(waits <= 6)
    }

    @Test func terminationWaitsForAnUnreadPasteThenRestoresAndInvalidatesCallbacks() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let original = PasteboardSnapshot(items: [
            [
                text("original"),
                PasteboardRepresentation(type: "public.png", data: Data([0, 1, 2])),
            ]
        ])
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var waits = 0
        rig.pauses.observe = { delay in
            if delay == 0.02 {
                waits += 1
                #expect(rig.pasteboard.publishedText == "first")
            }
        }
        await rig.inserter.prepareForTermination()
        #expect(waits > 0 && waits <= 400)
        #expect(rig.pasteboard.contents == original)
        let restoredCount = rig.pasteboard.changeCount
        rig.pasteboard.read()
        await hop()
        rig.pending.runAll()
        #expect(rig.pasteboard.changeCount == restoredCount)
        let blocked = await rig.inserter.deliver("late", startFocus: nil)
        #expect(blocked.method == .none && blocked.finalText == "late")
        #expect(rig.poster.posts == 1)
    }

    @Test func terminationWaitsForReceiptAndQuietBeforeRestoring() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var read = false, settled = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !read { read = true; rig.pasteboard.read() }
            if delay == PasteboardSession.receiptSettle {
                settled = true
                #expect(rig.pasteboard.publishedText == "first")
            }
        }
        await rig.inserter.prepareForTermination()
        #expect(read && settled && rig.pasteboard.publishedText == "original")
        #expect(rig.poster.posts == 1)
    }

    @Test(arguments: [false, true])
    func terminationPreservesANewerExternalOrExplicitCopy(explicit: Bool) async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var copied = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !copied {
                copied = true
                if explicit { _ = rig.inserter.copyLast() } else { rig.pasteboard.externalCopy("newer") }
            }
        }
        await rig.inserter.prepareForTermination()
        #expect(copied && rig.pasteboard.publishedText == (explicit ? "first" : "newer"))
        let count = rig.pasteboard.changeCount
        rig.pending.runAll()
        #expect(rig.pasteboard.changeCount == count)
    }

    @Test func terminationRetainsTheEarlyReaderFallbackWindow() async {
        let rig = Rig(chunks: true)
        defer { rig.poster.onPost = nil; rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        rig.poster.onPost = { rig.pasteboard.read() }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var fallback = false
        rig.pauses.observe = { delay in
            if delay == PasteboardSession.unobservedDelay {
                fallback = true
                #expect(rig.pasteboard.publishedText == "first")
            }
        }
        await rig.inserter.prepareForTermination()
        #expect(fallback && rig.pasteboard.publishedText == "original")
    }

    @Test(arguments: [false, true])
    func secureFocusDiscardsAConcurrentDeliveryBeforeTheBusyFailure(secureInput: Bool) async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var concurrent: Task<DeliveryResult, Never>?
        rig.pauses.observe = { delay in
            if delay == 0.02, concurrent == nil {
                concurrent = Task {
                    rig.focus.current.isSecure = !secureInput
                    rig.focus.isSecureInputEnabled = secureInput
                    let result = await rig.inserter.deliver("private concurrent result", startFocus: nil)
                    #expect(rig.inserter.lastDelivered == "first")
                    rig.focus.current.isSecure = false
                    rig.focus.isSecureInputEnabled = false
                    rig.pasteboard.read()
                    return result
                }
            }
        }
        _ = await rig.inserter.deliver("second", startFocus: nil)
        let attempt = try #require(concurrent)
        let result = await attempt.value
        #expect(result.method == .none && result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(rig.poster.posts == 2 && rig.pasteboard.writes.count == 2)
        #expect(!rig.pasteboard.writes.contains { $0.text.contains("private") })
    }

    @Test func ordinaryPastesWaitForPreviousConsumption() async {
        let rig = Rig(chunks: true)
        defer { rig.poster.onPost = nil; rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        var consumed: [String] = []
        func readTarget() {
            consumed.append(rig.pasteboard.publishedText ?? "")
            rig.pasteboard.read()
        }
        rig.poster.onPost = {
            if rig.poster.posts == 2 {
                while consumed.count < 2 { readTarget() }
            }
        }
        let first = await rig.inserter.deliver("first", startFocus: nil)
        rig.pauses.observe = { delay in
            if delay == 0.02, consumed.isEmpty {
                #expect(rig.poster.posts == 1)
                #expect(rig.pasteboard.publishedText == first.finalText)
                readTarget()
            }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(first.method == .paste && second.method == .paste)
        #expect(rig.poster.posts == 2)
        #expect(consumed == [first.finalText, second.finalText])
    }

    @Test func unreadPreviousPasteRefusesTheNextWithoutReplacingIt() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        let first = rig.pasteboard.contents
        var polls = 0
        rig.pauses.observe = { delay in
            if delay == 0.02 { polls += 1 }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(second.method == .none && second.finalText == "second")
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.contents == first)
        #expect(rig.inserter.lastDelivered == "second")
        #expect(polls > 0 && polls <= 400)
    }

    @Test(arguments: ["field", "app", "secure", "secureInput", "copy"])
    func aChangeDuringThePreviousPasteWaitNeverPostsTheNext(change: String) async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.focus.current.element = element(100)
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var changed = false
        rig.pauses.observe = { delay in
            guard delay == 0.02, !changed else { return }
            changed = true
            switch change {
            case "field": rig.focus.current.element = element(101)
            case "app": rig.focus.current = FocusSnapshot(pid: 200, bundleID: "com.example.other", element: element(200))
            case "secure": rig.focus.current.isSecure = true
            case "secureInput":
                rig.focus.isSecureInputEnabled = true
                rig.focus.current.element = nil
            default: rig.pasteboard.externalCopy("newer copy")
            }
            if change != "copy" { rig.pasteboard.read() }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(changed)
        #expect(second.method == .none)
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.publishedText == (change == "copy" ? "newer copy" : "first"))
        if change == "secure" || change == "secureInput" {
            #expect(second.outcome == .secureDiscard && second.finalText.isEmpty)
            #expect(rig.inserter.lastDelivered == "first")
        } else {
            #expect(second.finalText == "second")
        }
    }

    @Test func aWaitingPasteCanBeCanceledWithoutChangingTheClipboard() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var pending: Task<DeliveryResult, Never>?
        rig.pauses.observe = { delay in
            if delay == 0.02 { pending?.cancel() }
        }
        pending = Task { await rig.inserter.deliver("second", startFocus: nil) }
        let result = await pending!.value
        #expect(result.method == .none && result.finalText == "second")
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.publishedText == "first")
    }

    @Test func anotherDeliveryCannotJumpAheadOfAWaitingPaste() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var third: Task<DeliveryResult, Never>?
        rig.pauses.observe = { delay in
            if delay == 0.02, third == nil {
                third = Task {
                    let result = await rig.inserter.deliver("third", startFocus: nil)
                    rig.pasteboard.read()
                    return result
                }
            }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        let attempt = try #require(third)
        let blocked = await attempt.value
        #expect(second.method == .paste && blocked.method == .none)
        #expect(blocked.finalText == "third" && rig.poster.posts == 2)
    }

    @Test func aPasteLastWaitingOnTheLeaseDropsSilentlyWhenHistoryIsClearedMeanwhile() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        _ = await rig.inserter.deliver("secret take", startFocus: nil)
        var cleared = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !cleared {
                cleared = true
                // Clear History lands while Paste Last waits, and the lease then runs out unread, which used to end in a Copy card.
                rig.inserter.forgetLast(from: nil)
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        let result = await rig.inserter.pasteLast()
        let dropped: DeliveryResult? = result
        #expect(cleared)
        #expect(dropped?.method == DeliveryResult.Method.none && dropped?.finalText == "")
        #expect(dropped.flatMap { DeliveryCard.forDelivery($0, transcript: "") } == nil)
        #expect(dropped?.transcriptStaysOnClipboard == false)
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.publishedText == "original")
        #expect(rig.inserter.lastDelivered == nil)
    }

    @Test func aPasteLastWaitingOnTheLeaseStillPastesWhenNothingWasForgotten() async {
        let rig = Rig(chunks: true)
        defer { rig.poster.onPost = nil; rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        var consumed = 0
        rig.poster.onPost = {
            if rig.poster.posts == 2 {
                while consumed < 2 {
                    consumed += 1
                    rig.pasteboard.read()
                }
            }
        }
        _ = await rig.inserter.deliver("kept take", startFocus: nil)
        rig.pauses.observe = { delay in
            if delay == 0.02, consumed == 0 {
                consumed += 1
                rig.pasteboard.read()
            }
        }
        let result = await rig.inserter.pasteLast()
        #expect(result?.method == .paste)
        #expect(rig.poster.posts == 2)
        #expect(rig.inserter.lastDelivered == "kept take")
    }

    @Test func anExpiredUnreadLeaseDoesNotAdmitTheWaitingPaste() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var expired = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !expired {
                expired = true
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        let result = await rig.inserter.deliver("second", startFocus: nil)
        #expect(expired && result.method == .none && result.finalText == "second")
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.publishedText == "original")
    }

    @Test func anEarlyClipboardReaderUsesTheBoundedFallbackBeforeTheNextPaste() async {
        let rig = Rig(chunks: true)
        defer { rig.poster.onPost = nil; rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.poster.onPost = { rig.pasteboard.read() }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var fallback = false
        rig.pauses.observe = { delay in
            if delay == PasteboardSession.unobservedDelay {
                fallback = true
                #expect(rig.poster.posts == 1)
                rig.pending.run(PasteboardSession.unobservedDelay)
            }
        }
        let result = await rig.inserter.deliver("second", startFocus: nil)
        #expect(fallback && result.method == .paste && rig.poster.posts == 2)
    }

    @Test func aConsumedLeaseRestoredDuringTheWaitPreservesAllRichRepresentations() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let original = PasteboardSnapshot(items: [
            [
                text("original"),
                PasteboardRepresentation(type: "public.png", data: Data([0, 1, 2])),
            ],
            [PasteboardRepresentation(type: "public.file-url", data: Data("file:///example".utf8))],
        ])
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var restored = false
        rig.pauses.observe = { delay in
            if delay == 0.02 { rig.pasteboard.read() }
            if delay == PasteboardSession.receiptSettle, !restored {
                restored = true
                rig.pending.run(PasteboardSession.receiptSettle)
                #expect(rig.pasteboard.contents == original)
            }
        }
        let result = await rig.inserter.deliver("second", startFocus: nil)
        #expect(restored && result.method == .paste)
        rig.pasteboard.read()
        await hop()
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func aReadableNormalFieldStillAcceptsAfterWaitingWithGlobalSecureInput() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.focus.current.element = element(100)
        rig.focus.current.role = "AXTextArea"
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var changed = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !changed {
                changed = true
                rig.focus.isSecureInputEnabled = true
                rig.pasteboard.read()
            }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(changed && second.method == .paste && !second.finalText.isEmpty)
        #expect(rig.poster.posts == 2)
    }

    @Test func secureInputTurningOnMidDeliveryDiscardsAnUnconfirmedElement() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.focus.current.element = element(100)
        rig.focus.current.role = "AXGroup"
        let first = await rig.inserter.deliver("first", startFocus: nil)
        #expect(first.method == .paste && !first.secureInputBlocked)
        var changed = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !changed {
                changed = true
                rig.focus.isSecureInputEnabled = true
                rig.pasteboard.read()
            }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(changed)
        #expect(second.method == .none && second.outcome == .secureDiscard && second.finalText.isEmpty)
        #expect(second.secureInputBlocked)
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(DeliveryCard.forDelivery(second, transcript: "second")?.header.contains("Secure Input is on") == true)
    }

    @Test func aRealSecureFieldKeepsTheSecureFieldCard() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextField", isSecure: true, element: element(100))
        let result = await rig.inserter.deliver("x", startFocus: nil)
        #expect(result.outcome == .secureDiscard && !result.secureInputBlocked)
        #expect(result.target?.isSecure == true && result.storeOutcome == "secure discard")
        #expect(DeliveryCard.forDelivery(result, transcript: "x") == .secure("x"))
    }

    @Test func secureInputWithAnUnconfirmedRoleShowsTheSecureInputCard() async {
        let rig = Rig()
        rig.focus.isSecureInputEnabled = true
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXWebArea", element: element(100))
        let result = await rig.inserter.deliver("x", startFocus: nil)
        let card = DeliveryCard.forDelivery(result, transcript: "x")
        #expect(result.secureInputBlocked)
        // Stuck Secure Input doesn't mark the take as a secure-field one: it's stored as a take that didn't land.
        #expect(result.target?.isSecure != true && result.storeOutcome == "not landed")
        #expect(card == .secureInput("x"))
        #expect(card?.actions == [.copy])
    }

    @Test(arguments: [false, true]) func preflightRecheckPrecedesMissingPasteKeyFallback(secureDestination: Bool) async {
        let rig = Rig()
        rig.keys.code = nil
        rig.focus.current.element = element(100)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        let original = rig.pasteboard.contents
        rig.focus.afterBeforeRead = {
            rig.focus.current = FocusSnapshot(
                pid: 200, bundleID: "com.example.other",
                isSecure: secureDestination, element: element(200))
        }

        let result = await rig.inserter.deliver("keep this transcript", startFocus: nil)

        #expect(rig.poster.posts == 0)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(rig.pasteboard.contents == original)
        #expect(result.method == .none)
        #expect(result.focusMoved)
        #expect(!rig.inserter.isRestorePending)
        if secureDestination {
            #expect(result.outcome == .secureDiscard)
            #expect(result.finalText.isEmpty)
            #expect(rig.inserter.lastDelivered == nil)
        } else {
            #expect(result.outcome == .failed("Focus changed before paste"))
            #expect(result.finalText == "keep this transcript")
            #expect(rig.inserter.lastDelivered == "keep this transcript")
        }
    }

    @Test(arguments: [false, true]) func focusChangeDuringPreflightDoesNotPostOrBorrowClipboard(duringFieldRead: Bool) async {
        let rig = Rig()
        rig.focus.current.element = element(100)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        let original = rig.pasteboard.contents
        let changeFocus = {
            rig.focus.current = FocusSnapshot(pid: 200, bundleID: "com.example.other", element: element(200))
        }
        rig.inserter.observeVerification { _ in }
        if duringFieldRead { rig.focus.afterFieldRead = changeFocus } else { rig.focus.afterBeforeRead = changeFocus }

        let result = await rig.inserter.deliver("keep this transcript", startFocus: nil)

        #expect(rig.poster.posts == 0)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(rig.pasteboard.contents == original)
        #expect(result.method == .none)
        #expect(result.focusMoved)
        #expect(result.finalText == "keep this transcript")
        #expect(rig.inserter.lastDelivered == "keep this transcript")
        #expect(!rig.inserter.isRestorePending)
    }

    @Test func fieldChangeDuringPreflightDoesNotPasteIntoTheOldField() async {
        let rig = Rig()
        rig.focus.current.element = element(100)
        rig.focus.afterBeforeRead = { rig.focus.current.element = element(101) }

        let result = await rig.inserter.deliver("keep this transcript", startFocus: nil)

        #expect(rig.poster.posts == 0)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(result.method == .none)
        #expect(result.focusMoved)
        #expect(result.finalText == "keep this transcript")
    }

    @Test(arguments: [false, true]) func secureInputEnabledDuringPreflightDiscardsWithoutClipboardWrites(secureField: Bool) async {
        let rig = Rig()
        rig.focus.current.element = element(100)
        rig.focus.afterBeforeRead = {
            if secureField {
                rig.focus.current.isSecure = true
            } else {
                rig.focus.isSecureInputEnabled = true
                rig.focus.current.element = nil
            }
        }

        let result = await rig.inserter.deliver("private transcript", startFocus: nil)

        #expect(rig.poster.posts == 0)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(result.outcome == .secureDiscard)
        #expect(result.finalText.isEmpty)
        #expect(rig.inserter.lastDelivered == nil)
    }

    @Test func longPasteWaitsForEachReceiptAndRestoresOneOriginalClipboard() async {
        let rig = Rig(chunks: true)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        let original = rig.pasteboard.contents
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        let passage = String(repeating: "Sentence 👩🏽‍💻.\n", count: 180)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(result.method == .paste && result.outcome == .unknown)
        #expect(rig.poster.posts > 1)
        #expect(rig.pasteboard.writes.map(\.text).joined() == passage)
        #expect(rig.pasteboard.snapshots == 1)
        #expect(rig.poster.targetPIDs.allSatisfy { $0 == 100 })
        rig.pending.runAll()
        #expect(rig.pasteboard.contents == original)
    }

    @Test func longPasteWithoutAReceiptStopsAfterTheFirstPart() async {
        let rig = Rig(chunks: true)
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .partialPaste)
        #expect(result.finalText == passage)
        #expect(DeliveryCard.forDelivery(result, transcript: passage)?.header.contains("Some text") == true)
    }

    @Test func aSplitPasteStopsAtTheNextChordWhenTheScreenGoesAwayAndOffersTheRest() async {
        let rig = Rig(chunks: true)
        var away = false
        rig.inserter.screenAway = { away }
        rig.poster.onPost = {
            away = true
            Task { @MainActor in rig.pasteboard.read() }
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.method == .paste && result.outcome == .failed(DeliveryResult.screenAwayReason))
        let rest = result.untypedText ?? ""
        #expect(!rest.isEmpty)
        #expect(rig.pasteboard.writes.map(\.text).joined() + rest == passage)
        let card = DeliveryCard.screenAway(rest, partial: true)
        #expect(card.transcript == rest && card.header.contains("The rest wasn't pasted"))
    }

    @Test func aSplitPasteAsksTheSystemLiveBeforeEachChord() async {
        let rig = Rig(chunks: true)
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        // The cached state never changes: the notification hasn't run yet. Only the live read can see it.
        rig.focus.onSnapshot = { if rig.poster.posts == 1 { live = true } }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        // The held chunk's promise was written and taken back; only the first chunk was sent.
        #expect((rig.pasteboard.writes.first?.text ?? "") + (result.untypedText ?? "") == passage)
    }

    @Test func aSinglePasteAsksTheSystemLiveBeforeTheChord() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        var writesWhenAsked: Int?
        rig.inserter.liveScreenAway = {
            writesWhenAsked = rig.pasteboard.writes.count
            return true
        }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.posts == 0)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        // Asked after the clipboard write, as the very last step, and the user's clipboard is put back.
        #expect(writesWhenAsked == 1)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func aHeldPasteOverAnUnrestorableClipboardRefusesBeforeWritingAnything() async {
        let rig = Rig()
        let promiseOnly = PasteboardSnapshot(items: [], droppedFilePromise: true)
        rig.pasteboard.contents = promiseOnly
        var writesWhenAsked: [Int] = []
        rig.inserter.liveScreenAway = {
            writesWhenAsked.append(rig.pasteboard.writes.count)
            return true
        }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.posts == 0)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        // Asked once, before any write: a restore couldn't bring the file promise back.
        #expect(writesWhenAsked == [0])
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(rig.pasteboard.contents == promiseOnly)
        #expect(!result.transcriptStaysOnClipboard)
    }

    @Test func anUnrestorableClipboardThatIsNotHeldStillPastesAndAsksAgainAfterTheWrite() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [], droppedFilePromise: true)
        var writesWhenAsked: [Int] = []
        rig.inserter.liveScreenAway = {
            writesWhenAsked.append(rig.pasteboard.writes.count)
            return false
        }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
        #expect(writesWhenAsked.first == 0 && writesWhenAsked.contains(1))
    }

    @Test func aHeldPasteIntoAReadableFieldRestoresTheClipboardAtOnceAndTheNextPasteGoesThrough() async {
        let rig = Rig()
        primed(rig)
        rig.pasteboard.contents = original
        let live = Captured(true)
        rig.inserter.liveScreenAway = { live.value }
        let held = await rig.inserter.deliver("world", startFocus: nil)
        #expect(held.outcome == .failed(DeliveryResult.screenAwayReason) && rig.poster.posts == 0)
        // No timer or read-back is needed to get the user's clipboard back.
        #expect(rig.pasteboard.contents == original)
        #expect(!rig.inserter.clipboard.holdsPaste(rig.inserter.clipboard.pasteGeneration))
        live.value = false
        let next = await rig.inserter.deliver("again", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(next.method == .paste && next.outcome == .unknown && rig.poster.posts == 1)
    }

    @Test func aSplitPasteHeldOnItsSecondChunkLeavesNoChunkOnTheClipboardAndTheNextPasteGoesThrough() async {
        let rig = Rig(chunks: true)
        rig.pasteboard.contents = original
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        rig.focus.onSnapshot = { if rig.poster.posts == 1 { live = true } }
        let passage = String(repeating: "word ", count: 600)
        let held = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1 && held.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(rig.pasteboard.contents == original)
        live = false
        rig.focus.onSnapshot = nil
        let next = await rig.inserter.deliver("again", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(next.method == .paste && next.outcome == .unknown && rig.poster.posts == 2)
    }

    @Test func aSplitPasteThatStopsOnFocusWithTheSystemSayingAwayGetsTheScreenAwayOutcome() async {
        let rig = Rig(chunks: true)
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.poster.onPost = {
            Task { @MainActor in rig.pasteboard.read() }
            rig.focus.current.pid = 101
            live = true
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(rig.pasteboard.writes.map(\.text).joined() + (result.untypedText ?? "") == passage)
    }

    @Test func aFirstChunkClipboardRefusalWithTheSystemSayingAwayGetsTheScreenAwayOutcome() async {
        let rig = Rig(chunks: true)
        var live = false
        rig.inserter.liveScreenAway = { live }
        // The clipboard changes after its save was read, so the first chunk's paste refuses.
        rig.focus.onSnapshot = {
            rig.pasteboard.externalCopy("someone else")
            live = true
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 0)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(result.untypedText == nil)
    }

    /// An hour of speech is about 49 parts, and each one waits at least its 0.2 s settle.
    @Test func aFiftyPartSplitPasteIsNotCutOffByTheClock() async {
        let rig = Rig(chunks: true, advancesSleepClock: true)
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        let passage = String(repeating: "word ", count: 10_240)
        #expect(PasteChunks.parts(passage)?.count == 50)
        let started = rig.clock.instant
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(rig.poster.posts == 50 && result.method == .paste && result.untypedText == nil)
        #expect(started.duration(to: rig.clock.instant) > .seconds(8))
    }

    @Test func theSplitPasteBudgetGrowsWithThePartsBetweenItsFloorAndCeiling() {
        #expect(TextInserter.splitPasteBudget(parts: 2) == .seconds(8))
        #expect(TextInserter.splitPasteBudget(parts: 16) == .seconds(8))
        #expect(TextInserter.splitPasteBudget(parts: 50) == .seconds(25))
        #expect(TextInserter.splitPasteBudget(parts: 1_000) == .seconds(60))
    }

    @Test func aSplitPasteWhereEveryChunkWentInOffersNoCopyText() async {
        let rig = Rig(chunks: true)
        let passage = String(repeating: "word ", count: 600)
        let count = PasteChunks.parts(passage)?.count ?? 0
        #expect(count > 1)
        rig.poster.onPost = {
            Task { @MainActor in rig.pasteboard.read() }
            if rig.poster.posts == count { rig.focus.current.pid = 101 }
        }
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == count && result.outcome == .partialPaste)
        #expect(result.untypedText == "")
        let card = DeliveryCard.forDelivery(result, transcript: passage)
        #expect(card == DeliveryCard.pastedUnconfirmed && card?.transcript == nil)
    }

    @Test func aSplitPasteWhoseLastChunkWasNeverReadStillOffersThatChunkToCopy() async {
        let rig = Rig(chunks: true)
        let passage = String(repeating: "word ", count: 600)
        let parts = PasteChunks.parts(passage) ?? []
        #expect(parts.count > 1)
        // The target reads every chunk's promise but the last one's.
        rig.poster.onPost = {
            if rig.poster.posts < parts.count { Task { @MainActor in rig.pasteboard.read() } }
        }
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == parts.count && result.outcome == .partialPaste)
        #expect(result.untypedText == parts.last)
        let card = DeliveryCard.forDelivery(result, transcript: passage)
        #expect(card?.transcript == parts.last && card?.actions == [.copy])
    }

    @Test func aHoldJustBeforeTheChordForATakeStartedInAPasswordFieldIsDiscarded() async {
        let rig = Rig()
        var away = false
        // The hold turns true after the first read, so it lands at the last check before the chord.
        rig.focus.onSnapshot = { away = true }
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextField", isSecure: true)
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: nil, take: take, hold: { away })
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(rig.poster.posts == 0 && rig.inserter.lastDelivered == nil)
        #expect(DeliveryResult.screenAwayReason == "Screen locked or asleep")
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aHoldJustBeforeTheChordForAnOrdinaryTakeStillWaitsOnTheCopyCard() async {
        let rig = Rig()
        var away = false
        rig.focus.onSnapshot = { away = true }
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "world")
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: nil, take: take, hold: { away })
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(rig.poster.posts == 0 && rig.inserter.lastDelivered == "world")
    }

    @Test func aHeldPasteForAPasswordFieldTakeClearsTheRememberedTakeEvenWithALeadingSpace() async {
        let rig = Rig()
        primed(rig)
        var away = false
        rig.focus.onSnapshot = { away = true }
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextField", isSecure: true)
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: nil, take: take, hold: { away })
        rig.inserter.cancelVerification()
        // The text before the cursor is a letter, so the paste path formats the take as " hunter2": the clear must still find it.
        #expect(rig.focus.beforeReads > 0)
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty && rig.poster.posts == 0)
        #expect(rig.inserter.lastDelivered == nil && rig.inserter.lastDeliveredTakeID == nil)
    }

    @Test func aClipboardTimeoutForAHeldPasswordFieldTakeGetsTheSecureDiscard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.pasteboard.forcedOutcome = .timedOut
        var away = false
        rig.focus.onSnapshot = { away = true }
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextField", isSecure: true)
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: nil, take: take, hold: { away })
        #expect(result.outcome == .secureDiscard && result.withholdsTranscript && result.finalText.isEmpty)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && rig.pasteboard.contents == original)
        #expect(rig.inserter.lastDelivered == nil)
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aClipboardTimeoutAfterALockOnlyTheLiveReadSeesStillDiscardsAPasswordFieldTake() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.pasteboard.forcedOutcome = .timedOut
        var live = false
        rig.inserter.liveScreenAway = { live }
        // The lock lands while the clipboard read waits; the notification hasn't run, so the cached state and `hold` stay false.
        rig.pasteboard.onBoundedRead = { _ in live = true }
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextField", isSecure: true)
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: nil, take: take, hold: { false })
        #expect(result.outcome == .secureDiscard && result.withholdsTranscript && result.finalText.isEmpty)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(rig.inserter.lastDelivered == nil && rig.inserter.lastDeliveredTakeID == nil)
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aFocusChangeAfterALockDuringTheClipboardReadStillDiscardsAPasswordFieldTake() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        var live = false
        rig.inserter.liveScreenAway = { live }
        // The lock and the app switch land while the clipboard read waits; `hold` and the cached state stay false.
        rig.pasteboard.onBoundedRead = { [focus = rig.focus] _ in
            live = true
            focus.current.pid = 200
            focus.current.bundleID = "com.example.other"
        }
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextField", isSecure: true)
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: nil, take: take, hold: { false })
        #expect(rig.pasteboard.boundedReads == 1)
        #expect(result.outcome == .secureDiscard && result.withholdsTranscript && result.finalText.isEmpty)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && rig.pasteboard.contents == original)
        #expect(rig.inserter.lastDelivered == nil && rig.inserter.lastDeliveredTakeID == nil)
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aClipboardTimeoutForAHeldOrdinaryTakeStillWaitsOnTheCopyCard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.pasteboard.forcedOutcome = .timedOut
        var away = false
        rig.focus.onSnapshot = { away = true }
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "world")
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: nil, take: take, hold: { away })
        #expect(result.outcome != .secureDiscard && result.finalText == "world")
        #expect(rig.inserter.lastDelivered == "world")
    }

    @Test func aHoldAfterTheWriteOverAnUnrestorableClipboardLeavesNoPasswordFieldTranscriptOnTheClipboard() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [], droppedFilePromise: true)
        // The first ask is before the write and passes; the second, after the write, finds the screen away.
        rig.inserter.liveScreenAway = { !rig.pasteboard.writes.isEmpty }
        let start = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextField", isSecure: true)
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: nil, take: take, hold: nil)
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty && rig.poster.posts == 0)
        #expect(rig.pasteboard.writes.first?.text == "hunter2")
        #expect(rig.pasteboard.writes.last?.text == "" && rig.pasteboard.publishedText == "")
        #expect(rig.inserter.lastDelivered == nil && !rig.inserter.isRestorePending)
    }

    @Test func aHoldAfterTheWriteOverAnUnrestorableClipboardStillKeepsAnOrdinaryTakeOnTheClipboard() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [], droppedFilePromise: true)
        rig.inserter.liveScreenAway = { !rig.pasteboard.writes.isEmpty }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason) && rig.poster.posts == 0)
        #expect(rig.pasteboard.publishedText == "hello")
    }

    @Test func aScreenInterruptionDuringTheLastChunksReceiptWaitCountsItAsSent() async {
        let rig = Rig(chunks: true)
        let passage = String(repeating: "word ", count: 600)
        let parts = PasteChunks.parts(passage) ?? []
        #expect(parts.count > 1)
        var away = false
        rig.inserter.screenAway = { away }
        rig.poster.onPost = {
            if rig.poster.posts < parts.count {
                Task { @MainActor in rig.pasteboard.read() }
            } else {
                // The last chord is out; the screen goes away before its promise is read.
                away = true
            }
        }
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == parts.count)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(result.untypedText == "")
    }

    @Test func aSplitPasteThatStopsOnFocusOffersOnlyTheUnsentRest() async {
        let rig = Rig(chunks: true)
        rig.poster.onPost = {
            Task { @MainActor in
                rig.pasteboard.read()
                rig.focus.current.pid = 101
            }
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1 && result.outcome == .partialPaste)
        let rest = result.untypedText ?? ""
        #expect(!rest.isEmpty && rig.pasteboard.writes.map(\.text).joined() + rest == passage)
        #expect(DeliveryCard.forDelivery(result, transcript: passage)?.transcript == rest)
    }

    @Test func aSplitPasteWhoseFocusCheckFailsWithTheScreenAwayGetsTheScreenAwayOutcome() async {
        let rig = Rig(chunks: true)
        var away = false
        rig.inserter.screenAway = { away }
        rig.poster.onPost = {
            Task { @MainActor in
                rig.pasteboard.read()
                rig.focus.current.pid = 101
                away = true
            }
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(rig.pasteboard.writes.map(\.text).joined() + (result.untypedText ?? "") == passage)
    }

    @Test func aSplitPasteRechecksTheScreenAfterTheLastAccessibilityReadBeforeTheChord() async {
        let rig = Rig(chunks: true)
        var away = false
        rig.inserter.screenAway = { away }
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        // The second chunk's full focus read is what the screen goes away during.
        rig.focus.onSnapshot = { if rig.poster.posts == 1 { away = true } }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        // The held chunk's promise was written and taken back; only the first chunk was sent.
        #expect((rig.pasteboard.writes.first?.text ?? "") + (result.untypedText ?? "") == passage)
    }

    @Test(arguments: ["focus", "window", "input", "clipboard", "secure", "cancel"])
    func longPasteStopsOnInterference(change: String) async {
        let rig = Rig(chunks: true)
        let passage = String(repeating: "word ", count: 600)
        rig.poster.onPost = {
            Task { @MainActor in
                rig.pasteboard.read()
                switch change {
                case "focus": rig.focus.current.pid = 101
                case "window": rig.focus.current.windowTitle = "Another tab"
                case "input": rig.input.value = 1
                case "clipboard": rig.pasteboard.externalCopy("new user copy")
                case "secure": rig.focus.isSecureInputEnabled = true
                default: rig.inserter.cancelVerification()
                }
            }
        }
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .partialPaste)
        rig.pending.runAll()
        if change == "clipboard" {
            #expect(rig.pasteboard.contents == PasteboardSnapshot(items: [[text("new user copy")]]))
        }
    }

    @Test func chunkingNeverTreatsAnEarlyClipboardManagerReadAsPermissionToAdvance() async {
        let rig = Rig(chunks: true)
        rig.poster.onPost = { rig.pasteboard.read() }
        let result = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.posts == 1)
    }

    @Test func aConcurrentDeliveryCannotInterleaveWithAPartialPaste() async throws {
        let rig = Rig(chunks: true)
        var other: Task<DeliveryResult, Never>?
        rig.poster.onPost = {
            if other == nil { other = Task { await rig.inserter.deliver("new dictation", startFocus: nil) } }
            Task { @MainActor in rig.pasteboard.read() }
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        let concurrent = try #require(other)
        #expect(await concurrent.value.method == .none)
        #expect(result.outcome == .unknown && rig.pasteboard.writes.map(\.text).joined() == passage)
    }

    @Test func aFailedChunkDoesNotAutomaticallyRetryOrReplaceTheClipboardWithTheWholePassage() async {
        let rig = Rig(chunks: true)
        rig.poster.succeeds = false
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(result.outcome == .partialPaste && result.storeOutcome == "unknown")
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.writes.first?.text != passage)
        rig.pending.runAll()
        #expect(!rig.inserter.isRestorePending)
    }

    @Test func aLateReceiptGetsItsOwnSettleDelayBeforeTheNextPart() async {
        let rig = Rig(chunks: true)
        var settles = 0
        var postsAtSecondSettle: Int?
        defer { rig.pauses.observe = nil }
        rig.pauses.observe = { delay in
            guard delay == PasteboardSession.receiptSettle else { return }
            settles += 1
            if settles == 1 { rig.pasteboard.read() }
            if settles == 2 { postsAtSecondSettle = rig.poster.posts }
        }
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        let result = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        #expect(result.outcome == .unknown)
        #expect(postsAtSecondSettle == 1)
    }

    @Test func aLongPasteOverAPromiseOnlyClipboardAdvancesAndLeavesTheLastPart() async {
        let rig = Rig(chunks: true)
        rig.pasteboard.contents = PasteboardSnapshot(items: [], droppedFilePromise: true)
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(result.method == .paste && result.outcome == .unknown)
        #expect(result.transcriptStaysOnClipboard)
        #expect(rig.poster.posts > 1)
        #expect(rig.pasteboard.writes.map(\.text).joined() == passage)
        #expect(rig.pasteboard.snapshots == 1)
        #expect(!rig.inserter.isRestorePending)
        rig.pending.runAll()
        #expect(rig.pasteboard.publishedText == rig.pasteboard.writes.last?.text)
        #expect(rig.pasteboard.contents.droppedFilePromise == false)
    }

    @Test func aPasteOverAPromiseOnlyClipboardLeavesTheTranscriptAndFreesTheNextPaste() async {
        let rig = Rig(chunks: true)
        rig.pasteboard.contents = PasteboardSnapshot(items: [], droppedFilePromise: true)
        let first = await rig.inserter.deliver("first", startFocus: nil)
        #expect(first.method == .paste && first.transcriptStaysOnClipboard)
        #expect(!rig.inserter.isRestorePending)
        rig.pasteboard.read()
        await hop()
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.publishedText == "first")
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(second.method == .paste && rig.poster.posts == 2)
        // What was left to stay is the clipboard now, and comes back after the next paste.
        #expect(rig.inserter.isRestorePending && !second.transcriptStaysOnClipboard)
        rig.pasteboard.read()
        await hop()
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.publishedText == "first")
    }

    @Test func anUnreadPasteOverAPromiseOnlyClipboardStillHoldsOffTheNextPaste() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [], droppedFilePromise: true)
        _ = await rig.inserter.deliver("first", startFocus: nil)
        var polls = 0
        rig.pauses.observe = { delay in
            if delay == 0.02 { polls += 1 }
        }
        let second = await rig.inserter.deliver("second", startFocus: nil)
        #expect(second.method == .none && second.finalText == "second")
        #expect(rig.poster.posts == 1 && rig.pasteboard.writes.count == 1)
        #expect(rig.pasteboard.publishedText == "first")
        #expect(polls > 0 && polls <= 400)
    }

    @Test func aPlainPasteDoesNotSayTheTranscriptStays() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("mine")]])
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste && !result.transcriptStaysOnClipboard)
    }

    @Test func aNewPasteBorrowsTheUsersLatestCopyInsteadOfAnOlderPendingSnapshot() async {
        let rig = Rig(chunks: true)
        _ = await rig.inserter.deliver("first take", startFocus: nil)
        rig.pasteboard.externalCopy("new user copy")
        let copied = rig.pasteboard.contents
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        _ = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        rig.pending.runAll()
        #expect(rig.pasteboard.contents == copied)
    }

    @Test func staleTerminalReadbackAfterAllPartsStaysUnknown() async {
        let rig = Rig(chunks: true)
        rig.focus.current.bundleID = "com.googlecode.iterm2"
        rig.focus.current.element = element(100)
        rig.focus.current.role = "AXTextArea"
        rig.focus.readings = [FieldReading(value: "unchanged screen", length: 16, selection: NSRange(location: 16, length: 0))]
        rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } }
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(seen.first?.verdict == .unknown)
    }

    @Test func longPasteKeepsTheSingleChordRouteUntilExplicitlyEnabled() async {
        let rig = Rig()
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(result.outcome == .unknown && rig.poster.posts == 1)
        #expect(rig.pasteboard.writes.map(\.text) == [passage])
    }

    @Test func unavailableInputMonitoringLeavesTheWholePassageForCopyWithoutPosting() async {
        let rig = Rig(chunks: true)
        rig.input.value = nil
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(result.method == .clipboardOnly && rig.poster.posts == 0)
        #expect(rig.pasteboard.writes.map(\.text) == [passage])
    }

    @Test(arguments: [UInt16(80), 96])
    func pressingTheDictationKeyBetweenTakesPreservesTheOrcaSentenceBoundary(key: UInt16) async {
        let service = HotkeyService(options: .init(source: .remapped(keyCode: key)), otherKeysHeld: { _ in false })
        service.shared.inputTracked.store(true, ordering: .relaxed)
        let passive = service.tapContext(for: .flags)
        let rig = Rig()
        rig.focus.current.bundleID = "com.stablyai.orca"
        rig.focus.current.element = element(100)
        rig.focus.before = .start
        rig.input.value = service.userInputGeneration
        _ = await rig.inserter.deliver("First sentence.", startFocus: nil)
        rig.pasteboard.read()
        // The listen-only tap sees the real remapped Fn key before the active tap consumes it.
        passive.countPassiveKey(TapSample(kind: .keyDown, keyCode: key, flags: 0, timestamp: 0))
        rig.input.value = service.userInputGeneration
        let next = await rig.inserter.deliver("Second sentence.", startFocus: nil)
        rig.pasteboard.read()
        #expect(next.finalText == " Second sentence.")
        // A real Send key still invalidates the remembered boundary.
        passive.countPassiveKey(TapSample(kind: .keyDown, keyCode: 36, flags: 0, timestamp: 0))
        rig.input.value = service.userInputGeneration
        #expect(await rig.inserter.deliver("A new message.", startFocus: nil).finalText == "A new message.")
    }

    @Test func systemPosterSendsOneStampedCommandVPairToTheDestination() {
        var pids: [pid_t] = []
        var types: [CGEventType] = []
        var flags: [CGEventFlags] = []
        var stamps: [Int64] = []
        let poster = SystemPasteEventPoster(
            stamp: 1234,
            post: { event, pid in
                pids.append(pid); types.append(event.type); flags.append(event.flags)
                stamps.append(event.getIntegerValueField(.eventSourceUserData))
            })
        #expect(poster.postPaste(keyCode: 9, targetPID: 321))
        #expect(pids == [321, 321])
        #expect(types == [.keyDown, .keyUp])
        #expect(flags == [.maskCommand, .maskCommand])
        #expect(stamps == [1234, 1234])
    }

    @Test func missingOrInvalidDestinationsNeverPostToAnAmbientApp() {
        var posts = 0
        let poster = SystemPasteEventPoster(stamp: 1, post: { _, _ in posts += 1 })
        #expect(!poster.postPaste(keyCode: 9, targetPID: nil))
        #expect(!poster.postPaste(keyCode: 9, targetPID: 0))
        #expect(!poster.postPaste(keyCode: 9, targetPID: -1))
        #expect(posts == 0)
    }

    @Test func diagnosticsRemainRestrictedToTheirOwnProcess() {
        var pids: [pid_t] = []
        let poster = SystemPasteEventPoster(stamp: 1, targetPID: 123, post: { _, pid in pids.append(pid) })
        #expect(poster.postPaste(keyCode: 9, targetPID: 321))
        #expect(pids == [123, 123])
    }

    @Test func pasteTargetsTheCapturedDestinationProcess() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 321, bundleID: "com.example.target", appName: "Target")
        _ = await rig.inserter.deliver("one insertion", startFocus: nil)
        #expect(rig.poster.targetPIDs == [321])
        #expect(rig.poster.posts == 1)
    }

    @Test(arguments: [Optional<pid_t>.none, 200])
    func aSelfTestCannotPasteOrCopyIntoAnotherProcess(pid: pid_t?) async {
        let rig = Rig(restrictedToPID: 100)
        rig.focus.current.pid = pid
        let result = await rig.inserter.deliver("Only for the test window", startFocus: nil)
        #expect(result.method == .none)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
    }

    @Test func aSelfTestCanStillPasteIntoItsOwnProcess() async {
        let rig = Rig(restrictedToPID: 100)
        let result = await rig.inserter.deliver("Only for the test window", startFocus: nil)
        #expect(result.method == .paste && rig.poster.posts == 1)
    }

    @Test func aRememberedTranscriptIsWhatPasteLastOffersWithoutBeingDelivered() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("older take", startFocus: nil)
        rig.inserter.remember("held back take")
        #expect(rig.inserter.lastDelivered == "held back take")
        #expect(rig.inserter.copyLast())
        #expect(rig.pasteboard.writes.last?.text == "held back take")
    }

    private func lastTakeStore(_ names: [String]) throws -> (store: TranscriptStore, ids: [String], dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-last-\(UUID().uuidString)")
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        var ids: [String] = []
        for (n, name) in names.enumerated() {
            let id = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 1_000 + Double(n * 100))))
            try store.recordInsertion(id, InsertionRecord(finalText: name))
            ids.append(id)
        }
        return (store, ids, dir)
    }

    @Test func deletingAnUnrelatedTakeLeavesPasteLastOnAnUnstoredTake() async throws {
        let rig = Rig()
        let (store, ids, dir) = try lastTakeStore(["stored one", "stored two"])
        defer { try? FileManager.default.removeItem(at: dir) }
        // A paused take is never stored, but it is still the last transcript.
        _ = await rig.inserter.deliver(
            "paused take", startFocus: nil, releaseFocus: nil,
            take: LastTranscriptTake(id: "paused-id", startedAt: Date(timeIntervalSince1970: 5_000), text: "paused take"))

        rig.inserter.forgetLast(from: store, deleted: ids[1])
        #expect(rig.inserter.lastDelivered == "paused take")
        rig.inserter.forgetLast(from: store, deleted: "paused-id")
        #expect(rig.inserter.lastDelivered == "stored two")
    }

    @Test func deletingTheRememberedTakeFallsBackToTheNewestStoredOne() async throws {
        let rig = Rig()
        let (store, ids, dir) = try lastTakeStore(["older", "newer"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try rig.inserter.restoreLast(from: store)
        #expect(rig.inserter.lastDelivered == "newer")
        rig.inserter.forgetLast(from: store, deleted: ids[0])
        #expect(rig.inserter.lastDelivered == "newer")
        try store.delete(ids[1])
        rig.inserter.forgetLast(from: store, deleted: ids[1])
        #expect(rig.inserter.lastDelivered == "older")
    }

    @Test func aTranscriptThatIsNotATakeIsNeverReplacedByADelete() async throws {
        let rig = Rig()
        let (store, ids, dir) = try lastTakeStore(["a take"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try rig.inserter.restoreLast(from: store)
        // Something else (a transform) hands text to deliver, so the remembered take is no longer the last transcript.
        _ = await rig.inserter.deliver("transformed text", startFocus: nil)
        rig.inserter.forgetLast(from: store, deleted: ids[0])
        #expect(rig.inserter.lastDelivered == "transformed text")
    }

    @Test func pasteLastKnowsWhichTakeItsTextCameFrom() async throws {
        let rig = Rig()
        _ = await rig.inserter.deliver("recent", startFocus: nil)
        #expect(rig.inserter.lastDeliveredTakeID == nil)
        let recent = LastTranscriptTake(id: "recent-id", startedAt: Date(timeIntervalSince1970: 1_100), text: "recent")
        _ = await rig.inserter.deliver("recent", startFocus: nil, releaseFocus: nil, take: recent)
        #expect(rig.inserter.lastDeliveredTakeID == "recent-id")
        _ = await rig.inserter.deliver("transformed", startFocus: nil)
        #expect(rig.inserter.lastDeliveredTakeID == nil)
    }

    @Test func aLaterTakeWithIdenticalTextOwnsPasteLastAndAnUnownedOneDoesNotInheritTheId() async throws {
        let rig = Rig()
        let first = LastTranscriptTake(id: "first", startedAt: Date(timeIntervalSince1970: 1_000), text: "same words")
        let second = LastTranscriptTake(id: "second", startedAt: Date(timeIntervalSince1970: 2_000), text: "same words")
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: first)
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: second)
        #expect(rig.inserter.lastDeliveredTakeID == "second")
        // Identical text from something that isn't a take (a transform) isn't the second take's.
        _ = await rig.inserter.deliver("same words", startFocus: nil)
        #expect(rig.inserter.lastDeliveredTakeID == nil)
    }

    @Test func aDeliveryInFlightWhenATakeIsDeletedKeepsTheNewTakeWithIdenticalText() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let (store, _, dir) = try lastTakeStore(["same words"])
        defer { try? FileManager.default.removeItem(at: dir) }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        let first = LastTranscriptTake(id: "first", startedAt: Date(timeIntervalSince1970: 5_000), text: "same words")
        let second = LastTranscriptTake(id: "second", startedAt: Date(timeIntervalSince1970: 6_000), text: "same words")
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: first)
        var forgot = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !forgot {
                forgot = true
                // The first take is deleted while the second, identical in text, waits on the clipboard lease.
                rig.inserter.forgetLast(from: store, deleted: "first")
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: second)
        #expect(forgot)
        #expect(rig.inserter.lastDeliveredTakeID == "second")
    }

    @Test func aPasteLastWaitingOnTheLeaseIsNotDroppedWhenADifferentTakeWithIdenticalTextIsDeleted() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let (store, ids, dir) = try lastTakeStore(["same words"])
        defer { try? FileManager.default.removeItem(at: dir) }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        let kept = LastTranscriptTake(id: "kept", startedAt: Date(timeIntervalSince1970: 5_000), text: "same words")
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: kept)
        var forgot = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !forgot {
                forgot = true
                // Another take with the same text is remembered and deleted; the take being pasted is untouched.
                try? rig.inserter.restoreLast(from: store)
                rig.inserter.forgetLast(from: store, deleted: ids[0])
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        let pasted = await rig.inserter.pasteLastCapturingTake()
        #expect(forgot)
        #expect(pasted?.takeID == "kept")
        #expect(pasted?.result.method != DeliveryResult.Method.none || pasted?.result.finalText != "")
    }

    @Test func aPasteLastWaitingOnTheLeaseStaysDroppedWhenTheFallbackTakeIsDeletedToo() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let (store, ids, dir) = try lastTakeStore(["same words"])
        defer { try? FileManager.default.removeItem(at: dir) }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        let take = LastTranscriptTake(id: "a", startedAt: Date(timeIntervalSince1970: 5_000), text: "same words")
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: take)
        var forgot = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !forgot {
                forgot = true
                // A is deleted and Paste Last falls back to B (identical text), then B is deleted before the wait ends.
                rig.inserter.forgetLast(from: store, deleted: "a")
                try? store.delete(ids[0])
                rig.inserter.forgetLast(from: store, deleted: ids[0])
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        let pasted = await rig.inserter.pasteLastCapturingTake()
        #expect(forgot)
        #expect(pasted?.result.method == DeliveryResult.Method.none && pasted?.result.finalText == "")
        #expect(rig.inserter.lastDelivered == nil && rig.inserter.lastDeliveredTakeID == nil)
        #expect(rig.poster.posts == 1)
    }

    @Test func aPasteLastWaitingOnTheLeaseStaysDroppedThroughSixtyFiveLaterDeletes() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let (store, ids, dir) = try lastTakeStore(Array(repeating: "same words", count: 65))
        defer { try? FileManager.default.removeItem(at: dir) }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        let take = LastTranscriptTake(id: "a", startedAt: Date(timeIntervalSince1970: 5_000), text: "same words")
        _ = await rig.inserter.deliver("same words", startFocus: nil, releaseFocus: nil, take: take)
        var forgot = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !forgot {
                forgot = true
                // A is deleted, then every take Paste Last falls back to is deleted too: 66 forgets in one wait.
                rig.inserter.forgetLast(from: store, deleted: "a")
                for id in ids.reversed() {
                    try? store.delete(id)
                    rig.inserter.forgetLast(from: store, deleted: id)
                }
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        let pasted = await rig.inserter.pasteLastCapturingTake()
        #expect(forgot)
        #expect(pasted?.result.method == DeliveryResult.Method.none && pasted?.result.finalText == "")
        #expect(rig.inserter.lastDelivered == nil && rig.inserter.lastDeliveredTakeID == nil)
        #expect(rig.poster.posts == 1)
    }

    @Test func pasteLastCardsBelongToTheTakeItStartedWithEvenIfItIsDeletedMidPaste() async throws {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        let (store, _, dir) = try lastTakeStore(["older words"])
        defer { try? FileManager.default.removeItem(at: dir) }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original")]])
        let take = LastTranscriptTake(id: "gone", startedAt: Date(timeIntervalSince1970: 5_000), text: "deleted words")
        _ = await rig.inserter.deliver("deleted words", startFocus: nil, releaseFocus: nil, take: take)
        var forgot = false
        rig.pauses.observe = { delay in
            if delay == 0.02, !forgot {
                forgot = true
                rig.inserter.forgetLast(from: store, deleted: "gone")
                rig.pending.run(PasteboardSession.receiptCap)
            }
        }
        let pasted = await rig.inserter.pasteLastCapturingTake()
        #expect(forgot)
        #expect(pasted?.takeID == "gone" && pasted?.transcript == "deleted words")
        #expect(rig.inserter.lastDelivered == "older words")
    }

    @Test func pasteLastKeepsTheTakeItRepastes() async throws {
        let rig = Rig()
        let take = LastTranscriptTake(id: "kept-id", startedAt: Date(timeIntervalSince1970: 1_000), text: "again")
        _ = await rig.inserter.deliver("again", startFocus: nil, releaseFocus: nil, take: take)
        _ = await rig.inserter.pasteLast()
        #expect(rig.inserter.lastDeliveredTakeID == "kept-id")
    }

    @Test func textRetentionOnlyReplacesPasteLastWhenItHoldsATakeFromBeforeTheCutoff() async throws {
        let rig = Rig()
        let (store, _, dir) = try lastTakeStore(["old", "recent"])
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = await rig.inserter.deliver(
            "recent", startFocus: nil, releaseFocus: nil,
            take: LastTranscriptTake(id: "recent-id", startedAt: Date(timeIntervalSince1970: 1_100), text: "recent"))

        rig.inserter.forgetLast(from: store, startedBefore: Date(timeIntervalSince1970: 1_050))
        #expect(rig.inserter.lastDelivered == "recent")
        _ = try store.pruneText(olderThan: Date(timeIntervalSince1970: 1_200))
        rig.inserter.forgetLast(from: store, startedBefore: Date(timeIntervalSince1970: 1_200))
        #expect(rig.inserter.lastDelivered == nil)
    }

    @Test func restoredHistoryCanBeCopiedAndPastedWithoutAClipboardWriteAtLaunch() async throws {
        let rig = Rig()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-last-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let id = try store.begin(DictationStart())
        try store.recordInsertion(id, InsertionRecord(finalText: "Saved before restart"))
        try rig.inserter.restoreLast(from: store)
        #expect(rig.pasteboard.writes.isEmpty && rig.poster.posts == 0)
        #expect(rig.inserter.copyLast())
        #expect(rig.pasteboard.writes.last?.text == "Saved before restart")
        let delivered = await rig.inserter.pasteLast()
        #expect(delivered?.finalText == "Saved before restart" && rig.poster.posts == 1)
    }

    private let original = PasteboardSnapshot(items: [
        [
            PasteboardRepresentation(type: "public.png", data: Data([0x89, 0x50, 0x4E, 0x47])),
            PasteboardRepresentation(type: "public.tiff", data: Data([0x49, 0x49])),
        ],
        [text("second item")],
    ])

    @Test func pasteWritesTheTranscriptWithAllThreeMarkerTypes() async {
        let rig = Rig()
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste)
        #expect(result.finalText == "hello")
        #expect(rig.poster.posts == 1)
        let write = rig.pasteboard.writes.first
        #expect(write?.text == "hello")
        #expect(
            Set(write?.markers ?? []) == [
                "org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType", "org.nspasteboard.AutoGeneratedType",
            ])
    }

    @Test func restoresEveryItemAndTypeAfterTheDelay() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.pending.delays == [PasteboardSession.receiptCap])
        #expect(rig.pasteboard.contents != original)
        rig.pending.runAll()
        #expect(rig.pasteboard.contents == original)
        #expect(rig.pasteboard.contents.items.count == 2)
        #expect(rig.pasteboard.contents.items[0].count == 2)
    }

    @Test func skipsTheRestoreWhenTheClipboardChangedMeanwhile() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.externalCopy("user copied this")
        rig.pending.runAll()
        #expect(rig.pasteboard.contents.items == [[text("user copied this")]])
    }

    @Test func aSecondPasteBeforeTheRestoreKeepsTheUsersClipboard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("one", startFocus: nil)
        _ = await rig.inserter.deliver("two", startFocus: nil)
        rig.pending.runAll()
        #expect(rig.pasteboard.contents == original)
    }

    @Test func pastesAfterWritingNotBefore() async {
        let rig = Rig()
        var seen: PasteboardSnapshot?
        rig.poster.onPost = { seen = rig.pasteboard.contents }
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(seen?.items.first?.contains(text("hello")) == true)
    }

    @Test func secureFieldDiscardsAndNeverTouchesThePasteboard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.focus.current.isSecure = true
        let result = await rig.inserter.deliver("hunter2", startFocus: nil)
        #expect(result.method == .none)
        #expect(result.outcome == .secureDiscard)
        #expect(result.finalText.isEmpty)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(rig.pasteboard.snapshots == 0)
        #expect(rig.pasteboard.contents == original)
        #expect(rig.poster.posts == 0)
        #expect(rig.pending.works.isEmpty)
        #expect(await rig.inserter.pasteLast() == nil)
    }

    @Test func secureInputWithNoReadableFieldDiscards() async {
        let rig = Rig()
        rig.focus.isSecureInputEnabled = true
        let result = await rig.inserter.deliver("x", startFocus: nil)
        #expect(result.outcome == .secureDiscard)
        #expect(result.secureInputBlocked && result.target?.isSecure != true)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(rig.poster.posts == 0)
    }

    @Test func secureInputWithAReadableNormalFieldPastes() async {
        let rig = Rig()
        rig.focus.isSecureInputEnabled = true
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextArea", element: element(100))
        let result = await rig.inserter.deliver("x", startFocus: nil)
        #expect(result.method == .paste)
        #expect(result.outcome == .unknown)
        #expect(rig.poster.posts == 1)
    }

    @Test func secureInputWithAnUnconfirmedRoleDiscards() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.focus.isSecureInputEnabled = true
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        let result = await rig.inserter.deliver("x", startFocus: nil)
        #expect(result.outcome == .secureDiscard)
        #expect(rig.pasteboard.writes.isEmpty)
        #expect(rig.poster.posts == 0)
    }

    @Test func deliveryDecisionUnderSecureInputNeedsAConfirmedField() {
        let e = element(100)
        func decide(_ snapshot: FocusSnapshot, secureInput: Bool = true) -> DeliveryDecision {
            DeliveryDecision.decide(now: snapshot, secureInput: secureInput)
        }
        for role in ["AXGroup", "AXWebArea", "AXWindow", "AXScrollArea"] {
            #expect(decide(FocusSnapshot(pid: 1, role: role, element: e)) == .discardSecure, "\(role)")
        }
        #expect(decide(FocusSnapshot(pid: 1, role: nil, element: e)) == .discardSecure)
        #expect(decide(FocusSnapshot(pid: 1, role: "AXTextField", readsFailed: true, element: e)) == .discardSecure)
        #expect(decide(FocusSnapshot(pid: 1, role: "AXTextField", subrole: "AXSecureTextField", element: e)) == .discardSecure)
        #expect(decide(FocusSnapshot(pid: 1, role: "AXStaticText", element: e)) == .discardSecure)
        #expect(decide(FocusSnapshot(pid: 1, role: "AXStaticText", isTextSettable: false, element: e)) == .discardSecure)
        #expect(decide(FocusSnapshot(pid: 1, role: "AXStaticText", isTextSettable: true, element: e)) == .paste)
        for role in ["AXTextField", "AXTextArea", "AXComboBox"] {
            #expect(decide(FocusSnapshot(pid: 1, role: role, element: e)) == .paste, "\(role)")
        }
        #expect(decide(FocusSnapshot(pid: 1, role: "AXTextArea", subrole: "AXStandardWindow", element: e)) == .paste)
    }

    @Test func deliveryDecisionIsUnchangedWithSecureInputOff() {
        let e = element(100)
        for role in [nil, "AXGroup", "AXWebArea", "AXTextArea"] {
            #expect(DeliveryDecision.decide(now: FocusSnapshot(pid: 1, role: role, element: e), secureInput: false) == .paste)
        }
        #expect(DeliveryDecision.decide(now: FocusSnapshot(pid: 1, role: "AXGroup", readsFailed: true, element: e), secureInput: false) == .paste)
        #expect(DeliveryDecision.decide(now: FocusSnapshot(pid: 1, role: "AXTextField", isSecure: true, element: e), secureInput: false) == .discardSecure)
        #expect(DeliveryDecision.decide(now: FocusSnapshot(), secureInput: false) == .clipboardOnly)
    }

    @Test func aSecureFieldAtStartButANormalOneAtDeliveryPastes() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        let start = FocusSnapshot(pid: 100, isSecure: true, element: element(100))
        let result = await rig.inserter.deliver("x", startFocus: start)
        #expect(result.method == .paste)
        #expect(rig.poster.posts == 1)
    }

    @Test func aNormalFieldAtStartButASecureOneAtDeliveryDiscards() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, isSecure: true, element: element(100))
        let start = FocusSnapshot(pid: 100, element: element(100))
        let result = await rig.inserter.deliver("x", startFocus: start)
        #expect(result.outcome == .secureDiscard)
        #expect(rig.poster.posts == 0)
    }

    @Test func focusMovedIsRecordedAndPasteStillGoesToTheNewFocus() async {
        let rig = Rig()
        let start = FocusSnapshot(pid: 1, element: element(1))
        rig.focus.current = FocusSnapshot(pid: 2, bundleID: "com.example.other", element: element(2))
        let result = await rig.inserter.deliver("hello", startFocus: start)
        #expect(result.focusMoved)
        #expect(result.method == .paste)
        #expect(result.target?.bundleID == "com.example.other")
    }

    @Test func unchangedFocusIsNotMoved() async {
        let rig = Rig()
        let start = FocusSnapshot(pid: 5, element: element(5))
        rig.focus.current = FocusSnapshot(pid: 5, element: element(5))
        #expect(await rig.inserter.deliver("hi", startFocus: start).focusMoved == false)
    }

    @Test func anElementSeenOnlyOnceIsNotMovement() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 5, element: element(5))
        #expect(await rig.inserter.deliver("hi", startFocus: FocusSnapshot(pid: 5)).focusMoved == false)
        rig.pasteboard.read()
        #expect(await rig.inserter.deliver("hi", startFocus: nil).focusMoved == false)
    }

    @Test func aDifferentAppIsMovement() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 6)
        #expect(await rig.inserter.deliver("hi", startFocus: FocusSnapshot(pid: 5)).focusMoved)
    }

    @Test func leadingSpaceComesFromTheTextBeforeTheCursor() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.before = .character("o")
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == " world")
        rig.pasteboard.read()
        rig.focus.before = .character(" ")
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == "world")
    }

    @Test func spacingIsSkippedWhenThereIsNoElement() async {
        let rig = Rig()
        rig.focus.before = .character("o")
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(rig.focus.beforeReads == 0)
        #expect(result.finalText == "world")
    }

    @Test func boundaryDiagnosticsClassifyContinuationWithoutLeakingTextOrChangingTheDestination() async {
        var diagnostics: [String] = []
        let rig = Rig(observeBoundary: { diagnostics.append($0.metadata) })
        rig.focus.current = FocusSnapshot(
            pid: 100, bundleID: "com.stablyai.orca", windowTitle: "Private window title",
            role: "AXTextField", element: element(100), focusedOwnerPID: 100)
        rig.focus.before = .start
        _ = await rig.inserter.deliver("Private first sentence.", startFocus: nil)
        rig.pasteboard.read()
        let result = await rig.inserter.deliver("Private next sentence.", startFocus: nil)
        #expect(result.finalText == " Private next sentence.")
        #expect(rig.poster.targetPIDs == [100, 100])
        #expect(
            diagnostics == [
                "source=accessibility preceding=start continuation=no-previous-paste separator=none frontmostPID=100 focusedOwnerPID=100",
                "source=continuation preceding=punctuation continuation=available separator=space frontmostPID=100 focusedOwnerPID=100",
            ])
        #expect(!diagnostics.joined().contains("Private"))
    }

    @Test func pasteIsRefusedWhenTheFocusedElementBelongsToAnotherProcess() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextField", element: element(100), focusedOwnerPID: 101, focusedApplicationPID: 101)
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .clipboardOnly && result.finalText == "hello")
        #expect(rig.poster.posts == 0)
        #expect(rig.pasteboard.publishedText == "hello")
    }

    @Test func pasteIsRefusedWhenOwnershipChangesDuringPreparation() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextField", element: element(100), focusedOwnerPID: 100)
        rig.focus.afterBeforeRead = {
            rig.focus.current.focusedOwnerPID = 101; rig.focus.current.focusedApplicationPID = 101
        }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .clipboardOnly)
        #expect(rig.poster.posts == 0)
    }

    @Test func longPasteIsRefusedWhenTheFocusedElementBelongsToAnotherProcess() async {
        let rig = Rig(chunks: true)
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextField", element: element(100), focusedOwnerPID: 101, focusedApplicationPID: 101)
        let result = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        #expect(result.method == .clipboardOnly)
        #expect(rig.poster.posts == 0)
    }

    @Test func longPasteStopsWhenOwnershipChangesBetweenParts() async {
        let rig = Rig(chunks: true)
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextField", element: element(100), focusedOwnerPID: 100)
        rig.poster.onPost = {
            Task { @MainActor in
                rig.pasteboard.read()
                rig.focus.current.focusedOwnerPID = 101
                rig.focus.current.focusedApplicationPID = 101
            }
        }
        let result = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        #expect(rig.poster.posts == 1)
        #expect(result.outcome == .partialPaste)
        rig.pending.runAll()
    }

    @Test func pasteProceedsWhenARendererProcessOwnsTheFieldInsideTheFrontmostApp() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(
            pid: 100, role: "AXTextField", element: element(100),
            focusedOwnerPID: 101, focusedApplicationPID: 100)
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste)
        #expect(rig.poster.posts == 1)
    }

    @Test func pasteProceedsWhenTheFocusedAncestryIsUnreadable() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(
            pid: 100, role: "AXTextField", element: element(100),
            focusedOwnerPID: 101, focusedApplicationPID: nil)
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste)
        #expect(rig.poster.posts == 1)
    }

    @Test func pasteProceedsWhenTheFocusedOwnerIsUnknown() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXTextField", element: element(100), focusedOwnerPID: nil)
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste)
        #expect(rig.poster.posts == 1)
    }

    @Test func boundaryDiagnosticsDistinguishUnavailableAndChangedInput() async {
        var diagnostics: [String] = []
        let rig = Rig(observeBoundary: { diagnostics.append($0.metadata) })
        _ = await rig.inserter.deliver("first", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = nil
        _ = await rig.inserter.deliver("second", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = 2
        _ = await rig.inserter.deliver("third", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = 3
        _ = await rig.inserter.deliver("fourth", startFocus: nil)
        #expect(diagnostics.count == 4)
        #expect(diagnostics.dropFirst().map { $0.contains("continuation=input-unavailable") } == [true, true, false])
        #expect(diagnostics.last?.contains("continuation=input-changed") == true)
        #expect(diagnostics.last?.contains("focusedOwnerPID=unknown") == true)
    }

    @Test func boundaryDiagnosticsClassifyReadableContextAndNewline() async {
        var diagnostics: [String] = []
        let rig = Rig(observeBoundary: { diagnostics.append($0.metadata) })
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.before = .character("秘密".last!)
        _ = await rig.inserter.deliver("confidential", startFocus: nil)
        rig.pasteboard.read()
        rig.focus.before = .character("x")
        _ = await rig.inserter.deliver("- confidential item", startFocus: nil)
        #expect(
            diagnostics == [
                "source=accessibility preceding=letter continuation=not-needed separator=none frontmostPID=100 focusedOwnerPID=unknown",
                "source=accessibility preceding=letter continuation=not-needed separator=newline frontmostPID=100 focusedOwnerPID=unknown",
            ])
        #expect(!diagnostics.joined().contains("秘密"))
        #expect(!diagnostics.joined().contains("confidential"))
    }

    @Test(arguments: ["target-changed", "element-changed", "outside-window", "future-paste"])
    func boundaryDiagnosticsExplainRejectedContinuation(reason: String) async {
        var diagnostics: [String] = []
        let rig = Rig(observeBoundary: { diagnostics.append($0.metadata) })
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        _ = await rig.inserter.deliver("private first", startFocus: nil)
        rig.pasteboard.read()
        switch reason {
        case "target-changed": rig.focus.current.pid = 200
        case "element-changed": rig.focus.current.element = element(101)
        case "outside-window": rig.clock.advance(TextInserter.continuationWindow + 1)
        case "future-paste": rig.clock.advance(-1)
        default: Issue.record("Unexpected fixture")
        }
        let result = await rig.inserter.deliver("private second", startFocus: nil)
        #expect(result.finalText == "private second")
        let expected = reason == "future-paste" ? "outside-window" : reason
        #expect(diagnostics.last?.contains("continuation=\(expected)") == true)
        #expect(diagnostics.last?.contains("source=unknown preceding=unknown") == true)
    }

    @Test func focusedOwnerDiagnosticReadsOnlyTheAXHandlePID() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let focused = FocusedElement(AXUIElementCreateApplication(pid))
        #expect(AccessibilityFocusReader().ownerPID(of: focused) == pid)
    }

    @Test func theRealSecureFieldDetectorReadsSubroleAndDefaultsToNotSecure() {
        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let reader = AccessibilityFocusReader()
        #expect(reader.isSecure(element, subrole: kAXSecureTextFieldSubrole as String))
        #expect(!reader.isSecure(element, subrole: "AXTextField"))
        #expect(!reader.isSecure(element, subrole: nil))
    }

    @Test func boundaryDiagnosticsDoNotRunForSecureOrRefusedTargets() async {
        var diagnostics: [String] = []
        let rig = Rig(observeBoundary: { diagnostics.append($0.metadata) })
        rig.focus.current = FocusSnapshot(pid: 100, isSecure: true)
        _ = await rig.inserter.deliver("secret", startFocus: nil)
        rig.pasteboard.read()
        rig.focus.current = FocusSnapshot(pid: 100, role: "AXButton")
        _ = await rig.inserter.deliver("secret", startFocus: nil)
        #expect(diagnostics.isEmpty)
    }

    // MARK: - Continuing after our own last paste when the text before the cursor can't be read

    @Test func twoDeliveriesToTheSameAppWithNoReadableContextGetASpaceBetween() async {
        let rig = Rig()
        #expect(await rig.inserter.deliver("My name is Hove.", startFocus: nil).finalText == "My name is Hove.")
        rig.pasteboard.read()
        rig.clock.advance(30)
        #expect(await rig.inserter.deliver("Damn, can you check", startFocus: nil).finalText == " Damn, can you check")
    }

    @Test(arguments: [false, true])
    func staleOrcaContextCannotJoinConsecutiveSentences(reportsSpace: Bool) async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.stablyai.orca", role: "AXTextField", element: element(100))
        rig.focus.before = reportsSpace ? .character(" ") : .start
        _ = await rig.inserter.deliver("This sentence is running together.", startFocus: nil)
        rig.pasteboard.read()
        rig.clock.advance(15)
        #expect(await rig.inserter.deliver("It doesn't seem like spacing works.", startFocus: nil).finalText == " It doesn't seem like spacing works.")
    }

    @Test func submittingOrMovingWithinOrcaDoesNotReuseTheOldSentenceEnding() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.stablyai.orca", role: "AXTextField", element: element(100))
        rig.focus.before = .start
        _ = await rig.inserter.deliver("Previous message.", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = 1
        #expect(await rig.inserter.deliver("New message.", startFocus: nil).finalText == "New message.")
    }

    @Test func aKeyPressBetweenDeliveriesGetsNoSpace() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("My name is Hove.", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = 1
        #expect(await rig.inserter.deliver("Damn, can you check", startFocus: nil).finalText == "Damn, can you check")
    }

    @Test func aClickBetweenDeliveriesGetsNoSpaceAndOnlyTheNextOneRearms() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("one", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = 5
        #expect(await rig.inserter.deliver("two", startFocus: nil).finalText == "two")
        rig.pasteboard.read()
        #expect(await rig.inserter.deliver("three", startFocus: nil).finalText == " three")
    }

    @Test func theInputCountIsTakenAfterThePasteEventGoesOut() async {
        let rig = Rig()
        let input = rig.input
        rig.poster.onPost = { input.value = (input.value ?? 0) + 2 }
        _ = await rig.inserter.deliver("one", startFocus: nil)
        rig.pasteboard.read()
        #expect(await rig.inserter.deliver("two", startFocus: nil).finalText == " two")
    }

    @Test func unknownInputGetsNoSpace() async {
        let rig = Rig()
        rig.input.value = nil
        _ = await rig.inserter.deliver("one", startFocus: nil)
        rig.pasteboard.read()
        #expect(await rig.inserter.deliver("two", startFocus: nil).finalText == "two")
        rig.pasteboard.read()
        rig.input.value = 0
        _ = await rig.inserter.deliver("three", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = nil
        #expect(await rig.inserter.deliver("four", startFocus: nil).finalText == "four")
    }

    @Test func aReadableContextIgnoresTheInputCount() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        rig.input.value = 9
        rig.focus.before = .character("o")
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == " world")
    }

    @Test func aListAfterAnUnreadablePasteStartsOnANewLineAndKeepsTheContinuation() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("Groceries:", startFocus: nil)
        rig.pasteboard.read()
        rig.clock.advance(30)
        #expect(await rig.inserter.deliver("- Milk\n- Eggs", startFocus: nil).finalText == "\n- Milk\n- Eggs")
        rig.pasteboard.read()
        rig.clock.advance(30)
        #expect(await rig.inserter.deliver("Thanks", startFocus: nil).finalText == " Thanks")
    }

    @Test func aResultStartingWithANewlineGetsNoLeadingSpace() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("Hello", startFocus: nil)
        rig.pasteboard.read()
        #expect(await rig.inserter.deliver("\nWorld", startFocus: nil).finalText == "\nWorld")
    }

    @Test func theFirstEverDeliveryGetsNoSpace() async {
        let rig = Rig()
        #expect(await rig.inserter.deliver("hello", startFocus: nil).finalText == "hello")
    }

    @Test func aDifferentAppGetsNoSpace() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        rig.focus.current = FocusSnapshot(pid: 200, bundleID: "com.example.other")
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == "world")
    }

    @Test func aDifferentFocusedElementInTheSameAppGetsNoSpace() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(101))
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == "world")
    }

    @Test func outsideTheWindowGetsNoSpace() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        rig.clock.advance(TextInserter.continuationWindow + 1)
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == "world")
    }

    @Test func atTheEdgeOfTheWindowStillGetsASpace() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        rig.clock.advance(TextInserter.continuationWindow)
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == " world")
    }

    @Test func aPreviousPasteEndingInNewlineSpaceOrOpenerGetsNoSpace() async {
        for ending in ["hello\n", "hello ", "hello ("] {
            let rig = Rig()
            _ = await rig.inserter.deliver(ending, startFocus: nil)
            rig.pasteboard.read()
            #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == "world")
        }
    }

    @Test func readableContextOverridesTheFallbackBothWays() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        rig.focus.before = .character(" ")
        #expect(await rig.inserter.deliver("world", startFocus: nil).finalText == "world")
        rig.pasteboard.read()
        rig.focus.before = .start
        #expect(await rig.inserter.deliver("again", startFocus: nil).finalText == "again")

        let other = Rig()
        other.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
        other.focus.before = .character("x")
        _ = await other.inserter.deliver("hello.", startFocus: nil)
        other.pasteboard.read()
        #expect(await other.inserter.deliver("world", startFocus: nil).finalText == " world")
        // Last paste ended in a space-free opener, but the field says a word precedes the cursor.
        let third = Rig()
        third.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
        _ = await third.inserter.deliver("hello (", startFocus: nil)
        third.pasteboard.read()
        third.focus.before = .character("o")
        #expect(await third.inserter.deliver("world", startFocus: nil).finalText == " world")
    }

    @Test func aClipboardOnlyDeliveryIsNotTheLastPaste() async {
        let rig = Rig()
        _ = await rig.inserter.deliver("first.", startFocus: nil)
        rig.pasteboard.read()
        rig.poster.succeeds = false
        #expect(await rig.inserter.deliver("lost", startFocus: nil).method == .clipboardOnly)
        rig.pasteboard.read()
        rig.poster.succeeds = true
        // Memory still holds "first." so a space is added, not driven by "lost".
        #expect(await rig.inserter.deliver("next", startFocus: nil).finalText == " next")

        let fresh = Rig()
        fresh.poster.succeeds = false
        _ = await fresh.inserter.deliver("lost", startFocus: nil)
        fresh.poster.succeeds = true
        #expect(await fresh.inserter.deliver("next", startFocus: nil).finalText == "next")

        let nothing = Rig()
        nothing.focus.current = FocusSnapshot()
        _ = await nothing.inserter.deliver("lost", startFocus: nil)
        nothing.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app")
        #expect(await nothing.inserter.deliver("next", startFocus: nil).finalText == "next")
    }

    @Test func nothingFrontmostLeavesTheTextOnTheClipboardWithoutRestoring() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot()
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .clipboardOnly)
        #expect(result.finalText == "hello")
        #expect(rig.poster.posts == 0)
        #expect(rig.pending.works.isEmpty)
        #expect(rig.pasteboard.contents.items.first?.contains(text("hello")) == true)
    }

    @Test func aFailedPostLeavesTheTextOnTheClipboard() async {
        let rig = Rig()
        rig.poster.succeeds = false
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .clipboardOnly)
        #expect(result.outcome == .failed("paste event could not be posted"))
        #expect(rig.pending.works.isEmpty)
        #expect(rig.pasteboard.contents.items.first?.contains(text("hello")) == true)
    }

    @Test func emptyTextDoesNothing() async {
        let rig = Rig()
        let result = await rig.inserter.deliver("", startFocus: nil)
        #expect(result.method == .none)
        #expect(rig.pasteboard.writes.isEmpty)
    }

    @Test func pasteLastRepastesTheLastTranscriptAndCopyLastKeepsIt() async {
        let rig = Rig()
        #expect(await rig.inserter.pasteLast() == nil)
        #expect(rig.inserter.copyLast() == false)

        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pending.runAll()
        let again = await rig.inserter.pasteLast()
        #expect(again?.method == .paste)
        #expect(again?.finalText == " hello")
        #expect(rig.poster.posts == 2)

        #expect(rig.inserter.copyLast())
        rig.pending.runAll()
        #expect(rig.pasteboard.contents.items.first?.contains(text("hello")) == true)
        #expect(rig.pasteboard.writes.last?.markers.contains("org.nspasteboard.ConcealedType") == true)
    }

    // MARK: - The paste key

    @Test func theResolvedKeyIsTheOneThatIsPosted() async {
        let rig = Rig()
        rig.keys.code = 47
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.keyCodes == [47])
    }

    @Test func noPasteKeyFailsLoudlyAndLeavesTheTextOnTheClipboard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.keys.code = nil
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .clipboardOnly)
        #expect(result.outcome == .failed("no paste key in this keyboard layout"))
        #expect(result.finalText == "hello")
        #expect(rig.poster.posts == 0)
        #expect(rig.pending.works.isEmpty)
        #expect(rig.pasteboard.contents.items.first?.contains(text("hello")) == true)
        #expect(DeliveryCard.forDelivery(result, transcript: "hello")?.kind == .pasteFailed)
    }

    @Test func noPasteKeyWithTheScreenAwayWritesNothingToTheClipboard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.keys.code = nil
        var checks = 0
        // Clear at the start of delivery, away by the time the missing key is found.
        let result = await rig.inserter.deliver(
            "hello", startFocus: nil, releaseFocus: nil, take: nil,
            hold: {
                checks += 1
                return checks > 1
            })
        #expect(result.method == .none && result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(result.finalText == "hello")
        #expect(rig.pasteboard.writes.isEmpty && rig.poster.posts == 0)
        #expect(rig.pasteboard.contents == original)
    }

    // MARK: - Read receipts

    /// Lets the hop from the pasteboard's callback to the main actor run.
    private func hop() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Waits for the hop to land `condition`.
    private func hop(until condition: @MainActor () -> Bool) async {
        await pollUntil(condition)
    }

    @Test func aReceiptRestoresTheClipboard200msLater() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.pending.delays == [PasteboardSession.receiptCap])
        rig.pasteboard.read()
        await hop { rig.pending.delays.count >= 2 }
        #expect(rig.pending.delays == [PasteboardSession.receiptCap, 0.2])
        #expect(rig.pasteboard.contents != original)
        rig.pending.run(0.2)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func clipboardTextIsTheUsersCopyWhileARestoreIsPending() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("user copy")]])
        _ = await rig.inserter.deliver("first dictation", startFocus: nil)
        #expect(rig.pasteboard.publishedText == "first dictation")
        #expect(await rig.inserter.clipboardText(budget: 1) == "user copy")
        rig.pending.run(PasteboardSession.receiptCap)
        #expect(await rig.inserter.clipboardText(budget: 1) == "user copy")
    }

    @Test func clipboardTextGivesUpOnAReadThatOutlastsItsBudget() async {
        let gate = DispatchSemaphore(value: 0)
        let read: @Sendable () -> String? = {
            _ = gate.wait(timeout: .now() + 30)
            return "late"
        }
        // The read stays parked until the signal below, so getting a value back at all means the budget cut it off. The
        // 5s ceiling is a generous backstop, not the measurement: it catches a budget that got slow but is still finite.
        let started = ContinuousClock.now
        let text = await BoundedBackgroundRead.run(budget: 0.05, timedOut: String?.none) { _ in read() }
        gate.signal()
        #expect(text == nil)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func aGuardedClipboardReadReturnsTheTextWhenThePasteboardDidNotChange() {
        let text = ChangeGuardedRead.run(capturedCount: 4, currentCount: { 4 }, read: { "user copy" })
        #expect(text == "user copy")
    }

    @Test func aGuardedClipboardReadIsNilWhenThePasteboardChangedBeforeTheRead() {
        let ran = LockedFlag()
        let text = ChangeGuardedRead.run(
            capturedCount: 4, currentCount: { 5 },
            read: {
                ran.set()
                return "pasted transcript"
            })
        #expect(text == nil)
        #expect(!ran.value)
    }

    @Test func aGuardedClipboardReadIsNilWhenThePasteboardChangedDuringTheRead() {
        let count = LockedCount(4)
        let text = ChangeGuardedRead.run(
            capturedCount: 4, currentCount: { count.value },
            read: {
                count.bump()
                return "pasted transcript"
            })
        #expect(text == nil)
    }

    @Test func clipboardTextPrefersAnExternalWriteDuringThePendingWindow() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("user copy")]])
        _ = await rig.inserter.deliver("first dictation", startFocus: nil)
        rig.pasteboard.externalCopy("newer copy")
        #expect(await rig.inserter.clipboardText(budget: 1) == "newer copy")
    }

    @Test func clipboardTextAfterAClipboardOnlyDeliveryIsTheTranscript() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.keys.code = nil
        let result = await rig.inserter.deliver("left behind", startFocus: nil)
        #expect(result.method == .clipboardOnly)
        #expect(await rig.inserter.clipboardText(budget: 1) == "left behind")
    }

    @Test func theRestoreWaitsForTheLastReceipt() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        await hop { rig.pending.delays.count >= 2 }
        rig.pasteboard.read()
        await hop { rig.pending.delays.count >= 3 }
        #expect(rig.pending.delays == [PasteboardSession.receiptCap, 0.2, 0.2])
        // The first receipt's timer fires, but a later receipt moved the deadline.
        rig.pending.runFirst(0.2) {}
        #expect(rig.pasteboard.contents != original)
        rig.pending.run(0.2)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func noReceiptRestoresAtTheCap() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(PasteboardSession.receiptCap == 8)
        rig.pending.run(PasteboardSession.receiptCap)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func aMovedChangeCountMeansNoRestoreAfterAReceipt() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.read()
        await hop { rig.pending.delays.contains(0.2) }
        rig.pasteboard.externalCopy("user copied this")
        rig.pending.run(0.2)
        #expect(rig.pasteboard.contents.items == [[text("user copied this")]])
    }

    @Test func aReadBeforeTheChordIsNotAReceiptAndRestoresOnAFixedDelay() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        let board = rig.pasteboard
        rig.poster.onPost = { board.read() }
        var verified: [PasteVerification] = []
        rig.inserter.observeVerification { verified.append($0) }
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        await hop()
        await rig.inserter.waitForVerification()
        #expect(rig.pending.delays == [PasteboardSession.unobservedDelay])
        rig.pending.run(PasteboardSession.unobservedDelay)
        #expect(rig.pasteboard.contents == original)
        #expect(verified.count == 1 && verified.first?.receiptMs == nil)
    }

    @Test func aStaleReceiptFromAnEarlierPasteIsIgnored() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("one", startFocus: nil)
        let stale = rig.pasteboard.onRead
        rig.pasteboard.read()
        await hop()
        _ = await rig.inserter.deliver("two", startFocus: nil)
        let settledTimers = rig.pending.delays.filter { $0 == 0.2 }.count
        stale?()
        await hop()
        #expect(rig.pending.delays.filter { $0 == 0.2 }.count == settledTimers)
        rig.pasteboard.read()
        await hop { rig.pending.delays.filter { $0 == 0.2 }.count > settledTimers }
        #expect(rig.pending.delays.filter { $0 == 0.2 }.count == settledTimers + 1)
        rig.pending.run(0.2)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func aReceiptAfterACopyDoesNotRestore() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        let promise = rig.pasteboard.onRead
        #expect(rig.inserter.copyLast())
        promise?()
        await hop()
        rig.pending.runAll()
        #expect(rig.pasteboard.contents.items.first?.contains(text("hello")) == true)
    }

    // MARK: - Refusing a target that can't take text

    @Test func aButtonIsRefusedAndTheTextStaysOnTheClipboard() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXButton", element: element(100))
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .clipboardOnly && result.outcome == .unknown)
        #expect(result.finalText == "hello")
        #expect(rig.poster.posts == 0 && rig.pending.works.isEmpty)
        #expect(rig.pasteboard.contents.items.first?.contains(text("hello")) == true)
        #expect(DeliveryCard.forDelivery(result, transcript: "hello")?.kind == .nowhere)
        #expect(result.verificationID == nil)
    }

    @Test func containersAndUnknownRolesPasteAnyway() async {
        for role in ["AXWebArea", "AXGroup", "AXWindow", "AXScrollArea", "AXNothingWeKnow", nil] {
            let rig = Rig()
            rig.focus.current = FocusSnapshot(pid: 100, role: role, element: element(100))
            #expect(await rig.inserter.deliver("hello", startFocus: nil).method == .paste, "\(role ?? "nil")")
        }
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100)
        #expect(await rig.inserter.deliver("hello", startFocus: nil).method == .paste)
    }

    @Test func staticTextIsRefusedOnlyWhenItsTextCannotBeSet() async {
        let fixed = Rig()
        fixed.focus.current = FocusSnapshot(pid: 100, role: "AXStaticText", isTextSettable: false, element: element(100))
        #expect(await fixed.inserter.deliver("hello", startFocus: nil).method == .clipboardOnly)
        let field = Rig()
        field.focus.current = FocusSnapshot(pid: 100, role: "AXStaticText", isTextSettable: true, element: element(100))
        #expect(await field.inserter.deliver("hello", startFocus: nil).method == .paste)
    }

    // MARK: - The read-back

    private static let before = FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))

    private func verified(_ rig: Rig, readings: [FieldReading], text: String = "world", armReturn: Bool = false) async -> [PasteVerification] {
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        rig.focus.readings = readings
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        let result = await rig.inserter.deliver(text, startFocus: nil)
        if armReturn { rig.inserter.armReturn(after: result) }
        await rig.inserter.waitForVerification()
        return seen
    }

    @Test func deliverDoesNotWaitForTheReadBack() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.method == .paste && result.verificationID != nil)
        #expect(seen.isEmpty)
        await rig.inserter.waitForVerification()
        #expect(seen.count == 1)
    }

    @Test func aFieldThatNeverChangedIsNotLanded() async {
        let rig = Rig()
        let seen = await verified(rig, readings: [Self.before])
        #expect(seen.map(\.verdict) == [.notLanded])
        #expect(seen.first?.id == 1)
        #expect(rig.focus.reads == 5)
        #expect(rig.poster.posts == 1)
    }

    @Test func aTerminalScreenDoesNotProveThatInputWasLost() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.apple.Terminal", role: "AXTextArea", element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
        #expect(seen.map(\.verdict) == [.unknown])
    }

    @Test func anUnchangedOrcaFieldDoesNotProveThatInputWasLost() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.stablyai.orca", role: "AXTextField", element: element(100))
        rig.focus.readings = [Self.before]
        rig.poster.onPost = { rig.pasteboard.read() }
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(seen.allSatisfy { DeliveryCard.forVerdict($0.verdict, transcript: "world") == nil })
    }

    @Test func anOrcaFieldThatActuallyUpdatesCanStillConfirmDelivery() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.stablyai.orca", role: "AXTextField", element: element(100))
        rig.focus.readings = [Self.before, FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.confirmed])
    }

    @Test func aFieldThatGrewIsConfirmedAtTheFirstReadAndStopsReading() async {
        let rig = Rig()
        let grown = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))
        let seen = await verified(rig, readings: [Self.before, grown])
        #expect(seen.map(\.verdict) == [.confirmed])
        #expect(rig.focus.reads == 2)
    }

    @Test func aLateLandingIsStillConfirmed() async {
        let rig = Rig()
        let grown = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))
        let seen = await verified(rig, readings: [Self.before, Self.before, Self.before, grown])
        #expect(seen.map(\.verdict) == [.confirmed])
    }

    @Test(arguments: [0.1, 0.4]) func readBackOffsetsIncludeAccessibilityReadTime(readDuration: TimeInterval) async {
        let rig = Rig(advancesSleepClock: true)
        var postedAt: ContinuousClock.Instant?
        var readTimes: [TimeInterval] = []
        rig.poster.onPost = { postedAt = rig.clock.instant }
        rig.focus.afterFieldRead = {
            guard let postedAt else { return }
            let elapsed = postedAt.duration(to: rig.clock.instant).components
            readTimes.append(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            rig.clock.advance(readDuration)
        }
        let seen = await verified(rig, readings: [Self.before])
        let expected = readDuration == 0.1 ? [0.15, 0.35, 0.65, 1.0] : [0.15, 0.65, 1.05]
        #expect(seen.map(\.verdict) == [readDuration == 0.1 ? .notLanded : .unknown])
        #expect(readTimes.count == expected.count)
        for (actual, wanted) in zip(readTimes, expected) {
            #expect(abs(actual - wanted) < 0.000_001)
        }
    }

    @Test func aStalledReadBackDoesNotCountMissedChecksAsNotLanded() async {
        let rig = Rig(gated: true)
        defer { rig.gate.open(); rig.inserter.cancelVerification() }
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        await hop { rig.gate.parkedCount == 1 }
        rig.clock.advance(1.1)
        rig.gate.open()
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.unknown])
    }

    @Test func aLateFinalReadCannotProveNotLanded() async {
        let rig = Rig(advancesSleepClock: true)
        var posted = false
        var reads = 0
        rig.poster.onPost = { posted = true }
        rig.focus.afterFieldRead = {
            guard posted else { return }
            reads += 1
            if reads == 3 { rig.clock.advance(0.5) }
        }
        let seen = await verified(rig, readings: [Self.before])
        #expect(reads == 4)
        #expect(seen.map(\.verdict) == [.unknown])
    }

    @Test func inputInBetweenIsUnknown() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        rig.input.value = 3
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.unknown])
    }

    @Test func anExpandedSelectionInAnUnreadableFieldDoesNotSendReturn() async {
        let rig = Rig(sendsReturn: { _ in true })
        let before = FieldReading(value: nil, length: 5, selection: NSRange(location: 5, length: 0))
        let selected = FieldReading(value: nil, length: 11, selection: NSRange(location: 5, length: 6))
        let seen = await verified(rig, readings: [before, selected], armReturn: true)
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func anUnknownInputCountIsUnknown() async {
        let rig = Rig()
        rig.input.value = nil
        let seen = await verified(rig, readings: [Self.before])
        #expect(seen.map(\.verdict) == [.unknown])
    }

    @Test func focusMovingIsUnknown() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        rig.focus.current = FocusSnapshot(pid: 100, element: element(101))
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.focus.reads == 1)
    }

    @Test func aFieldThatTurnsSecureIsNotRead() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        rig.focus.current = FocusSnapshot(pid: 100, isSecure: true, element: element(100))
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.focus.reads == 1)
    }

    @Test func anUnreadableFieldIsUnknown() async {
        let rig = Rig()
        let seen = await verified(rig, readings: [])
        #expect(seen.map(\.verdict) == [.unknown])
    }

    @Test func noFocusedElementMeansNothingToRead() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100)
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.focus.reads == 0)
    }

    @Test func anEarlySyncReadDoesNotReturnTheClipboardBeforeTheFieldShowsThePaste() async {
        let rig = Rig(gated: true)
        defer { rig.gate.open(); rig.inserter.cancelVerification() }
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        let grown = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))
        rig.focus.readings = [Self.before, Self.before, grown]
        rig.inserter.observeVerification { _ in }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        #expect(rig.pending.delays == [PasteboardSession.receiptCap, PasteboardSession.fieldHoldCap])
        // A clipboard sync reads the promise at once; its settle comes due while the field still reads as before.
        rig.pasteboard.read()
        await hop { rig.pending.delays.contains(PasteboardSession.receiptSettle) }
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.contents != original)
        #expect(rig.inserter.isRestorePending)
        // The slow target reads, pastes, and the read-back sees the text: the clipboard goes back at once.
        rig.pasteboard.read()
        rig.gate.open()
        await rig.inserter.waitForVerification()
        // That read means the target is still taking the text; the clipboard goes back on its settle.
        #expect(rig.pasteboard.contents != original)
        await hop { rig.pending.delays.filter { $0 == PasteboardSession.receiptSettle }.count >= 2 }
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.contents == original)
        #expect(!rig.inserter.isRestorePending)
    }

    @Test func aNextPasteKeepsWaitingWhileTheFieldHoldIsOn() async {
        let rig = Rig(chunks: true, gated: true)
        defer { rig.gate.open(); rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        rig.focus.readings = [Self.before]
        rig.inserter.observeVerification { _ in }
        _ = await rig.inserter.deliver("first", startFocus: nil)
        rig.pasteboard.read()
        await hop { rig.pending.delays.contains(PasteboardSession.receiptSettle) }
        var holdPolls = 0
        rig.pauses.observe = { delay in
            guard delay == 0.02 else { return }
            holdPolls += 1
            // The receipts have settled, but the field hasn't shown the text: the first paste is still the lease.
            if holdPolls < 4 { #expect(rig.poster.posts == 1) }
            if holdPolls == 4 { rig.pending.run(PasteboardSession.fieldHoldCap) }
        }
        _ = await rig.inserter.deliver("second", startFocus: nil)
        #expect(holdPolls >= 4)
    }

    @Test func aHoldConfirmedRestoreWithNoReceiptsStillSettlesTheNextPaste() async {
        let rig = Rig(chunks: true, gated: true)
        defer { rig.gate.open(); rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        let grown = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))
        rig.focus.readings = [Self.before, Self.before, grown]
        rig.inserter.observeVerification { _ in }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        var polls = 0
        rig.pauses.observe = { delay in
            guard delay == 0.02 else { return }
            polls += 1
            if rig.pending.delays.contains(PasteboardSession.receiptSettle) {
                rig.pending.run(PasteboardSession.receiptSettle)
            } else if polls == 3 {
                rig.gate.openVerification()
            }
        }
        let second = await rig.inserter.deliver("again", startFocus: nil)
        #expect(second.method == .paste)
        #expect(rig.poster.posts == 2)
    }

    @Test func anUnreadableFieldKeepsTheReceiptOnlyRestore() async {
        let rig = Rig()
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        rig.focus.readings = []
        rig.inserter.observeVerification { _ in }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        #expect(rig.pending.delays == [PasteboardSession.receiptCap])
        rig.pasteboard.read()
        await hop { rig.pending.delays.contains(PasteboardSession.receiptSettle) }
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.contents == original)
    }

    @Test func terminationDuringAFieldHoldRestoresOffTheReceiptAlone() async {
        let rig = Rig()
        defer { rig.inserter.cancelVerification() }
        rig.pasteboard.contents = original
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        rig.focus.readings = [Self.before]
        rig.inserter.observeVerification { _ in }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        #expect(rig.pending.delays.contains(PasteboardSession.fieldHoldCap))
        rig.pasteboard.read()
        await hop { rig.pending.delays.contains(PasteboardSession.receiptSettle) }
        await rig.inserter.prepareForTermination()
        #expect(rig.pasteboard.contents == original)
        #expect(!rig.inserter.isRestorePending)
    }

    @Test func theReceiptTimeRidesAlongWithTheVerdict() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [
            Self.before, FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0)),
        ]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        rig.pasteboard.read()
        await hop { rig.pending.delays.contains(PasteboardSession.receiptSettle) }
        #expect(rig.pending.delays.contains(PasteboardSession.receiptSettle))
        await rig.inserter.waitForVerification()
        #expect((seen.first?.receiptMs ?? -1) >= 0)
    }

    @Test func aNewerDeliveryRetiresTheOlderReadBack() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        // The older read-back is parked at its first sleep. Delivery waits on the previous paste's field hold, which a
        // read-back left running would lift and report from, so without the park the order depends on the scheduler.
        rig.gate.closed = true
        rig.gate.parksOneSleep = true
        let first = await rig.inserter.deliver("one", startFocus: nil)
        await hop(until: { rig.gate.parkedCount == 1 })
        #expect(rig.gate.parkedCount == 1)
        rig.pasteboard.read()
        let second = await rig.inserter.deliver("two", startFocus: nil)
        rig.gate.open()
        await rig.inserter.waitForVerification()
        // The cancelled read-back ends its entry as unknown (the row deliberately stays unknown), once, before the
        // newer one reports, so the listener holds nothing for the older take.
        #expect(seen.map(\.id) == [first.verificationID, second.verificationID])
        #expect(seen.first?.verdict == .unknown)
        #expect(first.verificationID != second.verificationID)
    }

    @Test func cancellingTheReadBackEndsItAsUnknownAndNeverRepastes() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, element: element(100))
        rig.focus.readings = [Self.before]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("one", startFocus: nil)
        rig.inserter.cancelVerification()
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.unknown])
        rig.inserter.cancelVerification()
        #expect(seen.count == 1)
        #expect(rig.poster.posts == 1)
    }

    @Test func resultsMapOntoTheStoreVocabulary() {
        func result(_ method: DeliveryResult.Method, _ outcome: DeliveryResult.Outcome) -> DeliveryResult {
            DeliveryResult(method: method, outcome: outcome, focusMoved: false, target: nil, finalText: "")
        }
        #expect(result(.paste, .unknown).storeMethod == "paste")
        #expect(result(.clipboardOnly, .unknown).storeMethod == "clipboard only")
        #expect(result(.none, .secureDiscard).storeMethod == "none")
        #expect(result(.none, .secureDiscard).storeOutcome == "secure discard")
        #expect(result(.clipboardOnly, .failed("x")).storeOutcome == "not landed")
        #expect(result(.paste, .unknown).storeOutcome == "unknown")
        #expect(DeliveryCard.forDelivery(result(.paste, .unknown), transcript: "x") == nil)
    }

    @Test func snapshotConvertsToTheStoreTarget() {
        let snapshot = FocusSnapshot(
            pid: 3, bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Shopping", role: "AXTextArea", isSecure: false
        )
        let target = snapshot.target
        #expect(target.bundleID == "com.apple.Notes")
        #expect(target.appName == "Notes")
        #expect(target.windowTitle == "Shopping")
        #expect(target.fieldRole == "AXTextArea")
        #expect(target.isSecure == false)
    }
}

@MainActor
@Suite struct UnconfirmedSendPolicyTests {
    @Test func terminalsCantConfirmAPasteAndOtherAppsCan() {
        for id in [
            "com.apple.Terminal", "com.stablyai.orca", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
            "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "org.alacritty", "co.zeit.hyper",
        ] {
            #expect(!PasteTargetPolicy.confirmsPaste(bundleID: id))
        }
        #expect(PasteTargetPolicy.confirmsPaste(bundleID: "com.example.app"))
        #expect(PasteTargetPolicy.confirmsPaste(bundleID: nil))
    }
}

@MainActor
@Suite struct UnconfirmedSendTests {
    private let terminal = "com.apple.Terminal"
    private static let before = FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))
    private static let grown = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))

    /// `timed` lets the send's own sleeps run and move the clock, while the read-back stays held.
    private func rig(
        optedIn: Bool = true, bundleID: String? = nil, elementKnown: Bool = true, timed: Bool = false, chord: SendChord = .returnKey
    ) -> Rig {
        let id = bundleID ?? terminal
        let rig = Rig(sendsReturn: { optedIn && $0 == id }, sendChord: { chord }, gated: true, advancesSleepClock: timed)
        if timed { rig.gate.delayClosed = false }
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: id, role: "AXTextArea", element: elementKnown ? element(100) : nil)
        rig.focus.readings = [Self.before, Self.grown]
        rig.inserter.observeVerification { _ in }
        return rig
    }

    /// Delivers and arms; returns the pending send so a test can await it after changing the world. The terminal
    /// reads the paste unless `read` is false.
    private func arm(_ rig: Rig, read: Bool = true) async -> Task<Void, Never>? {
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        if read { rig.pasteboard.read() }
        rig.inserter.armReturn(after: result)
        return rig.inserter.unconfirmedSend
    }

    private func elapsed(_ rig: Rig, since start: ContinuousClock.Instant) -> TimeInterval {
        (rig.clock.instant - start) / .seconds(1)
    }

    @Test func aReceiptAt600msHoldsTheReturnUntilItHasSettled() async {
        let rig = rig(timed: true)
        var start = rig.clock.instant
        var sentAt: TimeInterval?
        rig.poster.onReturn = { sentAt = elapsed(rig, since: start) }
        var readAt: TimeInterval?
        rig.gate.onSleep = { _ in
            guard readAt == nil, elapsed(rig, since: start) >= 0.6 else { return }
            readAt = elapsed(rig, since: start)
            rig.pasteboard.read()
        }
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        start = rig.clock.instant
        rig.inserter.armReturn(after: result)
        await rig.inserter.unconfirmedSend?.value
        #expect(rig.poster.returns == [100])
        let read = readAt ?? -1, sent = sentAt ?? -1
        #expect(read >= 0.6 && read < 0.65)
        #expect(sent >= read + PasteboardSession.receiptSettle)
        #expect(sent <= TextInserter.returnWindow)
        await release(rig, nil)
        #expect(rig.poster.returns == [100])
    }

    @Test func aPromptReceiptStillSendsAtTheMinimumDelay() async {
        let rig = rig(timed: true)
        var start = rig.clock.instant
        var sentAt: TimeInterval?
        rig.poster.onReturn = { sentAt = elapsed(rig, since: start) }
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        start = rig.clock.instant
        rig.pasteboard.read()
        rig.inserter.armReturn(after: result)
        await rig.inserter.unconfirmedSend?.value
        #expect(rig.poster.returns == [100])
        #expect(sentAt == TextInserter.unconfirmedSendDelay)
        await release(rig, nil)
    }

    @Test func aTerminalReceiptSendsTheConfiguredChordOnce() async {
        let rig = rig(timed: true, chord: .controlReturn)
        let pending = await arm(rig)
        await release(rig, pending)
        #expect(rig.poster.returns == [100])
        #expect(rig.poster.sentChords == [.controlReturn])
    }

    @Test func noReceiptInsideTheSendWindowSendsNothing() async {
        let rig = rig(timed: true, chord: .controlReturn)
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        let start = rig.clock.instant
        rig.inserter.armReturn(after: result)
        let task = rig.inserter.unconfirmedSend
        #expect(task != nil)
        await task?.value
        // It waited out the window for a read that never came; nothing else stood in the Return's way.
        #expect(elapsed(rig, since: start) >= TextInserter.returnWindow - 0.001)
        #expect(rig.poster.returns.isEmpty)
        await release(rig, nil)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aReceiptTooLateToSettleInsideTheWindowSendsNothing() async {
        let rig = rig(timed: true)
        var start = rig.clock.instant
        var done = false
        rig.gate.onSleep = { _ in
            guard !done, elapsed(rig, since: start) >= TextInserter.returnWindow - 0.1 else { return }
            done = true
            rig.pasteboard.read()
        }
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        start = rig.clock.instant
        rig.inserter.armReturn(after: result)
        await rig.inserter.unconfirmedSend?.value
        #expect(done && rig.poster.returns.isEmpty)
        await release(rig, nil)
    }

    @Test(arguments: [false, true]) func aReadBeforeTheChordIsNotAReceiptForTheReturn(readAgainAfterTheChord: Bool) async {
        let rig = rig(timed: true)
        let board = rig.pasteboard
        rig.poster.onPost = { board.read() }
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        if readAgainAfterTheChord { rig.pasteboard.read() }
        rig.inserter.armReturn(after: result)
        let task = rig.inserter.unconfirmedSend
        #expect(task != nil)
        await task?.value
        #expect(rig.poster.returns == (readAgainAfterTheChord ? [100] : []))
        await release(rig, nil)
    }

    @Test func aReceiptOnANewerLeaseDoesNotReleaseTheOlderReturn() async {
        let rig = rig()
        let task = await arm(rig, read: false)
        #expect(task != nil)
        await hop(until: { rig.gate.delayParkedCount == 1 })
        // The older paste was never read and its lease ran out; the newer one is read.
        rig.pending.run(PasteboardSession.receiptCap)
        _ = await rig.inserter.deliver("two", startFocus: rig.focus.current)
        #expect(rig.poster.posts == 2)
        rig.pasteboard.read()
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aClipboardLeaseThatMovedOnWithoutADeliverySendsNothing() async {
        let rig = rig()
        // The terminal read the paste, so the send is past its receipt wait and held in its last sleep.
        let task = await arm(rig)
        await hop(until: { rig.gate.delayParkedCount == 1 })
        #expect(rig.gate.delayParkedCount == 1 && rig.poster.returns.isEmpty)
        // Copy Last takes the clipboard without a new delivery, so only the lease check after the sleep can stop this Return.
        #expect(rig.inserter.copyLast())
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    private func hop(until condition: @MainActor () -> Bool) async {
        await pollUntil(condition)
    }

    private func release(_ rig: Rig, _ task: Task<Void, Never>?) async {
        rig.gate.open()
        await task?.value
        await rig.inserter.waitForVerification()
    }

    @Test func focusMovedToAnotherOptedInTerminalSendsNothing() async {
        let rig = rig()
        let start = FocusSnapshot(pid: 5, bundleID: "com.example.start", element: element(5))
        let result = await rig.inserter.deliver("world", startFocus: start)
        #expect(result.focusMoved)
        rig.inserter.armReturn(after: result)
        #expect(rig.inserter.unconfirmedSend == nil)
        await release(rig, nil)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func focusMovedToAnotherFieldInTheSameTerminalSendsNothing() async {
        let rig = rig()
        let start = FocusSnapshot(pid: 100, bundleID: terminal, role: "AXTextArea", element: element(99))
        let result = await rig.inserter.deliver("world", startFocus: start)
        #expect(result.focusMoved)
        rig.inserter.armReturn(after: result)
        #expect(rig.inserter.unconfirmedSend == nil)
        await release(rig, nil)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func unmovedFocusInATerminalStillSends() async {
        let rig = rig()
        let start = FocusSnapshot(pid: 100, bundleID: terminal, role: "AXTextArea", element: element(100))
        let result = await rig.inserter.deliver("world", startFocus: start)
        #expect(!result.focusMoved)
        rig.pasteboard.read()
        rig.inserter.armReturn(after: result)
        await release(rig, rig.inserter.unconfirmedSend)
        #expect(rig.poster.returns == [100])
    }

    @Test func unknownStartingFieldSendsNothingInATerminal() async {
        let rig = rig()
        let result = await rig.inserter.deliver("world", startFocus: FocusSnapshot(pid: 100, bundleID: terminal))
        #expect(!result.focusMoved && !result.startTargetKnown)
        rig.inserter.armReturn(after: result)
        #expect(rig.inserter.unconfirmedSend == nil)
        await release(rig, nil)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func sendsOnceAfterTheDelayWithNoVerdict() async {
        let rig = rig()
        let task = await arm(rig)
        #expect(task != nil && rig.poster.returns.isEmpty)
        await release(rig, task)
        #expect(rig.poster.returns == [100])
    }

    @Test func aLateConfirmedVerdictDoesNotSendASecondReturn() async {
        let rig = rig(bundleID: "com.stablyai.orca")
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        let task = await arm(rig)
        rig.gate.openDelay()
        await task?.value
        #expect(rig.poster.returns == [100])
        rig.gate.openVerification()
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.confirmed])
        #expect(rig.poster.returns == [100])
    }

    @Test func aConfirmedVerdictBeforeTheDelayDoesNotSendASecondReturn() async {
        let rig = rig(bundleID: "com.stablyai.orca")
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        let task = await arm(rig)
        rig.gate.openVerification()
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.confirmed])
        #expect(rig.poster.returns.isEmpty)
        rig.gate.openDelay()
        await task?.value
        #expect(rig.poster.returns == [100])
    }

    @Test func aTargetWithoutAFocusedElementSendsNothing() async {
        let rig = rig(elementKnown: false)
        let task = await arm(rig)
        #expect(task == nil)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func theFocusedElementChangingDuringTheDelaySendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.current.element = element(101)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func theFocusedElementClosingDuringTheDelaySendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.current.element = nil
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func userInputAfterThePasteSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.input.value = 1
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func focusMovingToAnotherAppSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.current = FocusSnapshot(pid: 200, bundleID: "com.example.other", role: "AXTextArea", element: element(200))
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func sameProcessWithAnotherBundleSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.current.bundleID = "com.example.other"
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func focusMovingToAnotherElementSendsNothingWhenOneWasKnown() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.current.element = element(101)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aFocusReadThatOutlastsTheSendWindowSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.onSnapshot = { rig.clock.advance(TextInserter.returnWindow + 1) }
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aKeyPressedDuringTheFocusReadSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.onSnapshot = { rig.input.value = 1 }
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aSecureFieldSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.current.isSecure = true
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func secureInputSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.focus.isSecureInputEnabled = true
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func cancellingBeforeTheDelaySendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.inserter.cancelPendingReturn()
        #expect(rig.inserter.unconfirmedSend == nil)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aNewerDeliverySendsNothingForTheOlderPaste() async {
        let rig = rig()
        let task = await arm(rig)
        rig.pasteboard.read()
        _ = await rig.inserter.deliver("two", startFocus: rig.focus.current)
        #expect(rig.inserter.unconfirmedSend == nil)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func pastTheSendWindowSendsNothing() async {
        let rig = rig()
        let task = await arm(rig)
        rig.clock.advance(TextInserter.returnWindow + 1)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func anAppThatIsNotOptedInGetsNoUnconfirmedSend() async {
        let rig = rig(optedIn: false)
        let task = await arm(rig)
        #expect(task == nil)
        await release(rig, task)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aConfirmableAppWithNoVerdictSendsNothing() async {
        let rig = rig(bundleID: "com.example.app")
        let task = await arm(rig)
        #expect(task == nil)
        rig.inserter.cancelVerification()
        rig.gate.open()
        await rig.inserter.waitForVerification()
        #expect(rig.poster.returns.isEmpty)
    }
}

@MainActor
@Suite struct SendAfterInsertTests {
    private let app = "com.example.app"
    private static let before = FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))
    private static let grown = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))

    /// A rig whose read-back sleeps are held until `rig.gate.open()`, with a text field the paste grows.
    private func rig(
        optedIn: Bool = true, chunks: Bool = false, readings: [FieldReading] = [before, grown], chord: SendChord = .returnKey
    ) -> Rig {
        let app = app
        let rig = Rig(chunks: chunks, sendsReturn: { optedIn && $0 == app }, sendChord: { chord }, gated: true)
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: app, role: "AXTextArea", element: element(100))
        rig.focus.readings = readings
        rig.inserter.observeVerification { _ in }
        if chunks { rig.poster.onPost = { Task { @MainActor in rig.pasteboard.read() } } }
        return rig
    }

    private func finish(_ rig: Rig) async {
        rig.gate.open()
        await rig.inserter.waitForVerification()
    }

    /// Delivers and queues the Return, as a normal take does.
    private func deliverAndArm(_ rig: Rig, _ text: String = "world") async -> DeliveryResult {
        let result = await rig.inserter.deliver(text, startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result)
        return result
    }

    @Test func focusMovedToAnotherOptedInAppSendsNothing() async {
        let rig = rig()
        let start = FocusSnapshot(pid: 5, bundleID: "com.example.start", element: element(5))
        let result = await rig.inserter.deliver("world", startFocus: start)
        #expect(result.focusMoved)
        rig.inserter.armReturn(after: result)
        await finish(rig)
        #expect(rig.poster.posts == 1 && rig.poster.returns.isEmpty)
    }

    @Test func focusMovedToAnotherFieldInTheSameOptedInAppSendsNothing() async {
        let rig = rig()
        let start = FocusSnapshot(pid: 100, bundleID: app, role: "AXTextArea", element: element(99))
        let result = await rig.inserter.deliver("world", startFocus: start)
        #expect(result.focusMoved)
        rig.inserter.armReturn(after: result)
        await finish(rig)
        #expect(rig.poster.posts == 1 && rig.poster.returns.isEmpty)
    }

    @Test func aReturnIsDroppedWhenTheSystemSaysTheScreenIsAwayBeforeTheNotificationRuns() async {
        let rig = rig()
        let live = Captured(false)
        rig.inserter.liveScreenAway = { live.value }
        let start = FocusSnapshot(pid: 100, bundleID: app, role: "AXTextArea", element: element(100))
        let result = await rig.inserter.deliver("world", startFocus: start)
        rig.inserter.armReturn(after: result)
        live.value = true
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aReturnIsDroppedWhenTheScreenGoesAwayDuringItsFocusRead() async {
        let rig = rig()
        var away = false
        rig.inserter.screenAway = { away }
        let start = FocusSnapshot(pid: 100, bundleID: app, role: "AXTextArea", element: element(100))
        let result = await rig.inserter.deliver("world", startFocus: start)
        rig.inserter.armReturn(after: result)
        rig.focus.onSnapshot = { away = true }
        await finish(rig)
        #expect(away)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func unmovedFocusStillSendsItsReturn() async {
        let rig = rig()
        let start = FocusSnapshot(pid: 100, bundleID: app, role: "AXTextArea", element: element(100))
        let result = await rig.inserter.deliver("world", startFocus: start)
        #expect(!result.focusMoved)
        rig.inserter.armReturn(after: result)
        await finish(rig)
        #expect(rig.poster.returns == [100])
    }

    @Test func unknownStartingFieldSendsNothing() async {
        let rig = rig()
        let result = await rig.inserter.deliver("world", startFocus: FocusSnapshot(pid: 100, bundleID: app))
        #expect(!result.focusMoved && !result.startTargetKnown)
        rig.inserter.armReturn(after: result)
        await finish(rig)
        #expect(rig.poster.posts == 1 && rig.poster.returns.isEmpty)
    }

    @Test func aSpokenSendUsesTheConfiguredChordInAnUnlistedApp() async {
        let rig = rig(optedIn: false, chord: .commandReturn)
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result, sendRequested: true)
        await finish(rig)
        #expect(rig.poster.returns == [100])
        #expect(rig.poster.sentChords == [.commandReturn])
    }

    @Test func anUnlistedAppWithoutASendRequestSendsNothing() async {
        let rig = rig(optedIn: false)
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result, sendRequested: false)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aSendRequestWithoutAConfirmedPasteSendsNothing() async {
        let rig = rig(optedIn: false, readings: [Self.before, Self.before])
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result, sendRequested: true)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aSendRequestInASecureFieldSendsNothing() async {
        let rig = rig(optedIn: false)
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: app, role: "AXSecureTextField", isSecure: true, element: element(100))
        rig.inserter.armReturn(after: result, sendRequested: true)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func nothingIsSentWhileTheVerdictIsPendingAndExactlyOneAfterItLands() async {
        let rig = rig()
        defer { rig.gate.open(); rig.inserter.cancelVerification() }
        _ = await deliverAndArm(rig)
        for _ in 0..<20 { await Task.yield() }
        #expect(rig.poster.returns.isEmpty && rig.poster.posts == 1)
        await finish(rig)
        #expect(rig.poster.returns == [100] && rig.poster.posts == 1)
    }

    @Test func aVerdictThatArrivedBeforeTheSendWasArmedStillSendsOnce() async {
        let rig = rig()
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
        rig.inserter.armReturn(after: result)
        #expect(rig.poster.returns == [100])
    }

    @Test func aFieldThatRewritesWhitespaceStillGetsItsReturn() async {
        let stripped = FieldReading(value: "Hellofirst linesecond line", length: 26, selection: NSRange(location: 26, length: 0))
        let rig = rig(readings: [Self.before, stripped])
        _ = await deliverAndArm(rig, "first line\nsecond line")
        await finish(rig)
        #expect(rig.poster.returns == [100])
    }

    @Test func aFieldThatShowsThePreviousClipboardInsteadGetsNoReturn() async {
        let wrong = FieldReading(value: "Hellohunter2", length: 12, selection: NSRange(location: 12, length: 0))
        let rig = rig(readings: [Self.before, wrong])
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.poster.returns.isEmpty)
    }

    /// The field reads exactly as before and only the caret moved. An app that ignored the paste can do that too, so
    /// the verdict is unknown and no Return goes out.
    @Test func pastingOverTheSameSelectedTextSendsNothing() async {
        let selected = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 6, length: 5))
        let replaced = FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))
        let rig = rig(readings: [selected, replaced])
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aNotLandedVerdictSendsNothing() async {
        let rig = rig(readings: [Self.before])
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(seen.map(\.verdict) == [.notLanded])
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func anUnverifiableFieldSendsNothing() async {
        let rig = rig(readings: [])
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(seen.map(\.verdict) == [.unknown])
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aReadBackThatNeverEndsSendsNothing() async {
        let rig = rig()
        defer { rig.gate.open(); rig.inserter.cancelVerification() }
        _ = await deliverAndArm(rig)
        for _ in 0..<20 { await Task.yield() }
        rig.inserter.cancelVerification()
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func typingAfterThePasteButBeforeTheVerdictSendsNothing() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.input.value = 1
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func typingAfterTheVerdictButBeforeTheSendWasArmedSendsNothing() async {
        let rig = rig()
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        await finish(rig)
        rig.input.value = 1
        rig.inserter.armReturn(after: result)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func untrackableUserInputSendsNothing() async {
        let rig = rig()
        rig.input.value = nil
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aVerdictAfterTheSendWindowSendsNothing() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.clock.advance(TextInserter.returnWindow + 1)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aCachedVerdictPastTheSendWindowSendsNothing() async {
        let rig = rig()
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        await finish(rig)
        rig.clock.advance(TextInserter.returnWindow + 1)
        rig.inserter.armReturn(after: result)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aVerdictInsideTheSendWindowStillSends() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.clock.advance(TextInserter.returnWindow - 0.5)
        await finish(rig)
        #expect(rig.poster.returns == [100])
    }

    @Test func aRecordingStartDropsAnArmedReturn() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.inserter.cancelPendingReturn()
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func anAppThatIsNotOptedInGetsNoReturn() async {
        let rig = rig(optedIn: false)
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func theDefaultRigSendsNothing() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: app, role: "AXTextArea", element: element(100))
        rig.focus.readings = [Self.before, Self.grown]
        rig.inserter.observeVerification { _ in }
        let result = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result)
        await rig.inserter.waitForVerification()
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aSecureFieldBeforeTheVerdictGetsNoReturn() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.focus.current.isSecure = true
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func secureInputBeforeTheVerdictGetsNoReturn() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.focus.isSecureInputEnabled = true
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func focusMovingToAnotherAppGetsNoReturn() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.focus.current = FocusSnapshot(pid: 200, bundleID: "com.example.other", role: "AXTextArea", element: element(200))
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func focusMovingToAnotherFieldGetsNoReturn() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.focus.current.element = element(101)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aTargetWithoutAFocusedElementGetsNoReturn() async {
        let rig = rig()
        rig.focus.current.element = nil
        _ = await deliverAndArm(rig)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aFreshSnapshotWithoutAnElementGetsNoReturn() async {
        let rig = rig()
        _ = await deliverAndArm(rig)
        rig.focus.current.element = nil
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aFailedPasteGetsNoReturn() async {
        let rig = rig()
        rig.poster.succeeds = false
        let result = await deliverAndArm(rig)
        #expect(result.method == .clipboardOnly)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aDeliveryThatPastedNothingGetsNoReturn() async {
        let rig = rig()
        let real = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        let target = real.target
        let cases = [
            DeliveryResult(method: .paste, outcome: .unknown, focusMoved: false, target: target, finalText: ""),
            DeliveryResult(method: .paste, outcome: .failed("x"), focusMoved: false, target: target, finalText: "world"),
            DeliveryResult(method: .paste, outcome: .partialPaste, focusMoved: false, target: target, finalText: "world"),
            DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: false, target: target, finalText: ""),
            DeliveryResult(method: .none, outcome: .unknown, focusMoved: false, target: target, finalText: "world"),
            DeliveryResult(method: .clipboardOnly, outcome: .unknown, focusMoved: false, target: target, finalText: "world"),
        ]
        for result in cases { rig.inserter.armReturn(after: result) }
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aSecondTakeReplacingTheFirstBeforeTheVerdictSendsNothingForTheFirst() async {
        let rig = rig()
        defer { rig.gate.open(); rig.inserter.cancelVerification() }
        _ = await deliverAndArm(rig, "one")
        rig.pasteboard.read()
        let second = await rig.inserter.deliver("two", startFocus: rig.focus.current)
        #expect(second.method == .paste && rig.poster.posts == 2)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func aLongMultiPartPasteSendsOneReturnOnlyAfterTheFinalPartLands() async {
        let passage = String(repeating: "word ", count: 600)
        let landed = FieldReading(
            value: "Hello" + passage, length: 5 + passage.count, selection: NSRange(location: 5 + passage.count, length: 0))
        let rig = rig(chunks: true, readings: [Self.before, landed])
        let result = await rig.inserter.deliver(passage, startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result)
        #expect(result.method == .paste && result.outcome == .unknown)
        #expect(rig.poster.posts > 1)
        #expect(rig.poster.returns.isEmpty)
        await finish(rig)
        #expect(rig.poster.returns == [100])
    }

    @Test func aLongPasteThatStopsPartwayNeverSends() async {
        let rig = rig(chunks: true)
        rig.poster.onPost = nil
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: rig.focus.current)
        rig.inserter.armReturn(after: result)
        #expect(result.outcome == .partialPaste)
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test func pasteLastNeverPressesReturn() async {
        let rig = rig()
        _ = await rig.inserter.deliver("world", startFocus: rig.focus.current)
        rig.pasteboard.read()
        _ = await rig.inserter.pasteLast()
        await finish(rig)
        #expect(rig.poster.returns.isEmpty)
    }

    @Test(arguments: SendChord.allCases)
    func theSendEventUsesOnlyTheSelectedModifiersAndKeepsItsStampAndDestination(chord: SendChord) {
        final class Box { var events: [(CGEvent, pid_t)] = [] }
        let box = Box()
        let poster = SystemPasteEventPoster(stamp: 4242, post: { box.events.append(($0, $1)) })
        let expectedFlags: CGEventFlags =
            switch chord {
            case .returnKey: []
            case .commandReturn: .maskCommand
            case .controlReturn: .maskControl
            }
        #expect(poster.postReturn(chord: chord, targetPID: 321))
        #expect(box.events.count == 2)
        for (event, pid) in box.events {
            #expect(event.flags == expectedFlags)
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 0x24)
            #expect(event.getIntegerValueField(.eventSourceUserData) == 4242)
            #expect(pid == 321)
        }
        #expect(box.events.map { $0.0.type } == [.keyDown, .keyUp])
    }
}

@Suite struct SendAfterInsertSettingsTests {
    private func isolated(_ body: (UserDefaults) -> Void) {
        let name = TestDefaults.name("SendAfterInsertSettingsTests")
        let defaults = TestDefaults.suite(name)!
        body(defaults)
    }

    @Test func theSendChordDefaultsToReturnAndRoundTrips() {
        isolated { defaults in
            let settings = SendAfterInsertSettings(defaults: defaults)
            #expect(settings.chord == .returnKey)
            for chord in SendChord.allCases {
                settings.chord = chord
                #expect(SendAfterInsertSettings(defaults: defaults).chord == chord)
            }
            defaults.set("unknown", forKey: SendAfterInsertSettings.Key.chord)
            #expect(settings.chord == .returnKey)
        }
    }

    @Test func spokenSendIsOffByDefaultWithTheTwoStarterPhrases() {
        isolated { defaults in
            let settings = SendAfterInsertSettings(defaults: defaults)
            #expect(!settings.spokenSendEnabled)
            #expect(settings.spokenSend == nil)
            #expect(settings.spokenSendPhrases == ["send it", "send message"])
        }
    }

    @Test func spokenSendPersistsAndBuildsAMatcherOnlyWhileOn() {
        isolated { defaults in
            let settings = SendAfterInsertSettings(defaults: defaults)
            settings.spokenSendEnabled = true
            settings.spokenSendPhrases = ["ship it"]
            let reloaded = SendAfterInsertSettings(defaults: defaults)
            #expect(reloaded.spokenSendEnabled)
            #expect(reloaded.spokenSendPhrases == ["ship it"])
            #expect(reloaded.spokenSend?.strip("Done, ship it") == "Done")
            #expect(reloaded.spokenSend?.strip("Done, send it") == nil)
            settings.spokenSendEnabled = false
            #expect(SendAfterInsertSettings(defaults: defaults).spokenSend == nil)
        }
    }

    @Test func noAppIsOptedInByDefault() {
        isolated { defaults in
            let settings = SendAfterInsertSettings(defaults: defaults)
            #expect(settings.bundleIDs.isEmpty)
            #expect(!settings.isEnabled(bundleID: "com.apple.Terminal"))
            #expect(!settings.isEnabled(bundleID: ""))
        }
    }

    @Test func addAndRemovePersistUnderOneKey() {
        isolated { defaults in
            let settings = SendAfterInsertSettings(defaults: defaults)
            settings.add("com.apple.Terminal")
            settings.add("com.apple.Terminal")
            settings.add("")
            #expect(SendAfterInsertSettings(defaults: defaults).isEnabled(bundleID: "com.apple.Terminal"))
            #expect(defaults.stringArray(forKey: "sendAfterInsertBundleIDs") == ["com.apple.Terminal"])
            settings.remove("com.apple.Terminal")
            #expect(!SendAfterInsertSettings(defaults: defaults).isEnabled(bundleID: "com.apple.Terminal"))
        }
    }
}

// MARK: - Cheaper reads around the paste

/// Accessibility answers for one large field, recording every request so a test can see what was asked of the app.
private final class LargeFieldAX: AccessibilityBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var text: NSString
    private var selection: NSRange
    private let reportsCount: Bool
    private let field: pid_t = 2000

    init(text: String, selection: NSRange, reportsCount: Bool) {
        self.text = text as NSString
        self.selection = selection
        self.reportsCount = reportsCount
    }

    var requests: [String] { lock.withLock { log } }
    func count(_ prefix: String) -> Int { requests.filter { $0.hasPrefix(prefix) }.count }

    /// The paste lands: the text goes in over the selection and the caret ends after it.
    func applyPaste(_ pasted: String) {
        lock.withLock {
            text = text.replacingCharacters(in: selection, with: pasted) as NSString
            selection = NSRange(location: selection.location + (pasted as NSString).length, length: 0)
        }
    }

    var frontmostApplication: (pid: pid_t, bundleID: String?, name: String?)? { (100, "com.example.app", "Example") }
    var isSecureInputEnabled: Bool { false }
    func systemWide() -> AXUIElement { AXUIElementCreateApplication(1) }
    func application(pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }
    func setTimeout(_ element: AXUIElement, _ seconds: Float) {}

    private func pid(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    func copyAttribute(_ element: AXUIElement, _ attribute: String) -> (AXError, CFTypeRef?) {
        let owner = pid(element)
        lock.withLock { log.append("\(owner):\(attribute)") }
        switch (owner, attribute) {
        case (1, kAXFocusedUIElementAttribute): return (.success, AXUIElementCreateApplication(field))
        case (field, kAXRoleAttribute): return (.success, "AXTextArea" as CFString)
        case (field, kAXValueAttribute): return lock.withLock { (.success, text as CFString) }
        case (field, kAXNumberOfCharactersAttribute):
            return reportsCount ? lock.withLock { (.success, NSNumber(value: text.length)) } : (.attributeUnsupported, nil)
        case (field, kAXSelectedTextRangeAttribute):
            var range = lock.withLock { CFRange(location: selection.location, length: selection.length) }
            return (.success, AXValueCreate(.cfRange, &range))
        case (field, kAXWindowAttribute): return (.success, AXUIElementCreateApplication(3000))
        case (3000, kAXTitleAttribute): return (.success, "Document" as CFString)
        default: return (.noValue, nil)
        }
    }

    /// A read that reaches past the end of the text fails, as it does in an app that doesn't clip.
    func copyParameterized(_ element: AXUIElement, _ attribute: String, _ parameter: CFTypeRef) -> (AXError, CFTypeRef?) {
        var range = CFRange()
        guard AXValueGetValue(parameter as! AXValue, .cfRange, &range) else { return (.illegalArgument, nil) }
        lock.withLock { log.append("range:\(range.location),\(range.length)") }
        return lock.withLock {
            guard range.location >= 0, range.length >= 0, range.location + range.length <= text.length else { return (.illegalArgument, nil) }
            return (.success, text.substring(with: NSRange(location: range.location, length: range.length)) as CFString)
        }
    }

    func pid(of element: AXUIElement) -> (AXError, pid_t) {
        let owner = pid(element)
        return (.success, owner == field ? 100 : owner)
    }

    func isSettable(_ element: AXUIElement, _ attribute: String) -> (AXError, Bool) { (.attributeUnsupported, false) }
}

extension TextInserterTests {
    private static let line = "lorem ipsum "

    /// A field of a million characters with the caret right after an "m", so the spacing before " world" is known.
    private func bigField(reportsCount: Bool, caretAtEnd: Bool = false) -> LargeFieldAX {
        var body = String(repeating: Self.line, count: 83_333)
        var caret = 12 * 40_000 + 11
        if caretAtEnd {
            body += "ipsum"
            caret = (body as NSString).length
        }
        return LargeFieldAX(text: body, selection: NSRange(location: caret, length: 0), reportsCount: reportsCount)
    }

    private func readBack(_ ax: LargeFieldAX, lands: Bool) async -> (verdicts: [PasteVerdict], atChord: [String]) {
        let rig = Rig(reader: AccessibilityFocusReader(backend: ax))
        var verdicts: [PasteVerdict] = []
        var atChord: [String] = []
        rig.inserter.observeVerification { verdicts.append($0.verdict) }
        rig.poster.onPost = {
            atChord = ax.requests
            if lands { ax.applyPaste(" world") }
        }
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.method == .paste && result.finalText == " world")
        await rig.inserter.waitForVerification()
        return (verdicts, atChord)
    }

    @Test(arguments: [true, false]) func aLargeFieldIsVerifiedByRangeWithoutAnyWholeValueRead(reportsCount: Bool) async {
        let ax = bigField(reportsCount: reportsCount)
        let (verdicts, _) = await readBack(ax, lands: true)
        #expect(verdicts == [.confirmed])
        #expect(ax.count("2000:AXValue") == 0)
        #expect(ax.requests.filter { $0.hasPrefix("range:") }.allSatisfy { Int($0.split(separator: ",")[1])! < 1000 })
    }

    @Test func aLargeFieldWithoutACountStillReadsOnlyByRangeWhenTheCaretIsAtTheEnd() async {
        let ax = bigField(reportsCount: false, caretAtEnd: true)
        let (verdicts, _) = await readBack(ax, lands: true)
        #expect(verdicts == [.confirmed])
        #expect(ax.count("2000:AXValue") == 0)
    }

    @Test(arguments: [true, false]) func aPasteTheLargeFieldIgnoredIsNeitherConfirmedNorReportedLost(reportsCount: Bool) async {
        let ax = bigField(reportsCount: reportsCount)
        let (verdicts, _) = await readBack(ax, lands: false)
        #expect(verdicts == [.unknown])
        #expect(ax.count("2000:AXValue") == 0)
    }

    @Test func aFieldOfRepeatedTextThatIgnoredThePasteIsNotConfirmedFromWhatFollowsTheCaret() async {
        // "ha ha ha ..." after the caret reads as the pasted "ha ha" in the window's tail; the caret never moved.
        let body = String(repeating: "ha ", count: 400_000)
        let ax = LargeFieldAX(text: body, selection: NSRange(location: 3 * 1000 + 2, length: 0), reportsCount: true)
        let rig = Rig(reader: AccessibilityFocusReader(backend: ax))
        var verdicts: [PasteVerdict] = []
        rig.inserter.observeVerification { verdicts.append($0.verdict) }
        _ = await rig.inserter.deliver("ha ha", startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(verdicts == [.unknown])
    }

    @Test func aSmallFieldIsStillReadWholeAndCanBeReportedLost() async {
        let ax = LargeFieldAX(text: "Hello", selection: NSRange(location: 5, length: 0), reportsCount: true)
        let (verdicts, _) = await readBack(ax, lands: false)
        #expect(verdicts == [.notLanded])
        #expect(ax.count("2000:AXValue") == 5)
    }

    @Test func aSmallFieldThatTookThePasteIsConfirmed() async {
        let ax = LargeFieldAX(text: "Hello", selection: NSRange(location: 5, length: 0), reportsCount: true)
        let (verdicts, _) = await readBack(ax, lands: true)
        #expect(verdicts == [.confirmed])
    }

    @Test func theReadBackAsksOnlyForTheAppElementAndSecureFlagAndJudgesAFirstReadOnce() async {
        let rig = Rig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: "com.example.app", role: "AXTextArea", element: element(100))
        rig.focus.readings = [Self.before, FieldReading(value: "Hello world", length: 11, selection: NSRange(location: 11, length: 0))]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("world", startFocus: nil)
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.confirmed])
        // The baseline and the one read that confirmed; the later reads never happen.
        #expect(rig.focus.reads == 2 && rig.focus.probes == 1)
        #expect(rig.focus.snapshots == 1)
    }

    @Test func theReadBackOfALargeFieldAsksNothingButTheAppElementAndSecureFlag() async {
        let ax = bigField(reportsCount: true)
        let (verdicts, atChord) = await readBack(ax, lands: true)
        #expect(verdicts == [.confirmed])
        // One full read of the field's role and window before the chord, none after it.
        #expect(atChord.filter { $0 == "2000:AXRole" }.count == 1)
        #expect(ax.count("2000:AXRole") == 1 && ax.count("2000:AXWindow") == 1 && ax.count("3000:AXTitle") == 1)
    }

    // MARK: Key-up focus

    @Test func aSteadyDeliveryComparedWithTheKeyUpFocusReadsTheFocusFullyOnceBeforeTheChord() async {
        let rig = Rig()
        primed(rig)
        var snapshotsAtChord = -1
        rig.poster.onPost = { snapshotsAtChord = rig.focus.snapshots }
        let keyUp = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: keyUp)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && result.finalText == " world")
        #expect(snapshotsAtChord == 1)
    }

    @Test(arguments: ["app", "element"]) func aTakeTypedAfterTheUserMovedOnIsHeldForTheCopyCardWithoutTouchingTheClipboard(change: String) async {
        let rig = Rig()
        primed(rig)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        let original = rig.pasteboard.contents
        let keyUp =
            change == "app"
            ? FocusSnapshot(pid: 101, bundleID: "com.example.other", element: element(101))
            : FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(101))
        let result = await rig.inserter.deliver("world", startFocus: nil, releaseFocus: keyUp)
        #expect(result.method == .none && result.focusMoved)
        #expect(result.outcome == .failed("Focus changed before the text was typed"))
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && rig.pasteboard.snapshots == 0)
        #expect(rig.pasteboard.contents == original)
        #expect(rig.focus.snapshots == 1)
        #expect(rig.inserter.lastDelivered == "world")
        #expect(DeliveryCard.forDelivery(result, transcript: "world")?.kind == .pasteFailed)
    }

    // MARK: Chunked paste polling

    @Test func fiftyMissedReceiptPollsPostOneChordWithoutFiftyFullSnapshots() async {
        let rig = Rig(chunks: true)
        let result = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        #expect(rig.poster.posts == 1 && result.outcome == .partialPaste)
        // Delivery's own read and the one full check before the chord; every poll after it was the cheap one.
        #expect(rig.focus.snapshots == 2)
        #expect(rig.focus.applicationReads >= 50)
    }

    @Test func changingOnlyTheWindowTitleStopsTheNextChordAfterItsOwnFullCheck() async {
        let rig = Rig(chunks: true)
        rig.poster.onPost = {
            Task { @MainActor in
                rig.pasteboard.read()
                rig.focus.current.windowTitle = "Another tab"
            }
        }
        let result = await rig.inserter.deliver(String(repeating: "word ", count: 600), startFocus: nil)
        #expect(rig.poster.posts == 1 && result.outcome == .partialPaste)
        // Delivery, the first chord's check, and the second chord's check that refused it.
        #expect(rig.focus.snapshots == 3)
    }

    // MARK: Saving the user's clipboard

    private func parked(_ rig: Rig, text: String = "keep this") -> (SnapshotGate, Task<DeliveryResult, Never>) {
        let gate = SnapshotGate()
        rig.pasteboard.snapshotGate = gate
        return (gate, Task { await rig.inserter.deliver(text, startFocus: nil) })
    }

    private func untouched(_ rig: Rig, _ result: DeliveryResult, _ original: PasteboardSnapshot, changeCount: Int) {
        #expect(result.method == .none)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(rig.pasteboard.contents == original && rig.pasteboard.changeCount == changeCount)
        #expect(!rig.inserter.isRestorePending)
        #expect(rig.inserter.lastDelivered == "keep this")
        #expect(DeliveryCard.forDelivery(result, transcript: "keep this")?.kind == .pasteFailed)
    }

    @Test func aStalledClipboardReadLeavesTheMainActorFreeAndTheClipboardUntouched() async {
        let rig = Rig()
        let original = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pasteboard.contents = original
        rig.pasteboard.forcedOutcome = .timedOut
        let (gate, delivery) = parked(rig)
        await pollUntil { gate.parked }
        // The main actor keeps running other work while the read is parked.
        var ran = false
        await Task { @MainActor in ran = true }.value
        #expect(ran && rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        gate.open()
        untouched(rig, await delivery.value, original, changeCount: 0)
    }

    @Test func aClipboardOverTheByteLimitIsLeftAlone() async {
        let rig = Rig(snapshotLimits: PasteboardSnapshotLimits(budget: 1, maxBytes: 16))
        let big = PasteboardSnapshot(items: [[PasteboardRepresentation(type: "public.tiff", data: Data(repeating: 7, count: 64))]])
        rig.pasteboard.contents = big
        let result = await rig.inserter.deliver("keep this", startFocus: nil)
        untouched(rig, result, big, changeCount: 0)
        #expect(rig.pasteboard.limitsSeen?.maxBytes == 16)
    }

    @Test func richClipboardItemsComeBackByteForByteAfterAPreparedPaste() async {
        let rig = Rig()
        let rich = PasteboardSnapshot(items: [
            [text("styled"), PasteboardRepresentation(type: "public.rtf", data: Data("{\\rtf1 styled}".utf8))],
            [PasteboardRepresentation(type: "app.mouthtype.bytes", data: Data([0, 1, 255, 0, 42]))],
        ])
        rig.pasteboard.contents = rich
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste && rig.pasteboard.snapshots == 1)
        #expect(rig.pasteboard.limitsSeen == .standard)
        rig.pasteboard.read()
        await pollUntil { rig.pending.delays.contains(PasteboardSession.receiptSettle) }
        rig.pending.run(PasteboardSession.receiptSettle)
        #expect(rig.pasteboard.contents == rich)
    }

    @Test func aCopyMadeWhileTheClipboardWasBeingSavedWinsAndNothingIsPasted() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        let (gate, delivery) = parked(rig)
        await pollUntil { gate.parked }
        rig.pasteboard.externalCopy("a newer copy")
        let newer = rig.pasteboard.contents, count = rig.pasteboard.changeCount
        gate.open()
        untouched(rig, await delivery.value, newer, changeCount: count)
    }

    @Test func aCopyBetweenTheSaveAndTheChordIsReSavedOffTheMainActorAndPasted() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.keys.onResolve = { [pasteboard = rig.pasteboard] in
            rig.keys.onResolve = nil
            pasteboard.externalCopy("copied after the save")
        }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .paste && rig.poster.posts == 1)
        #expect(rig.pasteboard.boundedReads == 2)
        rig.pasteboard.read()
        rig.pending.runAll()
        #expect(rig.pasteboard.contents.items == [[text("copied after the save")]])
    }

    @Test func aCopyBetweenTheSaveAndTheChordWithAHungProviderPastesNothingAndLeavesMainFree() async {
        let rig = Rig(snapshotLimits: PasteboardSnapshotLimits(budget: 0.05, maxBytes: 1024))
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pasteboard.hangFromRead = 2
        rig.keys.onResolve = { [pasteboard = rig.pasteboard] in
            rig.keys.onResolve = nil
            pasteboard.externalCopy("lazy copy from a stuck app")
        }
        let started = ContinuousClock.now
        let delivery = Task { await rig.inserter.deliver("keep this", startFocus: nil) }
        var ran = false
        await Task { @MainActor in ran = true }.value
        #expect(ran)
        // The provider stays hung until the end of the test, so the delivery returning proves the budget cut it off. The 5s
        // ceiling is a generous backstop that catches a budget that got slow but is still finite.
        let result = await delivery.value
        #expect(ContinuousClock.now - started < .seconds(5))
        let copied = PasteboardSnapshot(items: [[text("lazy copy from a stuck app")]])
        #expect(rig.pasteboard.boundedReads == 2)
        untouched(rig, result, copied, changeCount: 1)
        #expect(result.outcome == .failed("The app that copied took too long to hand over its clipboard. Copy this result to paste it."))
        rig.pasteboard.releaseHang.signal()
    }

    @Test func theAppsOwnInitializerBuildsABoundedOnlySession() {
        let inserter = TextInserter(syntheticStamp: 1, inputGeneration: { 0 })
        #expect(inserter.clipboard.boundedSnapshotsOnly)
    }

    @Test(arguments: ["field", "secure"])
    func focusThatMovesWhileTheSecondSnapshotIsPendingStopsThePaste(change: String) async {
        let rig = Rig()
        primed(rig)
        let original = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pasteboard.contents = original
        rig.keys.onResolve = { [pasteboard = rig.pasteboard] in
            rig.keys.onResolve = nil
            pasteboard.externalCopy("copied after the save")
        }
        rig.pasteboard.onBoundedRead = { [focus = rig.focus] read in
            guard read == 2 else { return }
            if change == "field" { focus.current.element = element(101) } else { focus.current.isSecure = true }
        }
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(timeIntervalSince1970: 1_000), text: "keep this")
        let result = await rig.inserter.deliver("keep this", startFocus: nil, releaseFocus: nil, take: take)
        #expect(rig.pasteboard.boundedReads == 2)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && !rig.inserter.isRestorePending)
        #expect(rig.pasteboard.contents.items == [[text("copied after the save")]])
        if change == "secure" {
            #expect(result.outcome == .secureDiscard)
            // The first recheck had already remembered the take; the discard forgets it.
            #expect(rig.inserter.lastDelivered == nil && rig.inserter.lastDeliveredTakeID == nil)
        } else {
            #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
        }
    }

    @Test func aRefusedFirstChunkIsNotLandedAndLeavesTheClipboardAlone() async {
        let rig = Rig(chunks: true)
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        var fired = false
        rig.focus.onSnapshot = { [pasteboard = rig.pasteboard] in
            guard pasteboard.boundedReads >= 1, !fired else { return }
            fired = true
            pasteboard.externalCopy("copied after the save")
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(fired && result.method == .none && result.outcome != .partialPaste)
        #expect(result.outcome == .failed("The clipboard changed before the paste. Copy this result to paste it."))
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
        #expect(rig.pasteboard.contents.items == [[text("copied after the save")]])
        #expect(DeliveryCard.forDelivery(result, transcript: passage)?.kind == .pasteFailed)
    }

    @Test func aRefusedLaterChunkStaysPartial() async {
        let rig = Rig(chunks: true)
        defer { rig.pauses.observe = nil; rig.inserter.cancelVerification() }
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pauses.observe = { delay in
            if delay == 0.02 { rig.pasteboard.read() }
        }
        var fired = false
        rig.focus.onSnapshot = { [pasteboard = rig.pasteboard, poster = rig.poster] in
            guard poster.posts == 1, !fired else { return }
            fired = true
            pasteboard.externalCopy("copied between chunks")
        }
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: nil)
        #expect(fired && result.outcome == .partialPaste && rig.poster.posts == 1)
    }

    @Test func aNewerCopyAfterAPreparedPasteStillWinsTheRestore() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.pasteboard.externalCopy("a newer copy")
        rig.pending.runAll()
        #expect(rig.pasteboard.contents.items == [[text("a newer copy")]])
    }

    @Test func focusThatMovedWhileTheClipboardWasBeingSavedStopsThePaste() async {
        let rig = Rig()
        primed(rig)
        let original = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pasteboard.contents = original
        let (gate, delivery) = parked(rig)
        await pollUntil { gate.parked }
        rig.focus.current.pid = 101
        gate.open()
        let result = await delivery.value
        #expect(result.outcome == .failed("Focus changed before paste") && result.focusMoved)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && rig.pasteboard.contents == original)
    }

    @Test func aPasteLastWhoseTakeIsForgottenWhileTheClipboardIsBeingSavedPastesNothing() async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        _ = await rig.inserter.deliver("secret take", startFocus: nil)
        rig.pending.runAll()
        let before = rig.poster.posts, writes = rig.pasteboard.writes.count
        let gate = SnapshotGate()
        rig.pasteboard.snapshotGate = gate
        let again = Task { await rig.inserter.pasteLast() }
        await pollUntil { gate.parked }
        // Clear History lands while the clipboard is being saved.
        rig.inserter.forgetLast(from: nil)
        gate.open()
        let result = await again.value
        #expect(result?.method == DeliveryResult.Method.none && result?.finalText == "")
        #expect(result.flatMap { DeliveryCard.forDelivery($0, transcript: "") } == nil)
        #expect(rig.poster.posts == before && rig.pasteboard.writes.count == writes)
        #expect(rig.inserter.lastDelivered == nil)
    }

    @Test func aDeliveryCancelledWhileTheClipboardWasBeingSavedPastesNothing() async {
        let rig = Rig()
        let original = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pasteboard.contents = original
        let (gate, delivery) = parked(rig)
        await pollUntil { gate.parked }
        delivery.cancel()
        gate.open()
        let result = await delivery.value
        #expect(result.outcome == .failed("Paste canceled"))
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && rig.pasteboard.contents == original)
    }
}

// MARK: - The lock screen's password field

@MainActor
@Suite(.timeLimit(.minutes(1))) struct LockScreenDeliveryTests {
    private static let field = FocusSnapshot(
        pid: 100, bundleID: "com.example.app", appName: "Example", role: "AXTextArea", element: element(100))
    private static let lockScreen = FocusSnapshot(
        pid: 88, bundleID: "com.apple.loginwindow", role: "AXTextField", subrole: kAXSecureTextFieldSubrole as String, isSecure: true,
        element: element(88))
    private static let ownPassword = FocusSnapshot(
        pid: 100, bundleID: "com.example.app", appName: "Example", role: "AXTextField", subrole: kAXSecureTextFieldSubrole as String,
        isSecure: true, element: element(101))

    private final class Screen {
        var away = false
    }

    private func rig(_ screen: Screen) -> Rig {
        let rig = Rig()
        rig.focus.current = Self.field
        rig.focus.lockScreenElements = [element(88)]
        rig.inserter.screenAway = { screen.away }
        return rig
    }

    @Test(arguments: ["first read", "recheck before paste", "read after the last paste"], ["lock screen", "own password field"])
    func aLockInsideADeliveryRead(at moment: String, found: String) async {
        let screen = Screen()
        let rig = rig(screen)
        let lock = {
            screen.away = true
            rig.focus.current = found == "lock screen" ? Self.lockScreen : Self.ownPassword
        }
        switch moment {
        case "first read": rig.focus.onSnapshot = lock
        case "recheck before paste": rig.focus.onRecheck = lock
        default:
            // The last paste is still unread, so this delivery waits for it and then reads the focus again.
            _ = await rig.inserter.deliver("earlier", startFocus: Self.field)
            var reads = 0
            rig.focus.onSnapshot = {
                reads += 1
                if reads == 2 { lock() }
            }
        }
        let posts = rig.poster.posts, writes = rig.pasteboard.writes.count
        let result = await rig.inserter.deliver("world", startFocus: Self.field)
        #expect(screen.away)
        if found == "lock screen" {
            #expect(result.outcome == .failed(DeliveryResult.screenAwayReason) && result.finalText == "world")
            #expect(rig.inserter.lastDelivered == "world")
        } else {
            #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
            #expect(rig.inserter.lastDelivered != "world")
        }
        #expect(rig.poster.posts == posts && rig.pasteboard.writes.count == writes)
    }

    @Test(arguments: ["first read", "recheck before paste"])
    func aTakeStartedInAPasswordFieldIsStillDiscarded(at moment: String) async {
        let screen = Screen()
        let rig = rig(screen)
        let lock = {
            screen.away = true
            rig.focus.current = Self.lockScreen
        }
        if moment == "first read" { rig.focus.onSnapshot = lock } else { rig.focus.onRecheck = lock }
        let result = await rig.inserter.deliver("world", startFocus: Self.ownPassword)
        #expect(result.outcome == .secureDiscard && result.withholdsTranscript && result.finalText.isEmpty)
        #expect(rig.inserter.lastDelivered == nil)
        #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty)
    }

    @Test(arguments: ["release read", "recheck before paste", "read after the last paste"])
    func anUnlockDuringTheReadStillLeavesTheLockScreensFieldUnread(at moment: String) async {
        let screen = Screen()
        let rig = rig(screen)
        // Away as the read starts, unlocked by the time it answers.
        let unlock = {
            screen.away = false
            rig.focus.current = Self.lockScreen
        }
        switch moment {
        case "release read":
            screen.away = true
            rig.focus.onSnapshot = unlock
            let read = rig.inserter.snapshotIdentity()
            #expect(!screen.away && !read.isSecure && read.element == nil)
            return
        case "recheck before paste":
            rig.focus.afterBeforeRead = { screen.away = true }
            rig.focus.onRecheck = unlock
        default:
            _ = await rig.inserter.deliver("earlier", startFocus: Self.field)
            var reads = 0
            rig.focus.onSnapshot = {
                reads += 1
                // Away from the first read on, which sees an ordinary field, so the read after the wait starts away.
                if reads == 1 { screen.away = true }
                if reads == 2 { unlock() }
            }
        }
        let posts = rig.poster.posts
        let result = await rig.inserter.deliver("world", startFocus: Self.field)
        #expect(!screen.away)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason) && result.finalText == "world")
        #expect(rig.poster.posts == posts)
    }

    @Test func ownPasswordFieldThenTheLockScreensInOneRecheckIsDiscarded() async {
        let screen = Screen()
        let rig = rig(screen)
        // The cheap read sees the user's own field; the full read that follows sees the lock screen.
        rig.focus.onRecheck = {
            screen.away = true
            rig.focus.recheckResult = Self.ownPassword
            rig.focus.current = Self.lockScreen
        }
        let result = await rig.inserter.deliver("world", startFocus: Self.field)
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(rig.inserter.lastDelivered == nil && rig.poster.posts == 0)
    }

    /// The take's hold has seen the lock while the screen state still reads as present.
    @Test(arguments: ["before delivery", "first read", "recheck before paste", "read after the last paste"])
    func aLockTheHoldHasSeenCountsAsAwayForTheTake(at moment: String) async {
        let screen = Screen()
        let rig = rig(screen)
        var held = false
        let lock = {
            held = true
            rig.focus.current = Self.lockScreen
        }
        switch moment {
        case "before delivery": lock()
        case "first read": rig.focus.onSnapshot = lock
        case "recheck before paste": rig.focus.onRecheck = lock
        default:
            _ = await rig.inserter.deliver("earlier", startFocus: Self.field)
            var reads = 0
            rig.focus.onSnapshot = {
                reads += 1
                if reads == 2 { lock() }
            }
        }
        let posts = rig.poster.posts
        let result = await rig.inserter.deliver("world", startFocus: Self.field, releaseFocus: nil, take: nil, hold: { held })
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason) && result.finalText == "world")
        #expect(rig.poster.posts == posts)
    }

    /// The last check reads the system, for a lock whose notification is still queued.
    @Test(arguments: [false, true])
    func theLockScreensFieldIsNoAnswerOnlyWithTheScreenAway(onlyTheSystemSays: Bool) {
        let screen = Screen()
        let rig = rig(screen)
        rig.focus.current = Self.lockScreen
        #expect(rig.inserter.snapshotIdentity().isSecure)
        #expect(rig.inserter.secureDestination() != nil)
        if onlyTheSystemSays { rig.inserter.liveScreenAway = { true } } else { screen.away = true }
        let read = rig.inserter.snapshotIdentity()
        #expect(!read.isSecure && read.element == nil && read.elementLookup == .unknown && read.pid == 88)
        #expect(rig.inserter.secureDestination() == nil)
        rig.focus.current = Self.ownPassword
        #expect(rig.inserter.snapshotIdentity().isSecure)
    }
}

// MARK: - A password take that doesn't go in

@MainActor
@Suite(.timeLimit(.minutes(1))) struct PasswordTakeRefusalTests {
    private static let field = FocusSnapshot(
        pid: 100, bundleID: "com.example.app", appName: "Example", role: "AXTextArea", element: element(100))
    private static let password = FocusSnapshot(
        pid: 100, bundleID: "com.example.app", appName: "Example", role: "AXTextField", subrole: kAXSecureTextFieldSubrole as String,
        isSecure: true, element: element(101))

    /// With `secure`, the take started in a password field and was moved to an ordinary one.
    @Test(
        arguments: [
            "another paste", "quitting", "nothing frontmost", "can't take text", "owner differs", "no paste key",
            "paste event not posted", "focus changed",
        ], [true, false])
    func aRefusedPasswordTakeLeavesNothingToCopy(refusal: String, secure: Bool) async {
        let rig = Rig()
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.focus.current = Self.field
        let start = secure ? Self.password : Self.field
        let gate = SnapshotGate()
        var earlier: Task<DeliveryResult, Never>?
        switch refusal {
        case "another paste":
            rig.pasteboard.snapshotGate = gate
            earlier = Task { await rig.inserter.deliver("earlier", startFocus: Self.field) }
            await pollUntil { gate.parked }
        case "quitting": await rig.inserter.prepareForTermination()
        case "nothing frontmost": rig.focus.current = FocusSnapshot()
        case "can't take text": rig.focus.current.role = "AXButton"
        case "owner differs": (rig.focus.current.focusedOwnerPID, rig.focus.current.focusedApplicationPID) = (101, 101)
        case "no paste key": rig.keys.code = nil
        case "paste event not posted": rig.poster.succeeds = false
        default: rig.focus.afterBeforeRead = { rig.focus.current.element = element(102) }
        }

        let result = await rig.inserter.deliver("hunter2", startFocus: start)

        #expect(!result.wentIn)
        if secure {
            #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
            #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
            #expect(rig.inserter.lastDelivered != "hunter2")
            #expect(rig.pasteboard.publishedText?.contains("hunter2") != true)
        } else {
            #expect(result.outcome != .secureDiscard && result.finalText.contains("hunter2"))
        }
        gate.open()
        _ = await earlier?.value
        rig.inserter.cancelVerification()
    }

    @Test func aPasswordStartTakeThatWentInIsRememberedAsBefore() async {
        let rig = Rig()
        rig.focus.current = Self.field
        let result = await rig.inserter.deliver("hunter2", startFocus: Self.password)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && result.outcome == .unknown && result.finalText == "hunter2")
        #expect(rig.poster.posts == 1 && rig.inserter.lastDelivered == "hunter2")
    }

    /// A read with no element passes `hasChanged`, so it must not be taken for the field the key came up in.
    @Test(arguments: ["no element", "lookup failed", "secure status unread"], [true, false])
    func aPasswordReleaseThatCantBeReadIsNotPasted(read: String, secure: Bool) async {
        let rig = Rig()
        let release = secure ? Self.password : Self.field
        var now = release
        (now.isSecure, now.subrole, now.role) = (false, nil, "AXTextArea")
        switch read {
        case "no element": now.element = nil
        case "lookup failed": (now.element, now.lookupFailed) = (nil, true)
        default: now.secureUnread = true
        }
        rig.focus.current = now

        let result = await rig.inserter.deliver("hunter2", startFocus: Self.field, releaseFocus: release)
        rig.inserter.cancelVerification()

        if secure {
            #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
            #expect(rig.poster.posts == 0 && rig.pasteboard.writes.isEmpty && rig.inserter.lastDelivered == nil)
        } else if read == "secure status unread" {
            #expect(result.outcome == .failed("Couldn't confirm the field is safe to paste into") && result.finalText == "hunter2")
        } else {
            #expect(result.method == .paste && rig.poster.posts == 1 && rig.inserter.lastDelivered == "hunter2")
        }
    }

    @Test(arguments: [true, false]) func aSplitPasteThatSentNothingIsARefusal(secure: Bool) async {
        let rig = Rig(chunks: true)
        rig.focus.current = Self.field
        rig.poster.succeeds = false
        let passage = String(repeating: "word ", count: 600)
        let result = await rig.inserter.deliver(passage, startFocus: secure ? Self.password : Self.field)
        if secure {
            #expect(result.outcome == .secureDiscard && result.finalText.isEmpty && rig.inserter.lastDelivered == nil)
            #expect(rig.pasteboard.publishedText?.contains("word") != true)
        } else {
            #expect(result.outcome == .partialPaste && result.untypedText == passage)
        }
    }

    /// A clipboard holding only a file promise can't be put back, so the transcript stays after the paste. One that never
    /// landed is taken back, but only while the clipboard still holds our write.
    @Test(
        arguments: ["still our promise", "written out as data", "copied over since", "something to put back"], [true, false])
    func aPasswordTakeThatNeverLandedDoesNotStayOnTheClipboard(clipboard: String, secure: Bool) async {
        let rig = Rig()
        rig.pasteboard.contents =
            clipboard == "something to put back"
            ? PasteboardSnapshot(items: [[text("original clipboard")]])
            : PasteboardSnapshot(items: [], droppedFilePromise: true)
        rig.focus.current = Self.field
        rig.focus.readings = [FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("hunter2", startFocus: secure ? Self.password : Self.field)
        if clipboard != "still our promise" { rig.pending.runAll() }
        if clipboard == "copied over since" { rig.pasteboard.externalCopy("hunter2") }
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.notLanded])

        let left: String? =
            switch clipboard {
            case "something to put back": "original clipboard"
            case "copied over since": "hunter2"
            default: secure ? nil : "hunter2"
            }
        #expect(rig.pasteboard.publishedText == left)
    }

    @Test(arguments: [true, false]) func aLaterPartThatFailsPutsTheClipboardBack(secure: Bool) async {
        let rig = Rig(chunks: true)
        let original = PasteboardSnapshot(items: [[text("original clipboard")]])
        rig.pasteboard.contents = original
        rig.focus.current = Self.field
        let passage = String(repeating: "word ", count: 600)
        rig.poster.onPost = {
            if rig.poster.posts == 1 { Task { @MainActor in rig.pasteboard.read() } } else { rig.poster.succeeds = false }
        }

        let result = await rig.inserter.deliver(passage, startFocus: secure ? Self.password : Self.field)
        rig.pending.runAll()

        #expect(rig.poster.posts == 2 && result.method == .paste && result.outcome == .partialPaste)
        #expect(rig.pasteboard.contents == original)
    }

    @Test(arguments: [true, false]) func aPasswordTakeThatNeverLandedIsNotLeftForCopyLast(secure: Bool) async {
        let rig = Rig()
        rig.focus.current = Self.field
        rig.focus.readings = [FieldReading(value: "Hello", length: 5, selection: NSRange(location: 5, length: 0))]
        var seen: [PasteVerification] = []
        rig.inserter.observeVerification { seen.append($0) }
        _ = await rig.inserter.deliver("hunter2", startFocus: secure ? Self.password : Self.field)
        await rig.inserter.waitForVerification()
        #expect(seen.map(\.verdict) == [.notLanded])
        #expect(rig.inserter.lastDelivered == (secure ? nil : "hunter2"))
    }
}

/// A take can start without the Accessibility grant, and macOS drops every key posted without it.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct UntrustedDeliveryTests {
    private static let field = FocusSnapshot(pid: 100, bundleID: "com.example.app", element: element(100))
    private static let password = FocusSnapshot(pid: 100, isSecure: true, element: element(100))

    /// A rig with no grant and the user's own clipboard in place.
    private func untrusted() -> Rig {
        let rig = Rig()
        rig.trust.granted = false
        rig.focus.current = Self.field
        rig.pasteboard.contents = PasteboardSnapshot(items: [[text("theirs")]])
        return rig
    }

    private func expectCopied(_ result: DeliveryResult, _ words: String, _ rig: Rig, posts: Int = 0) {
        rig.pending.runAll()
        #expect(result.method == .clipboardOnly && result.outcome == .unknown && result.needsAccessibility)
        #expect(result.finalText == words && !result.wentIn)
        #expect(rig.pasteboard.publishedText == words && !rig.inserter.isRestorePending)
        #expect(rig.poster.posts == posts && rig.poster.returns.isEmpty)
        #expect(rig.inserter.lastDelivered == words)
        #expect(DeliveryCard.forDelivery(result, transcript: words) == DeliveryCard.needsAccessibility(words))
    }

    @Test func theTextStaysOnTheClipboardAndNothingIsPosted() async {
        let rig = untrusted()
        let result = await rig.inserter.deliver("keep this", startFocus: Self.field)
        expectCopied(result, "keep this", rig)
        #expect(rig.pasteboard.writes.map(\.text) == ["keep this"])
        #expect(result.storeMethod == "clipboard only" && TakeEvent.Outcome(result) == .kept)
    }

    @Test func aPendingEarlierPasteNeverRestoresOverIt() async {
        let rig = untrusted()
        rig.trust.granted = true
        _ = await rig.inserter.deliver("earlier", startFocus: nil)
        #expect(rig.inserter.isRestorePending && rig.poster.posts == 1)
        rig.trust.granted = false
        rig.pasteboard.read()
        let result = await rig.inserter.deliver("later", startFocus: nil)
        rig.pending.runAll()
        #expect(result.needsAccessibility && rig.poster.posts == 1)
        #expect(rig.pasteboard.publishedText == "later" && !rig.inserter.isRestorePending)
    }

    @Test func anAppChangedSinceTheReleaseStillGetsTheCopy() async {
        let rig = untrusted()
        let released = Self.field
        rig.focus.current = FocusSnapshot(pid: 200, bundleID: "com.example.other", element: element(200))
        let result = await rig.inserter.deliver("moved on", startFocus: released, releaseFocus: released)
        expectCopied(result, "moved on", rig)
    }

    @Test func aTypeInsteadAppGetsTheCopyToo() async {
        let pasteboard = FakePasteboard()
        let poster = FakePoster()
        let focus = FakeFocus()
        focus.current = Self.field
        let inserter = TextInserter(
            focus: focus, pasteboard: pasteboard, poster: poster, keys: FakeKeys(), schedule: { _, _ in },
            typesInsteadOfPaste: { _ in true }, isTrusted: { false })
        let result = await inserter.deliver("typed app", startFocus: nil)
        #expect(result.method == .clipboardOnly && result.needsAccessibility)
        #expect(pasteboard.publishedText == "typed app" && poster.posts == 0)
    }

    private func expectUntouched(_ rig: Rig, _ result: DeliveryResult) {
        #expect(rig.pasteboard.writes.isEmpty && rig.pasteboard.publishedText == "theirs")
        #expect(rig.poster.posts == 0 && !result.needsAccessibility && !result.wentIn)
    }

    @Test func aScreenThatIsAwayStillHoldsTheTake() async {
        let rig = untrusted()
        rig.inserter.screenAway = { true }
        let result = await rig.inserter.deliver("held", startFocus: Self.field)
        expectUntouched(rig, result)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
    }

    @Test(arguments: ["meant secure", "released secure", "secure input", "secure field"])
    func aTakeForAPasswordFieldReachesNothing(how: String) async {
        let rig = untrusted()
        var start: FocusSnapshot? = Self.field
        var released: FocusSnapshot?
        switch how {
        case "meant secure": start = Self.password
        case "released secure": released = Self.password
        case "secure input": rig.focus.isSecureInputEnabled = true
        default: rig.focus.current = Self.password
        }
        let result = await rig.inserter.deliver("hunter2", startFocus: start, releaseFocus: released)
        expectUntouched(rig, result)
        #expect(result.outcome == .secureDiscard && rig.inserter.lastDelivered != "hunter2")
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2")?.kind == .secure)
    }

    @Test func pasteLastCopiesToo() async {
        let rig = untrusted()
        rig.inserter.remember("said before")
        let pasted = await rig.inserter.pasteLastCapturingTake()
        guard let pasted else { Issue.record("nothing was re-delivered"); return }
        expectCopied(pasted.result, "said before", rig)
    }

    @Test func theGrantIsAskedForEveryDelivery() async {
        let rig = untrusted()
        let first = await rig.inserter.deliver("first", startFocus: Self.field)
        #expect(first.needsAccessibility && rig.poster.posts == 0)
        rig.trust.granted = true
        let second = await rig.inserter.deliver("second", startFocus: Self.field)
        rig.inserter.cancelVerification()
        #expect(second.method == .paste && !second.needsAccessibility && rig.poster.posts == 1)
    }

    private static let blocked = DeliveryResult(
        method: .none, outcome: .secureDiscard, focusMoved: false, target: nil, finalText: "", secureInputBlocked: true)

    private func expectRefused(_ result: DeliveryResult) {
        #expect(result.outcome == Self.blocked.outcome && result.secureInputBlocked && !result.needsAccessibility && !result.wentIn)
        #expect(!result.withholdsTranscript)
    }

    /// A rig whose first paste still holds the clipboard, so the next delivery has to wait on it.
    private func pastedOnce() async -> Rig {
        let rig = untrusted()
        rig.trust.granted = true
        _ = await rig.inserter.deliver("earlier", startFocus: nil)
        #expect(rig.inserter.isRestorePending && rig.poster.posts == 1)
        return rig
    }

    @Test func secureInputSeenAtTheStartOrReleaseKeepsTheTakeOffTheClipboard() async {
        let rig = untrusted()
        let result = await rig.inserter.deliver(
            "hunter2", startFocus: Self.field, releaseFocus: Self.field, take: nil, sawSecureInput: true, hold: nil)
        expectRefused(result)
        expectUntouched(rig, result)
        #expect(rig.inserter.lastDelivered == nil)
    }

    @Test func secureInputSeenChangesNothingWithTheGrant() async {
        let rig = untrusted()
        rig.trust.granted = true
        let result = await rig.inserter.deliver(
            "fine", startFocus: Self.field, releaseFocus: nil, take: nil, sawSecureInput: true, hold: nil)
        rig.inserter.cancelVerification()
        #expect(result.method == .paste && rig.poster.posts == 1)
    }

    @Test(arguments: [false, true]) func trustLostWhileWaitingOnAnEarlierPaste(sawSecureInput: Bool) async {
        let rig = await pastedOnce()
        rig.gate.onSleep = { _ in
            rig.trust.granted = false
            rig.pasteboard.read()
        }
        let result = await rig.inserter.deliver(
            "later", startFocus: nil, releaseFocus: nil, take: nil, sawSecureInput: sawSecureInput, hold: nil)
        #expect(rig.poster.posts == 1)
        if sawSecureInput {
            expectRefused(result)
            #expect(rig.inserter.lastDelivered == "earlier")
            #expect(rig.pasteboard.writes.map(\.text).contains("later") == false)
        } else {
            expectCopied(result, "later", rig, posts: 1)
        }
    }

    @Test(arguments: [false, true]) func trustLostWhileTheClipboardIsSaved(sawSecureInput: Bool) async {
        let rig = untrusted()
        rig.trust.granted = true
        let gate = SnapshotGate()
        rig.pasteboard.snapshotGate = gate
        let delivery = Task {
            await rig.inserter.deliver(
                "words", startFocus: nil, releaseFocus: nil, take: nil, sawSecureInput: sawSecureInput, hold: nil)
        }
        await pollUntil { gate.parked }
        rig.trust.granted = false
        gate.open()
        let result = await delivery.value
        #expect(rig.poster.posts == 0)
        if sawSecureInput {
            expectRefused(result)
            #expect(rig.pasteboard.publishedText == "theirs" && rig.inserter.lastDelivered == nil)
        } else {
            expectCopied(result, "words", rig)
        }
    }

    @Test func aTakeCanceledWhileTheClipboardIsSavedIsNeverCopied() async {
        let rig = untrusted()
        rig.trust.granted = true
        let gate = SnapshotGate()
        rig.pasteboard.snapshotGate = gate
        let delivery = Task { await rig.inserter.deliver("words", startFocus: nil) }
        await pollUntil { gate.parked }
        delivery.cancel()
        rig.trust.granted = false
        gate.open()
        let result = await delivery.value
        #expect(result.outcome == .failed("Paste canceled") && !result.needsAccessibility)
        #expect(rig.pasteboard.writes.isEmpty && rig.pasteboard.publishedText == "theirs" && rig.poster.posts == 0)
    }

    @Test func pasteLastKeepsItsTakeWhenSecureInputArrivesWithTheGrantGone() async {
        let rig = untrusted()
        rig.trust.granted = true
        rig.inserter.remember("said before")
        let gate = SnapshotGate()
        rig.pasteboard.snapshotGate = gate
        let delivery = Task { await rig.inserter.pasteLast() }
        await pollUntil { gate.parked }
        rig.focus.isSecureInputEnabled = true
        rig.trust.granted = false
        gate.open()
        let result = await delivery.value
        #expect(result?.outcome == .secureDiscard && result?.secureInputBlocked == true)
        #expect(rig.inserter.lastDelivered == "said before")
        #expect(rig.pasteboard.writes.isEmpty && rig.poster.posts == 0)
    }

    @Test func trustLostBeforeTheFirstTypedKeyCopiesInstead() async {
        let rig = untrusted()
        var granted = true
        rig.focus.onRecheck = { granted = false }
        let inserter = TextInserter(
            focus: rig.focus, pasteboard: rig.pasteboard, poster: rig.poster, keys: rig.keys, schedule: { _, _ in },
            typesInsteadOfPaste: { _ in true }, isTrusted: { granted })
        let result = await inserter.deliver("typed app", startFocus: nil)
        #expect(result.method == .clipboardOnly && result.needsAccessibility)
        #expect(rig.pasteboard.publishedText == "typed app" && rig.poster.posts == 0)
    }

    @Test func trustLostBetweenPartsStopsThePaste() async {
        let rig = Rig(chunks: true)
        let long = String(repeating: "word ", count: 600)
        #expect((PasteChunks.parts(long)?.count ?? 0) > 1)
        rig.poster.onPost = {
            Task { @MainActor in rig.pasteboard.read() }
            rig.trust.granted = false
        }
        let result = await rig.inserter.deliver(long, startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(result.outcome == .partialPaste && rig.poster.posts == 1)
    }

    @Test func anUnsettledEarlierPasteDoesNotBlockTheCopy() async {
        let rig = await pastedOnce()
        rig.trust.granted = false
        rig.gate.onSleep = { _ in rig.clock.advance(PasteboardSession.receiptCap + 1) }
        let result = await rig.inserter.deliver("later", startFocus: nil)
        expectCopied(result, "later", rig, posts: 1)
    }

    @Test(arguments: ["lock", "hold"]) func theScreenGoingDuringTheWaitHoldsTheTake(how: String) async {
        let rig = await pastedOnce()
        rig.trust.granted = false
        var away = false
        if how == "lock" { rig.inserter.liveScreenAway = { away } }
        rig.gate.onSleep = { _ in
            away = true
            rig.pasteboard.read()
        }
        var hold: (@MainActor () -> Bool)?
        if how == "hold" { hold = { away } }
        let result = await rig.inserter.deliver("later", startFocus: nil, releaseFocus: nil, take: nil, hold: hold)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason) && !result.needsAccessibility)
        #expect(!rig.pasteboard.writes.map(\.text).contains("later"))
    }

    @Test func aPasswordStartTakeThroughTheWaitReachesNothing() async {
        let rig = await pastedOnce()
        rig.trust.granted = false
        rig.gate.onSleep = { _ in rig.pasteboard.read() }
        let result = await rig.inserter.deliver("hunter2", startFocus: Self.password)
        #expect(result.outcome == .secureDiscard && result.withholdsTranscript && rig.poster.posts == 1)
        #expect(!rig.pasteboard.writes.map(\.text).contains("hunter2"))
        #expect(rig.inserter.lastDelivered != "hunter2")
    }

    @Test func theCopyKeepsItsConcealedMarker() async {
        let rig = untrusted()
        _ = await rig.inserter.deliver("private words", startFocus: Self.field)
        #expect(rig.pasteboard.writes.map(\.text) == ["private words"])
        #expect(rig.pasteboard.writes.last?.markers == PasteboardSession.concealedMarkers)
    }
}
