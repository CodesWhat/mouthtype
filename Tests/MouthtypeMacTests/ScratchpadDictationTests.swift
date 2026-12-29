import AppKit
import ApplicationServices
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

private let sentinel = "hunterseven"
private let ownPID = ProcessInfo.processInfo.processIdentifier

private func element(_ pid: pid_t) -> FocusedElement { FocusedElement(AXUIElementCreateApplication(pid)) }

/// Where the keyboard is, as Accessibility and AppKit each tell it.
private enum Place: String, Sendable {
    case pad, notes, password, unread
    /// The pad with focus, where Accessibility can't name a field.
    case blindPad
    /// The pad still key, over a readable element that is no text field and isn't marked secure.
    case containerOverPad
    /// Another Mouthtype window's text field, such as Settings search.
    case settings
    /// Another app's password panel holding the keyboard while AppKit still calls the pad key.
    case panelOverPad

    var snapshot: FocusSnapshot {
        switch self {
        case .pad:
            FocusSnapshot(
                pid: ownPID, bundleID: "com.codeswhat.mouthtype", appName: "Mouthtype", role: "AXTextArea", element: element(ownPID))
        case .notes: FocusSnapshot(pid: 7, bundleID: "com.apple.Notes", appName: "Notes", role: "AXTextArea", element: element(7))
        case .password:
            FocusSnapshot(
                pid: 8, bundleID: "com.apple.Safari", appName: "Safari", role: "AXTextField", isSecure: true, element: element(8))
        case .blindPad: FocusSnapshot(pid: ownPID, bundleID: "com.codeswhat.mouthtype", appName: "Mouthtype")
        case .unread: FocusSnapshot(pid: 9, bundleID: "com.apple.Terminal", appName: "Terminal", lookupFailed: true)
        case .containerOverPad:
            FocusSnapshot(
                pid: ownPID, bundleID: "com.codeswhat.mouthtype", appName: "Mouthtype", role: "AXGroup", element: element(8))
        case .settings:
            FocusSnapshot(
                pid: ownPID, bundleID: "com.codeswhat.mouthtype", appName: "Mouthtype", role: "AXTextField", element: element(6))
        case .panelOverPad:
            FocusSnapshot(
                pid: ownPID, bundleID: "com.codeswhat.mouthtype", appName: "Mouthtype", role: "AXTextField", isSecure: true,
                element: element(8))
        }
    }

    var padHasKey: Bool { self == .pad || self == .panelOverPad || self == .blindPad || self == .containerOverPad }
}

@MainActor private final class Desktop: FocusReading {
    var place = Place.notes
    var isSecureInputEnabled = false
    var trusted = true
    /// What the key-up read finds, when the field read after it would find something else.
    var keyUp: (@MainActor (inout FocusSnapshot) -> Void)?
    /// As the real key-up read, which has no role.
    func identitySnapshot() -> FocusSnapshot {
        var read = place.snapshot
        read.role = nil
        keyUp?(&read)
        return read
    }
    func snapshot() -> FocusSnapshot { place.snapshot }
    /// The frontmost app, when it has moved on from the focus the reads still find.
    var frontmost: Place?
    var onTextRead: (@MainActor () -> Void)?
    func snapshotApplication() -> FocusSnapshot {
        let now = (frontmost ?? place).snapshot
        return FocusSnapshot(pid: now.pid, bundleID: now.bundleID, appName: now.appName)
    }
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor {
        onTextRead?()
        return .unknown
    }
}

@MainActor private final class Keys: PasteEventPosting, PasteKeyResolving {
    var posted: [String] = []
    func pasteKeyCode() -> CGKeyCode? { 9 }
    func postPaste(keyCode: CGKeyCode, targetPID: pid_t?) -> Bool {
        posted.append("paste")
        return true
    }
    func postReturn(chord: SendChord, targetPID: pid_t?) -> Bool {
        posted.append("return")
        return true
    }
    func postText(_ text: String, targetPID: pid_t?) -> Bool {
        posted.append("text")
        return true
    }
}

@MainActor private final class Capture: DictationCapturing {
    var onInterrupted: (@MainActor () -> Void)?
    var onStop: (@MainActor () -> Void)?
    func start(keyDownAtNanos: UInt64) async throws {}
    func stop() async throws -> CapturedAudio {
        onStop?()
        let samples = [Float](repeating: 0, count: 8_000) + (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
        return CapturedAudio(
            samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: nil, deviceTransport: "test", firstSampleMs: 0,
            firstNonzeroMs: 0, captureStartMs: 0, audioMs: 1_500)
    }
    func cancel() async {}
}

@MainActor private final class Engine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    var texts: [String] = []
    var holds = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    var waiting: Int { held.count }
    func transcribe(samples: [Float]) async throws -> Transcription {
        let text = texts.isEmpty ? "Hello world." : texts.removeFirst()
        if holds > 0 {
            holds -= 1
            await withCheckedContinuation { held.append($0) }
        }
        return Transcription(text: text, processingSeconds: 0, engineID: "stub")
    }
    func release() {
        let all = held
        held = []
        all.forEach { $0.resume() }
    }
}

private final class Translator: TakeTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [String] = []
    var texts: [String] { lock.withLock { heard } }
    func translate(_ text: String, from: Locale.Language, to: Locale.Language) async throws -> String {
        lock.withLock { heard.append(text) }
        return "Hola."
    }
}

@MainActor private final class Pill: DictationPill {
    var messages: [PillMessage] = []
    func showRecording() {}
    func showHandsFree() {}
    func showHandsFreeNotice(_ text: String, duration: TimeInterval) {}
    func showProcessing(cancellable: Bool) {}
    func showMessage(_ message: PillMessage, duration: TimeInterval) { messages.append(message) }
    func hide() {}
}

@MainActor private final class Cards: DictationCards {
    var presented: [DeliveryCard] = []
    var onUndo: (@MainActor () -> Void)?
    var onDismissed: (@MainActor (DeliveryCard) -> Void)?
    var onCardChange: (@MainActor (DeliveryCard?) -> Void)?
    func present(_ card: DeliveryCard, actions: [CardAction: @MainActor () -> Void]) { presented.append(card) }
    func present(_ card: DeliveryCard, takeID: String?, actions: [CardAction: @MainActor () -> Void]) { presented.append(card) }
    func dismiss() {}
    func dismiss(ifTakeID id: String) {}
}

@MainActor private final class Sounds: SoundPlayer {
    func playStart() {}
    func playStop() {}
    func playLock() {}
    func playError() {}
}

private final class Screen: ScreenStateReading {
    var locked = false
    func sessionIsLocked() -> Bool? { locked }
    func displayIsAsleep() -> Bool { false }
}

/// The real controller, inserter, pad, store, archive and hook, over a fake desktop and a private pasteboard.
@MainActor private final class Rig {
    let desktop = Desktop()
    let capture = Capture()
    let locks = NotificationCenter()
    let translator = Translator()
    let keys = Keys()
    let engine = Engine()
    let pill = Pill()
    let cards = Cards()
    let screen = Screen()
    let board = NSPasteboard.withUniqueName()
    let runner = FakeHookRunner()
    let directory = TestScratch.folder("scratchpad-takes")
    let store: TranscriptStore
    let archive: AudioArchive
    let pad: ScratchpadModel
    let window: NSWindow
    let inserter: TextInserter
    let controller: DictationController
    let clock = SystemDictationClock()
    var events: [TakeEvent] = []

    init(spokenSend: SpokenSend? = nil, typing: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try TranscriptStore(url: directory.appendingPathComponent("mouthtype.sqlite"))
        archive = AudioArchive(supportDirectory: directory)
        let desktop = desktop
        pad = ScratchpadModel(
            pasteboard: board, defaults: TestDefaults.make("scratchpad-takes"), isAppActive: { desktop.place.padHasKey },
            isKey: { _ in desktop.place.padHasKey })
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pad.scrollView
        inserter = TextInserter(
            focus: desktop, pasteboard: SystemPasteboard(board), poster: keys, keys: keys, schedule: { _, _ in },
            typesInsteadOfPaste: { _ in typing }, isTrusted: { desktop.trusted })
        var pipeline = DictationPipeline(store: TranscriptStoreWriter(store: store), archive: archive, engine: engine, clock: clock)
        pipeline.settings = { CleanupSettings() }
        pipeline.appStyles = { AppCleanupStyles() }
        pipeline.languageRequest = { .english }
        pipeline.historyPaused = { false }
        pipeline.boostSavedWords = { false }
        controller = DictationController(
            capture: capture, engine: engine, pipeline: pipeline, inserter: inserter, pill: pill, sounds: Sounds(), clock: clock,
            cards: cards, prepareSendTarget: { _ in nil }, spokenSend: { spokenSend }, spokenTone: { nil },
            screenInterruptions: ScreenInterruptionObserver(
                workspaceCenter: NotificationCenter(), distributedCenter: locks, state: screen), translator: translator,
            scratchpad: pad)
        let defaults = TestDefaults.make("scratchpad-hook")
        defaults.set("/usr/bin/true", forKey: DictationHook.pathKey)
        let hook = DictationHook(defaults: defaults, runner: runner)
        hook.setIncludesText(true)
        controller.onTakeEvent = { [weak self] event in
            self?.events.append(event)
            hook.send(event)
        }
        focus(.notes)
    }

    func focus(_ place: Place) {
        desktop.place = place
        window.makeFirstResponder(pad.textView)
    }

    func press(_ place: Place) async {
        focus(place)
        await controller.handle(.pressed(at: clock.nowNanos()))
    }

    func release(_ place: Place) async {
        focus(place)
        await controller.handle(.released(at: clock.nowNanos()))
    }

    func dictate(_ pressed: Place = .pad, _ released: Place = .pad) async {
        await press(pressed)
        await release(released)
        await controller.waitForProcessing()
    }

    /// Ends the recording without a release, by Escape or by losing the microphone.
    func stopWithoutRelease(_ how: String) async {
        if how == "undo" {
            await controller.handle(.cancelled(reason: .escape))
        } else {
            capture.onInterrupted?()
            await pollUntil { cards.presented.contains { if case .micDisconnected = $0.kind { true } else { false } } }
        }
    }

    func runAgain(_ how: String) async {
        if how == "undo" { await controller.undoCancel() } else { await controller.insertInterrupted() }
    }

    var row: DictationRecord? {
        get throws { try events.first.flatMap { try store.dictation(id: $0.take) } }
    }

    var audioFiles: [String] { (try? FileManager.default.contentsOfDirectory(atPath: archive.directory.path)) ?? [] }

    var hookInput: String { runner.calls.map { String(decoding: $0.input, as: UTF8.self) }.joined() }
}

@Suite(.serialized) @MainActor struct ScratchpadDictationTests {
    @Test func aTakePressedAndReleasedInThePadGoesThereAndNowhereElse() async throws {
        let rig = try Rig()
        let untouched = rig.board.changeCount
        rig.engine.texts = ["Buy \(sentinel)."]
        await rig.dictate()
        #expect(rig.pad.textView.string == "Buy \(sentinel).")
        #expect(rig.keys.posted.isEmpty)
        #expect(rig.board.changeCount == untouched)
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.inserter.lastDelivered == "Buy \(sentinel).")
        let row = try #require(try rig.row)
        #expect(row.insertMethod == "scratchpad" && row.finalText == "Buy \(sentinel)." && row.appName == "Mouthtype")
        #expect(rig.audioFiles.count == 1)
        #expect(rig.events.last?.outcome == .inserted && rig.events.last?.text == "Buy \(sentinel).")
        await pollUntil { rig.runner.calls.count == 3 }
        #expect(rig.hookInput.contains(sentinel))
        #expect(rig.pad.pendingTakes.isEmpty)
    }

    @Test(arguments: [
        ["password", "pad"], ["pad", "password"], ["panelOverPad", "pad"], ["pad", "panelOverPad"], ["pad", "unread", "secureInput"],
        ["unread", "pad", "secureInput"], ["pad", "blindPad", "secureInput"], ["blindPad", "pad", "secureInput"],
        ["pad", "containerOverPad", "secureInput"], ["containerOverPad", "pad", "secureInput"],
    ])
    func aPasswordTakeAroundThePadAppearsNowhere(take: [String]) async throws {
        let rig = try Rig()
        let pressed = try #require(Place(rawValue: take[0]))
        let released = try #require(Place(rawValue: take[1]))
        let untouched = rig.board.changeCount
        rig.engine.texts = [sentinel]
        rig.desktop.isSecureInputEnabled = take.count > 2
        await rig.dictate(pressed, released)
        try expectNothingKept(rig, untouched: untouched)
        await pollUntil { rig.runner.calls.count == 3 }
        #expect(!rig.hookInput.contains(sentinel))
    }

    private func expectNothingKept(_ rig: Rig, untouched: Int) throws {
        let row = try #require(try rig.row)
        #expect(row.rawText == nil && row.detText == nil && row.finalText == nil && row.wordTimingsJson == nil)
        #expect(row.isSecure == true && row.insertOutcome == "secure discard" && row.insertMethod == "none")
        #expect(try rig.store.editOps(id: row.id).isEmpty)
        #expect(try rig.store.recentTakes(limit: 10).isEmpty)
        #expect(try rig.store.recentTakes(limit: 10, query: sentinel).isEmpty)
        #expect(try rig.store.lastTranscriptTake() == nil)
        #expect(rig.audioFiles.isEmpty)
        #expect(rig.inserter.lastDelivered == nil)
        #expect(rig.pad.textView.string.isEmpty)
        #expect(rig.keys.posted.isEmpty)
        #expect(rig.board.changeCount == untouched && rig.board.string(forType: .string) == nil)
        #expect(rig.cards.presented == [.secureDiscarded])
        #expect(!rig.pill.messages.contains { $0.headline.contains(sentinel) })
        #expect(rig.events.allSatisfy { $0.text == nil })
        #expect(rig.events.last?.outcome == .empty)
        #expect(rig.pad.pendingTakes.isEmpty)
    }

    @Test(arguments: ["another element", "no element", "secure unread", "read failed"])
    func aFieldReadDoesNotClearADifferentKeyUpRead(keyUp: String) async throws {
        let rig = try Rig()
        let untouched = rig.board.changeCount
        rig.engine.texts = [sentinel]
        rig.desktop.isSecureInputEnabled = true
        // A password panel up at the key-up read and gone by the field read.
        rig.desktop.keyUp = { read in
            switch keyUp {
            case "another element": read.element = element(8)
            case "no element": read.element = nil
            case "secure unread": read.secureUnread = true
            default: read.readsFailed = true
            }
        }
        await rig.dictate()
        try expectNothingKept(rig, untouched: untouched)
    }

    @Test(arguments: ["undo", "insert"], [true, false])
    func aTakeThatMayHaveStoppedOverAPasswordIsDiscardedWhereverItRunsAgain(how: String, translated: Bool) async throws {
        let rig = try Rig()
        let untouched = rig.board.changeCount
        rig.engine.texts = [sentinel]
        if translated { rig.controller.pendingTranslationTarget = Locale.Language(identifier: "es") }
        await rig.press(.notes)
        rig.focus(.blindPad)
        rig.desktop.isSecureInputEnabled = true
        await rig.stopWithoutRelease(how)
        rig.desktop.isSecureInputEnabled = false
        rig.focus(.notes)
        await rig.runAgain(how)
        #expect(rig.cards.presented.last == .secureDiscarded)
        #expect(rig.translator.texts.isEmpty)
        #expect(rig.keys.posted.isEmpty && rig.board.changeCount == untouched && rig.inserter.lastDelivered == nil)
        #expect(try rig.store.recentTakes(limit: 10, query: sentinel).isEmpty)
        #expect(rig.audioFiles.isEmpty)
    }

    @Test(arguments: [true, false])
    func quittingReadsWhereTheRecordingStoppedBeforeAnyWait(inPassword: Bool) async throws {
        let rig = try Rig()
        await rig.press(.notes)
        rig.focus(inPassword ? .password : .notes)
        // Focus moves on while the stop is under way.
        rig.capture.onStop = { rig.focus(inPassword ? .notes : .password) }
        #expect(await rig.controller.prepareForTermination())
        #expect(rig.audioFiles.isEmpty == inPassword)
    }

    @Test(arguments: ["blindPad", "settings"])
    func aTakeReleasedInThePadGoesIntoNoneOfOurWindows(released: String) async throws {
        let rig = try Rig()
        let place = try #require(Place(rawValue: released))
        rig.engine.holds = 1
        // Released in the pad, or in a Settings field to show a take that never touched the pad still pastes there.
        await rig.press(place == .settings ? .settings : .notes)
        await rig.release(place)
        rig.focus(.settings)
        await pollUntil { rig.engine.waiting == 1 }
        rig.engine.release()
        await rig.controller.waitForProcessing()
        #expect(rig.keys.posted == (place == .settings ? ["paste"] : []))
        #expect(rig.cards.presented == (place == .settings ? [] : [.pasteFailed("Hello world.")]))
    }

    @Test func cancellingReadsAPanelOverThePadBeforeAnythingElseRuns() async throws {
        let rig = try Rig()
        let untouched = rig.board.changeCount
        rig.engine.texts = [sentinel]
        rig.desktop.isSecureInputEnabled = true
        await rig.press(.pad)
        rig.focus(.panelOverPad)
        // The panel closes at the first chance anything else gets to run.
        let closing = Task { @MainActor in rig.focus(.pad) }
        await rig.controller.handle(.cancelled(reason: .escape))
        await closing.value
        rig.desktop.isSecureInputEnabled = false
        await rig.controller.undoCancel()
        #expect(rig.cards.presented.last == .secureDiscarded)
        #expect(rig.pad.textView.string.isEmpty && rig.inserter.lastDelivered == nil && rig.audioFiles.isEmpty)
        #expect(rig.board.changeCount == untouched && rig.keys.posted.isEmpty)
        #expect(try rig.store.recentTakes(limit: 10, query: sentinel).isEmpty)
    }

    @Test(arguments: [false, true])
    func keysBoundForOurOwnProcessAreKeptOutWhateverIsFrontmost(typing: Bool) async throws {
        let rig = try Rig(typing: typing)
        rig.engine.holds = 1
        await rig.press(.notes)
        await rig.release(.blindPad)
        rig.focus(.settings)
        // The delivery has chosen this process; another app comes forward before the keys go.
        rig.desktop.onTextRead = { rig.desktop.frontmost = .notes }
        await pollUntil { rig.engine.waiting == 1 }
        rig.engine.release()
        await rig.controller.waitForProcessing()
        #expect(rig.desktop.frontmost == .notes)
        #expect(rig.keys.posted.isEmpty)
        #expect(rig.cards.presented == [.pasteFailed("Hello world.")])
    }

    @Test func secureInputLeftOnElsewhereDoesNotKeepAReadablePadTakeOut() async throws {
        let rig = try Rig()
        rig.desktop.isSecureInputEnabled = true
        await rig.dictate()
        #expect(rig.pad.textView.string == "Hello world.")
    }

    @Test(arguments: ["undo", "insert", "quit"])
    func aTakeStoppedInAPasswordFieldKeepsNothing(how: String) async throws {
        let rig = try Rig()
        let untouched = rig.board.changeCount
        rig.engine.texts = [sentinel]
        await rig.press(.notes)
        rig.focus(.password)
        if how == "quit" {
            #expect(await rig.controller.prepareForTermination())
        } else {
            await rig.stopWithoutRelease(how)
            // Run again from an ordinary field.
            rig.focus(.notes)
            await rig.runAgain(how)
            #expect(rig.cards.presented.last == .secureDiscarded)
        }
        let row = try #require(try rig.row)
        #expect(row.rawText == nil && row.detText == nil && row.finalText == nil && row.isSecure == true)
        #expect(try rig.store.recentTakes(limit: 10, query: sentinel).isEmpty)
        #expect(rig.audioFiles.isEmpty)
        #expect(rig.keys.posted.isEmpty && rig.board.changeCount == untouched && rig.inserter.lastDelivered == nil)
    }

    @Test(arguments: ["undo", "insert"], [true, false])
    func aTakeRunAgainAfterClearOrCloseWaitsOnACard(how: String, cleared: Bool) async throws {
        let rig = try Rig()
        #expect(rig.pad.insert("Kept."))
        await rig.press(.pad)
        await rig.stopWithoutRelease(how)
        if cleared { rig.pad.clear() } else { rig.pad.closed() }
        rig.focus(.pad)
        await rig.runAgain(how)
        #expect(rig.pad.textView.string == (cleared ? "" : "Kept."))
        #expect(rig.cards.presented.last == .pasteFailed("Hello world."))
        #expect(rig.keys.posted.isEmpty)
    }

    @Test(arguments: ["undo", "insert"], ["pad", "notes"])
    func aLockWhileATakeRunsAgainHoldsIt(how: String, place: String) async throws {
        let rig = try Rig()
        let target = try #require(Place(rawValue: place))
        await rig.press(target)
        await rig.stopWithoutRelease(how)
        rig.engine.holds = 1
        let run = Task { await rig.runAgain(how) }
        await pollUntil { rig.engine.waiting == 1 }
        rig.locks.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.locks.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        rig.engine.release()
        await run.value
        #expect(rig.pad.textView.string.isEmpty && rig.keys.posted.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
    }

    @Test func releasedInThePadWithoutAccessibilityStillGoesToTheClipboard() async throws {
        let rig = try Rig()
        rig.desktop.trusted = false
        await rig.dictate(.notes, .pad)
        #expect(rig.board.string(forType: .string) == "Hello world.")
        #expect(rig.pad.textView.string.isEmpty && rig.keys.posted.isEmpty)
        #expect(try rig.row?.insertMethod == "clipboard only")
    }

    @Test func pressedInThePadWithoutAccessibilityLeavesTheClipboardAlone() async throws {
        let rig = try Rig()
        rig.desktop.trusted = false
        let untouched = rig.board.changeCount
        await rig.dictate(.pad, .notes)
        #expect(rig.board.changeCount == untouched && rig.keys.posted.isEmpty)
        #expect(rig.cards.presented == [.pasteFailed("Hello world.")])
    }

    @Test(arguments: ["pad", "notes"])
    func aTypedTakeIsNeverTypedIntoThePad(released: String) async throws {
        let rig = try Rig(typing: true)
        let target = try #require(Place(rawValue: released))
        await rig.dictate(.notes, target)
        #expect(rig.keys.posted == (target == .pad ? [] : ["text"]))
        #expect(rig.cards.presented == (target == .pad ? [.pasteFailed("Hello world.")] : []))
    }

    @Test(arguments: ["Lunch at noon, send it.", "Send it."])
    func aSendPhraseReleasedInThePadWaitsOnACardWithItsWords(spoken: String) async throws {
        let rig = try Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = [spoken]
        await rig.dictate(.notes, .pad)
        #expect(rig.keys.posted.isEmpty)
        let kept = try #require(rig.cards.presented.last?.transcript)
        #expect(kept.lowercased().contains("send it"))
    }

    @Test func aTakeRunAgainWithAPasswordFieldFocusedKeepsNothing() async throws {
        let rig = try Rig()
        let untouched = rig.board.changeCount
        rig.engine.texts = [sentinel]
        await rig.press(.pad)
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.focus(.password)
        await rig.controller.undoCancel()
        #expect(rig.pad.textView.string.isEmpty && rig.inserter.lastDelivered == nil && rig.audioFiles.isEmpty)
        #expect(rig.cards.presented.last == .secureDiscarded)
        #expect(rig.board.changeCount == untouched)
        #expect(try rig.store.recentTakes(limit: 10, query: sentinel).isEmpty)
    }

    @Test func pressedInThePadAndReleasedElsewhereWaitsOnACardAndNeverPastes() async throws {
        let rig = try Rig()
        await rig.dictate(.pad, .notes)
        #expect(rig.keys.posted.isEmpty && rig.pad.textView.string.isEmpty)
        #expect(rig.cards.presented == [.pasteFailed("Hello world.")])
        #expect(try rig.row?.insertOutcome == "not landed")
        #expect(rig.pad.pendingTakes.isEmpty)
    }

    @Test(arguments: [true, false])
    func pressedElsewhereAndReleasedInThePadNeverPastesIntoOurWindow(staysThere: Bool) async throws {
        let rig = try Rig()
        rig.engine.holds = 1
        await rig.press(.notes)
        await rig.release(.pad)
        if !staysThere { rig.focus(.notes) }
        await pollUntil { rig.engine.waiting == 1 }
        rig.engine.release()
        await rig.controller.waitForProcessing()
        #expect(rig.keys.posted.isEmpty && rig.pad.textView.string.isEmpty)
        #expect(rig.cards.presented == [.pasteFailed("Hello world.")])
    }

    @Test func aTakeAwayFromThePadPastesAsBefore() async throws {
        let rig = try Rig()
        await rig.dictate(.notes, .notes)
        #expect(rig.keys.posted == ["paste"] && rig.pad.textView.string.isEmpty)
    }

    @Test func switchingAwayWhileItTranscribesStillFillsThePad() async throws {
        let rig = try Rig()
        rig.engine.holds = 1
        await rig.press(.pad)
        await rig.release(.pad)
        #expect(rig.pad.pendingTakes.count == 1)
        rig.focus(.password)
        await pollUntil { rig.engine.waiting == 1 }
        rig.engine.release()
        await rig.controller.waitForProcessing()
        #expect(rig.pad.textView.string == "Hello world." && rig.keys.posted.isEmpty)
        #expect(rig.pad.pendingTakes.isEmpty)
    }

    @Test func queuedTakesLandInTheOrderSpoken() async throws {
        let rig = try Rig()
        rig.engine.texts = ["First one.", "Second one."]
        rig.engine.holds = 1
        await rig.press(.pad)
        await rig.release(.pad)
        await pollUntil { rig.engine.waiting == 1 }
        await rig.press(.pad)
        await rig.release(.pad)
        #expect(rig.pad.pendingTakes.count == 2)
        rig.engine.release()
        await rig.controller.waitForProcessing()
        #expect(rig.pad.textView.string == "First one. Second one.")
        #expect(rig.pad.pendingTakes.isEmpty)
    }

    @Test(arguments: ["clear", "close"])
    func clearOrCloseWhileATakeRunsSendsItToACard(how: String) async throws {
        let rig = try Rig()
        #expect(rig.pad.insert("Kept."))
        rig.engine.holds = 1
        await rig.press(.pad)
        await rig.release(.pad)
        await pollUntil { rig.engine.waiting == 1 }
        if how == "clear" { rig.pad.clear() } else { rig.pad.closed() }
        rig.engine.release()
        await rig.controller.waitForProcessing()
        #expect(rig.pad.textView.string == (how == "clear" ? "" : "Kept."))
        #expect(rig.cards.presented == [.pasteFailed("Hello world.")])
        #expect(try rig.row?.insertMethod == "none")
        // A take started afterwards goes in as usual.
        await rig.dictate()
        #expect(rig.pad.textView.string.hasSuffix("Hello world."))
    }

    @Test func aRefusedEditIsNotStoredAsInserted() async throws {
        let rig = try Rig()
        rig.pad.textView.isEditable = false
        await rig.dictate()
        #expect(rig.pad.textView.string.isEmpty)
        #expect(rig.cards.presented == [.pasteFailed("Hello world.")])
        let row = try #require(try rig.row)
        #expect(row.insertMethod == "none" && row.insertOutcome == "not landed")
        #expect(rig.inserter.lastDelivered == "Hello world.")
        #expect(rig.events.last?.outcome == .kept)
    }

    @Test func aSendPhraseStaysInThePadAndSendsNothing() async throws {
        let rig = try Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Lunch at noon, send it."]
        await rig.dictate()
        #expect(rig.pad.textView.string == "Lunch at noon, send it.")
        #expect(rig.keys.posted.isEmpty)
    }

    @Test func aLockMidTakeHoldsTheTextAndLeavesThePadAlone() async throws {
        let rig = try Rig()
        await rig.press(.pad)
        rig.screen.locked = true
        await rig.release(.pad)
        await rig.controller.waitForProcessing()
        #expect(rig.pad.textView.string.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world." && rig.cards.presented.last?.actions == [.copy])
    }

    @Test(arguments: [true, false])
    func undoPutsAPadTakeBackOnlyWithThePadStillFocused(inPad: Bool) async throws {
        let rig = try Rig()
        await rig.press(.pad)
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.pad.pendingTakes.isEmpty)
        rig.focus(inPad ? .pad : .notes)
        await rig.controller.undoCancel()
        #expect(rig.pad.textView.string == (inPad ? "Hello world." : ""))
        #expect(rig.keys.posted.isEmpty)
        #expect(rig.cards.presented.last == (inPad ? .cancelled() : .pasteFailed("Hello world.")))
    }

    @Test func aShortTapLeavesNothingOnTheWay() async throws {
        let rig = try Rig()
        await rig.press(.pad)
        #expect(rig.pad.pendingTakes.count == 1)
        await rig.controller.handle(.discarded(reason: .tooShort))
        #expect(rig.pad.pendingTakes.isEmpty)
    }

    @Test func aPadInsertIsNeverEnoughToKeepASecureTake() async throws {
        let rig = try Rig()
        var session = DictationSession(id: UUID().uuidString, startedAt: rig.clock.now(), keyDownAt: rig.clock.nowNanos())
        session.releasedInPasswordField = true
        var pipeline = DictationPipeline(
            store: TranscriptStoreWriter(store: rig.store), archive: rig.archive, engine: rig.engine, clock: rig.clock)
        pipeline.historyPaused = { false }
        session.rowOpen = await pipeline.begin(session, target: DictationTarget(appName: "Mouthtype"))
        await pipeline.recordInsertion(
            DeliveryResult(method: .scratchpad, outcome: .unknown, focusMoved: false, target: nil, finalText: sentinel), session: session)
        let row = try #require(try rig.store.dictation(id: session.id))
        #expect(row.finalText == nil && row.isSecure == true)
    }
}
