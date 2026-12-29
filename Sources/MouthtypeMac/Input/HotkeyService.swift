// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore

/// Wires the event taps into the gesture state machine and reports `HotkeyEvent`s on the main actor.
///
/// Tap 1 (flags, listen-only) is always on. Tap 2 (keys, active) exists only while a recording is in
/// progress, so the tap that could break typing lives for seconds, not hours. Fn remap mode and the
/// probes keep tap 2 on permanently: the remap has to swallow its destination key (and stands in for the Fn combos
/// it broke), the probes log keys.
@MainActor
final class HotkeyService {
    struct Options: Sendable {
        var source: HotkeySource
        var configuration: GestureConfiguration
        /// Keep the key tap on while idle so key events can be logged. Diagnostics only.
        var observesKeys: Bool
        /// An extra mouse button that dictates like the shortcut. `.none` installs no mouse tap at all.
        var mouseTrigger: MouseTrigger
        /// A function key that dictates like the shortcut. `.none` registers nothing.
        var triggerKey: TriggerKey

        init(
            source: HotkeySource = .fnFlag, configuration: GestureConfiguration = .default, observesKeys: Bool = false,
            mouseTrigger: MouseTrigger = .none, triggerKey: TriggerKey = .none
        ) {
            self.source = source
            self.configuration = configuration
            self.observesKeys = observesKeys
            self.mouseTrigger = mouseTrigger
            self.triggerKey = triggerKey
        }
    }

    enum StartError: Error, Equatable {
        case accessibilityMissing
        case tapCreateFailed
        case hotKeyRefused
    }

    let events: AsyncStream<HotkeyEvent>
    private(set) var health: HotkeyHealth = .off {
        didSet { if health != oldValue { onHealthChange?(health) } }
    }
    var onHealthChange: (@MainActor (HotkeyHealth) -> Void)?
    /// Runs on every watchdog tick, for checks that live outside the taps (the Fn remap still being in the HID mapping).
    var onWatchdog: (@MainActor () -> Void)?
    /// The one-second check saw the Accessibility grant gone while the taps were up.
    var onAccessibilityLost: (@MainActor () -> Void)?
    /// A move from the held hot key to the taps failed both ways, so nothing is listening.
    var onStopped: (@MainActor () -> Void)?
    /// Every sample either tap delivers, before it reaches the processor. For the probes.
    var sampleObserver: (@MainActor (TapSample) -> Void)?

    /// What can press. The first to start a held take owns it until it lets go.
    private enum PressSource { case shortcut, mouse, triggerKey }

    private struct Slot {
        var tap: (any TapHandle)?
        var recovery = TapRecovery()
        var retry: Task<Void, Never>?
    }

    static let monitorInterval: Duration = .seconds(1)
    static let watchdogEveryTicks = 5

    private var options: Options
    private let otherKeysHeldProbe: @MainActor ([UInt16]) -> Bool
    private let system: any HotkeySystem
    private let keys: any HotKeyRegistering
    private let escapeKeys: any HotKeyRegistering
    private let triggerKeys: any HotKeyRegistering
    private let now: @MainActor () -> UInt64
    /// The shortcut macOS is holding for us while there's no Accessibility access, so no tap. Nil in tap mode.
    private var heldShortcut: DictationShortcut?
    /// Accessibility arrived mid-take: the taps go up once the take is over and the key is up.
    private var tapsDue = false
    /// The press time of the take the engine is on, which names it to the controller. An adopted take brings its own.
    private var takeStart: UInt64 = 0
    private let eventSink: AsyncStream<HotkeyEvent>.Continuation
    private var messages: AsyncStream<TapMessage>
    private var messageSink: AsyncStream<TapMessage>.Continuation
    let shared = TapShared()
    private let emulator = KeyEmulator()
    private var engine: GestureEngine
    private var mapper: HotkeyInputMapper
    private var mouseMapper = MouseInputMapper()
    private var keyMapper = MouseInputMapper()
    /// The choice `triggerKeys` was last registered for. It lags `options` while the old key still holds a take.
    private var registeredTriggerKey = TriggerKey.none
    /// Raised on every register and unregister, so a key event still queued from an earlier registration is dropped.
    private var triggerRegistration = 0
    /// Whose press started the held take. A locked take belongs to nobody.
    private var owner: PressSource?
    /// Whose press started the latest take, locked or not. Nil for one started from outside the keyboard.
    private var takeSource: PressSource?
    private var lastPress: PressSource?
    /// The shortcut went down during another source's take, so it does nothing until it's fully up.
    private var shortcutSpent = false
    private var thread: TapThread?
    private var slots: [TapRole: Slot] = [:]
    private var secureInput = false
    private var consumer: Task<Void, Never>?
    private var monitor: Task<Void, Never>?

    convenience init(options: Options = Options()) {
        self.init(options: options, otherKeysHeld: HotkeyService.liveKeysHeld)
    }

    init(
        options: Options, otherKeysHeld: @escaping @MainActor ([UInt16]) -> Bool, system: any HotkeySystem = LiveHotkeySystem(),
        keys: any HotKeyRegistering = GlobalShortcuts(signature: 0x4D54_444B),  // 'MTDK'
        escapeKeys: any HotKeyRegistering = GlobalShortcuts(signature: 0x4D54_4553),  // 'MTES'
        triggerKeys: any HotKeyRegistering = GlobalShortcuts(signature: 0x4D54_544B),  // 'MTTK'
        now: @escaping @MainActor () -> UInt64 = HostClock.now
    ) {
        self.options = options
        self.system = system
        self.keys = keys
        self.escapeKeys = escapeKeys
        self.triggerKeys = triggerKeys
        self.now = now
        otherKeysHeldProbe = otherKeysHeld
        engine = GestureEngine(configuration: options.configuration)
        mapper = HotkeyInputMapper(source: options.source)
        (events, eventSink) = AsyncStream.makeStream(of: HotkeyEvent.self)
        (messages, messageSink) = AsyncStream.makeStream(of: TapMessage.self)
    }

    var source: HotkeySource { options.source }
    /// Listening, by taps or by a held hot key.
    var isRunning: Bool { thread != nil || heldShortcut != nil }

    private var processing = false

    /// For the self-test: whether the key tap exists right now.
    var keyTapInstalled: Bool { slots[.keys]?.tap != nil }

    private var keyTapStaysOn: Bool {
        if options.observesKeys { return true }
        if case .remapped = options.source { return true }
        if case .shortcut = options.source { return true }
        return false
    }

    private var swallowedKey: UInt16? {
        if case let .remapped(code) = options.source { return code }
        return nil
    }

    private var shortcut: DictationShortcut? {
        if case let .shortcut(value) = options.source { return value }
        return nil
    }

    var mouseTrigger: MouseTrigger { options.mouseTrigger }
    /// Whether the last `.pressed` sent came from the mouse trigger and not the keyboard.
    private(set) var pressFromMouse = false

    /// Whether the last `.pressed` sent came from the trigger key.
    private(set) var pressFromTriggerKey = false
    private(set) var triggerKeyState: TriggerKeyState = .off {
        didSet { if triggerKeyState != oldValue { onTriggerKeyStateChange?() } }
    }
    var onTriggerKeyStateChange: (@MainActor () -> Void)?

    /// The mouse button is down and its press was passed to the engine (not refused).
    private var mouseHeld: Bool { mouseMapper.held }

    /// The owner of the held take, while it's still down.
    private var holding: PressSource? {
        switch owner {
        case .shortcut?: mapper.hotkeyHeld ? .shortcut : nil
        case .mouse?: mouseMapper.held ? .mouse : nil
        case .triggerKey?: keyMapper.held ? .triggerKey : nil
        case nil: nil
        }
    }

    private var armedKeyCode: UInt16? { UInt16(exactly: shared.triggerKeyCode.load(ordering: .relaxed)) }

    // MARK: - Lifecycle

    /// Creates the always-on tap. Taps are made only once Accessibility is granted, so macOS has no reason to raise an Input
    /// Monitoring prompt. Without the grant, a shortcut macOS can hold by itself is registered instead.
    func start() throws {
        guard system.isProcessTrusted else { return try startWithoutTaps() }
        if heldShortcut != nil { stop() }
        guard slots[.flags]?.tap == nil else { return }
        let thread = TapThread()
        self.thread = thread
        // A stream whose consumer was cancelled is finished, so each run gets its own.
        (messages, messageSink) = AsyncStream.makeStream(of: TapMessage.self)
        // The listen-only tap also counts keys and clicks (nothing forwarded). If macOS refuses that mask, fall back to
        // the plain flag tap and leave the input count untracked, so the paste-spacing fallback stands down.
        var flagsTap = makeTap(.flags, countsInput: true)
        shared.inputTracked.store(flagsTap != nil, ordering: .relaxed)
        if flagsTap == nil {
            Log.hotkey.error("input-counting tap refused; paste spacing will not guess")
            flagsTap = makeTap(.flags)
        }
        guard let flagsTap else {
            thread.stop()
            self.thread = nil
            throw StartError.tapCreateFailed
        }
        slots[.flags] = Slot(tap: flagsTap)
        if keyTapStaysOn {
            guard let keyTap = makeTap(.keys) else {
                stop()
                throw StartError.tapCreateFailed
            }
            slots[.keys] = Slot(tap: keyTap)
        } else if processing || engine.isRecording, let keyTap = makeTap(.keys) {
            // A restart mid-take, or a take adopted before the taps were up: Esc still needs its tap. Refusal here isn't fatal.
            slots[.keys] = Slot(tap: keyTap)
        }
        // Same Accessibility grant as the other taps, so no new permission. It consumes only the chosen button.
        if options.mouseTrigger != .none {
            guard let mouseTap = makeTap(.mouse) else {
                stop()
                throw StartError.tapCreateFailed
            }
            slots[.mouse] = Slot(tap: mouseTap)
        }

        let messages = self.messages
        consumer = Task { [weak self] in
            for await message in messages {
                guard let self else { return }
                self.handle(message)
            }
        }
        monitor = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.monitorInterval)
                guard let self, !Task.isCancelled else { return }
                tick += 1
                self.monitorTick(runWatchdog: tick % Self.watchdogEveryTicks == 0)
            }
        }
        registerTriggerKey()
        refreshHealth()
        Log.hotkey.info("tap created, health \(self.health.statusText, privacy: .public)")
    }

    /// No tap, no thread and no key-state probe: macOS reports the one key's press and release.
    private func startWithoutTaps() throws {
        guard let shortcut, shortcut.worksWithoutAccessibility, let combo = ToneShortcut.carbon(shortcut) else {
            throw StartError.accessibilityMissing
        }
        guard heldShortcut == nil else { return }
        if thread != nil { stop() }
        let registered = keys.register(
            combo, action: { [weak self] in self?.hotKey(.keyDown, shortcut.keyCode, flags: shortcut.modifiers) },
            release: { [weak self] in self?.hotKey(.keyUp, shortcut.keyCode, flags: 0) })
        guard registered else { throw StartError.hotKeyRefused }
        heldShortcut = shortcut
        registerTriggerKey()
        secureInput = false
        if engine.isRecording { holdEscape(true) }
        refreshHealth()
        Log.hotkey.info("hot key held without Accessibility")
    }

    private func hotKey(_ kind: TapSample.Kind, _ keyCode: UInt16, flags: UInt64) {
        // A press while the key still counts as down means its release was lost, to a lock or sleep.
        if kind == .keyDown, keyCode == heldShortcut?.keyCode, mapper.hotkeyHeld {
            process(TapSample(kind: .keyUp, keyCode: keyCode, flags: 0, timestamp: now()))
        }
        process(TapSample(kind: kind, keyCode: keyCode, flags: flags, timestamp: now()))
        moveToTapsIfDue()
    }

    /// Esc is ours only while a take records. Registered bare and with the shortcut's modifiers, which are still down
    /// during a hold.
    private func holdEscape(_ on: Bool) {
        escapeKeys.unregisterAll()
        guard on, let heldShortcut, let combo = ToneShortcut.carbon(heldShortcut) else { return }
        // ⌘⌥Esc and ⌘⌥⇧Esc are Force Quit, which has to work during a take, above all if the app hangs.
        let forceQuit = combo.modifiers == cmdKey | optionKey || combo.modifiers == cmdKey | optionKey | shiftKey
        // A shortcut on Esc already holds its own combination.
        let own = heldShortcut.keyCode == TapPolicy.escapeKeyCode
        for modifiers in Set([0, forceQuit || own ? 0 : combo.modifiers]) {
            _ = escapeKeys.register(
                .init(keyCode: Int(TapPolicy.escapeKeyCode), modifiers: modifiers),
                action: { [weak self] in self?.escapePressed() }, release: nil)
        }
    }

    private func escapePressed() {
        // When the shortcut is on Esc, the mapper would read bare Esc as the shortcut's key and not as a cancel.
        if heldShortcut?.keyCode == TapPolicy.escapeKeyCode {
            let timestamp = now()
            let event = KeyEvent(key: .escape, modifiers: mapper.hotkeyHeld ? [.fn] : [])
            if let gesture = engine.process(event, now: Self.date(nanos: timestamp)) { dispatch(gesture, nanos: timestamp) }
            moveToTapsIfDue()
            return
        }
        // With the shortcut down the sample carries its modifiers, or it would read as a release and keep the take.
        hotKey(.keyDown, TapPolicy.escapeKeyCode, flags: mapper.hotkeyHeld ? heldShortcut?.modifiers ?? 0 : 0)
    }

    /// Moves between the taps and the held hot key as the Accessibility grant comes and goes.
    func accessibilityChanged(_ granted: Bool) {
        if granted {
            guard heldShortcut != nil else { return }
            tapsDue = true
            moveToTapsIfDue()
        } else {
            tapsDue = false
            guard thread != nil else { return }
            let locked = engine.isLocked
            let held = engine.isRecording && !locked
            stop()
            // The key's release can no longer be seen, so a held take ends here and keeps what was said.
            if held { eventSink.yield(.released(at: now())) }
            // A locked take is still recording whether or not a key can be held for it, so a later start finds its lock.
            if locked { adoptLockedRecording(startedAt: takeStart) }
            do { try startWithoutTaps() } catch {
                Log.hotkey.info("hotkey off without Accessibility: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func moveToTapsIfDue() {
        guard tapsDue, !engine.isRecording, !mapper.hotkeyHeld, !keyMapper.held else { return }
        stop()
        do { try start() } catch {
            Log.hotkey.error("taps not started: \(String(describing: error), privacy: .public)")
            do { try startWithoutTaps() } catch {
                Log.hotkey.error("hotkey off: \(String(describing: error), privacy: .public)")
                onStopped?()
                return
            }
            // Tried again at the next key event or take end.
            tapsDue = true
        }
    }

    func stop() {
        keys.unregisterAll()
        escapeKeys.unregisterAll()
        dropTriggerKey()
        heldShortcut = nil
        tapsDue = false
        consumer?.cancel()
        monitor?.cancel()
        consumer = nil
        monitor = nil
        for slot in slots.values {
            slot.retry?.cancel()
            slot.tap?.teardown()
        }
        slots = [:]
        // Input in the gap while the taps are down went unseen.
        shared.userInput.wrappingAdd(1, ordering: .relaxed)
        shared.inputTracked.store(false, ordering: .relaxed)
        thread?.stop()
        thread = nil
        messageSink.finish()
        shared.reset()
        engine = GestureEngine(configuration: options.configuration)
        mapper = HotkeyInputMapper(source: options.source)
        mouseMapper.reset()
        owner = nil
        lastPress = nil
        shortcutSpent = false
        health = .off
    }

    /// Moves the live taps to another hotkey source (the Fn remap toggled) without a relaunch. A recording in
    /// progress is cancelled, since the key that would end it is about to mean something else.
    func switchSource(_ source: HotkeySource) throws {
        guard source != options.source else { return }
        let wasRunning = isRunning
        // A take adopted while nothing listened (Start Dictation before the grant) has no key to lose, so it carries over.
        let adopted = !wasRunning && engine.isLocked
        let interrupted = !adopted && engine.isRecording
        stop()
        options.source = source
        mapper = HotkeyInputMapper(source: source)
        if adopted { adoptLockedRecording(startedAt: takeStart) }
        if interrupted { eventSink.yield(.cancelled(reason: .inputLost)) }
        if wasRunning { try start() }
    }

    /// True when the change cancelled a take.
    @discardableResult
    func switchRecordingMode(_ mode: RecordingMode, source: HotkeySource? = nil) throws -> Bool {
        let nextSource = source ?? options.source
        guard mode != options.configuration.recordingMode || nextSource != options.source else { return false }
        let previous = options
        let wasRunning = isRunning
        // As in `switchSource`: a take adopted while nothing listened carries over.
        let adopted = !wasRunning && engine.isLocked
        let interrupted = !adopted && engine.isRecording
        stop()
        options.source = nextSource
        options.configuration.recordingMode = mode
        engine = GestureEngine(configuration: options.configuration)
        mapper = HotkeyInputMapper(source: nextSource)
        if adopted { adoptLockedRecording(startedAt: takeStart) }
        if interrupted { eventSink.yield(.cancelled(reason: .inputLost)) }
        do {
            if wasRunning { try start() }
        } catch {
            stop()
            options = previous
            engine = GestureEngine(configuration: previous.configuration)
            mapper = HotkeyInputMapper(source: previous.source)
            throw error
        }
        return interrupted
    }

    /// Moves the live taps to another mouse button (or none) without a relaunch. A recording in progress is cancelled,
    /// since the button that would end it is about to mean something else. On failure the previous button stays.
    /// True when the change cancelled a take.
    @discardableResult
    func switchMouseTrigger(_ trigger: MouseTrigger) throws -> Bool {
        guard trigger != options.mouseTrigger else { return false }
        // The mouse button needs a tap, so without one only the choice is kept.
        guard heldShortcut == nil else {
            options.mouseTrigger = trigger
            return false
        }
        let previous = options.mouseTrigger
        let wasRunning = thread != nil
        // As in `switchSource`: a take adopted while nothing listened carries over.
        let adopted = !wasRunning && engine.isLocked
        let interrupted = !adopted && engine.isRecording
        stop()
        options.mouseTrigger = trigger
        engine = GestureEngine(configuration: options.configuration)
        if adopted { adoptLockedRecording(startedAt: takeStart) }
        if interrupted { eventSink.yield(.cancelled(reason: .inputLost)) }
        do {
            if wasRunning { try start() }
        } catch {
            stop()
            options.mouseTrigger = previous
            throw error
        }
        return interrupted
    }

    /// Changes the trigger key without touching a take. While the old key owns the take being recorded it stays until it
    /// lets go or the take ends, so what was said is kept.
    func switchTriggerKey(_ key: TriggerKey) {
        options.triggerKey = key
        applyTriggerKey()
    }

    private func applyTriggerKey() {
        guard options.triggerKey != registeredTriggerKey, !(holding == .triggerKey && engine.isRecording) else { return }
        registerTriggerKey()
        // A tap of the old key mustn't pair with one of the new key's into a hands-free lock.
        if lastPress == .triggerKey { engine.forgetLastTap() }
    }

    /// Carbon holds the key with or without Accessibility. A refusal or a clash leaves the shortcut working.
    private func registerTriggerKey() {
        releaseTriggerKey()
        dropTriggerKey()
        let key = options.triggerKey
        registeredTriggerKey = key
        guard isRunning, let code = key.keyCode else { return }
        // Carbon doesn't tell Fn+F13 from F13, since function keys carry the Fn flag on their own.
        if let shortcut, shortcut.keyCode == code, shortcut.modifiers & ~CGEventFlags.maskSecondaryFn.rawValue == 0 {
            triggerKeyState = .clash
            return
        }
        triggerRegistration += 1
        let registration = triggerRegistration
        let registered = triggerKeys.register(
            .init(keyCode: Int(code), modifiers: 0),
            action: { [weak self] in self?.carbonTriggerKey(down: true, registration: registration) },
            release: { [weak self] in self?.carbonTriggerKey(down: false, registration: registration) })
        if registered { shared.triggerKeyCode.store(Int(code), ordering: .relaxed) }
        triggerKeyState = registered ? .listening : .refused
    }

    /// A key let go of while still down would never report its release, and in toggle mode the latch it left would
    /// swallow the new key's first press. A take another source has pressed since is left alone.
    private func releaseTriggerKey() {
        let release = MouseSample(isDown: false, flags: 0, timestamp: now())
        guard let mapped = keyMapper.map(release, otherKeysHeld: { false }), lastPress == .triggerKey,
            let gesture = engine.process(mapped.keyEvent, now: Self.date(nanos: mapped.timestampNanos))
        else { return }
        dispatch(gesture, nanos: mapped.timestampNanos, from: .triggerKey)
    }

    private func dropTriggerKey() {
        triggerRegistration += 1
        triggerKeys.unregisterAll()
        shared.triggerKeyCode.store(-1, ordering: .relaxed)
        keyMapper.reset()
        registeredTriggerKey = .none
        triggerKeyState = .off
    }

    /// Carbon reports the key outside the taps' stream. With the taps up it joins that stream, so it can't overtake a tap
    /// event that happened first.
    private func carbonTriggerKey(down: Bool, registration: Int) {
        let timestamp = now()
        if thread != nil {
            messageSink.yield(.triggerKey(down: down, timestamp: timestamp, registration: registration))
        } else {
            triggerKey(down: down, timestamp: timestamp, registration: registration)
        }
    }

    private func triggerKey(down: Bool, timestamp: UInt64, registration: Int) {
        // Queued under a key that has since been changed or let go.
        guard registration == triggerRegistration else { return }
        let release = MouseSample(isDown: false, flags: 0, timestamp: timestamp)
        // A press while the key still counts as down means its release was lost, to a lock or sleep.
        if down, keyMapper.held { process(button: release, from: .triggerKey) }
        // That release may have moved to a newly chosen key, which makes this press the old one's.
        if registration == triggerRegistration { process(button: MouseSample(isDown: down, flags: 0, timestamp: timestamp), from: .triggerKey) }
        moveToTapsIfDue()
    }

    /// Whether a hands-free take is on.
    var holdsLockedTake: Bool { engine.isLocked }
    /// The locked take's press time, for whoever has to adopt it again after a restart.
    var lockedTakeStart: UInt64? { engine.isLocked ? takeStart : nil }

    /// Ends a locked recording that something other than the key stopped (the menu, the safety cap), so the next press starts fresh.
    /// `startedAt` names the take that ended, by its press time: only that take's lock is released. Nil ends whatever
    /// is locked.
    func releaseLock(startedAt: UInt64? = nil) {
        guard engine.isLocked, startedAt == nil || takeStart == startedAt else { return }
        engine.endLock()
        mapper.lockedRecording = false
        setRecording(false)
        moveToTapsIfDue()
    }

    /// The controller ended a take, or refused its press. A held hot key, the mouse button and the trigger key need
    /// telling: a release lost to a lock or sleep would leave the engine recording, Esc held, or the button still owning
    /// the hold. A newer take is left alone.
    func takeEnded(startedAt: UInt64) {
        let buttonTake = (mouseMapper.held || keyMapper.held) && takeStart == startedAt
        guard heldShortcut != nil || buttonTake else { return }
        if engine.isRecording {
            guard takeStart == startedAt else { return }
        }
        if engine.isRecording || buttonTake {
            // With the mappers cleared too, a release that still arrives does nothing.
            engine = GestureEngine(configuration: options.configuration)
            // With the taps up the shortcut's own state is still true, so it's kept.
            if heldShortcut != nil { mapper = HotkeyInputMapper(source: options.source) }
            mapper.lockedRecording = false
            mouseMapper.reset()
            keyMapper.reset()
            setRecording(false)
        }
        applyTriggerKey()
        moveToTapsIfDue()
    }

    /// A hands-free recording started from outside the keyboard (the URL scheme) joins the hotkey side as a lock: the key
    /// tap goes up so Esc cancels, and the hotkey stops it instead of reading as a too-short tap.
    /// A key already down when the start finished (the controller refused that press, the URL owns the session) is turned
    /// into the lock too, so its release is swallowed instead of reading as a too-short hold that discards the recording.
    /// `startedAt` is the adopted take's press time, so that only its end releases the lock.
    func adoptLockedRecording(startedAt: UInt64) {
        if !engine.isRecording {
            guard engine.beginExternalLock() else { return }
            takeSource = nil
        } else if !engine.isLocked {
            guard engine.lockFromChord() != nil else { return }
        }
        // A lock already on passes to the adopted take too, or that take's end wouldn't match it.
        takeStart = startedAt
        owner = nil
        mapper.lockedRecording = true
        setRecording(true)
    }

    /// How many real key presses and clicks the taps have seen, or nil when they can't vouch for it.
    var userInputGeneration: UInt64? { shared.userInputGeneration }

    private func makeTap(_ role: TapRole, countsInput: Bool = false) -> (any TapHandle)? {
        guard let thread else { return nil }
        return system.makeTap(role: role, context: tapContext(for: role), runLoop: thread.runLoop, countsInput: countsInput)
    }

    func tapContext(for role: TapRole) -> TapContext {
        let remapped = role == .keys && swallowedKey != nil
        return TapContext(
            role: role, sink: messageSink, swallowedKey: swallowedKey, shared: shared,
            emulator: remapped ? emulator : nil, tracksFnFlag: swallowedKey == nil, idleKeysReported: options.observesKeys,
            countsKeys: role == .flags && !keyTapStaysOn, shortcut: shortcut, mouseButton: options.mouseTrigger.buttonNumber
        )
    }

    // MARK: - Samples

    private func handle(_ message: TapMessage) {
        switch message {
        case let .sample(_, sample): process(sample)
        case let .mouse(sample): process(mouse: sample)
        case let .triggerKey(down, timestamp, registration):
            triggerKey(down: down, timestamp: timestamp, registration: registration)
        case let .disabled(role): noteDisabled(role)
        }
    }

    /// The chosen mouse button, mapped to an Fn-held chord so the keyboard trigger's rules apply unchanged.
    func process(mouse sample: MouseSample) {
        process(button: sample, from: .mouse)
    }

    /// The mouse button and the trigger key.
    private func process(button sample: MouseSample, from source: PressSource) {
        // Someone else's hold: this press does nothing, and its release then finds the button not held.
        if sample.isDown, let holding, holding != source { return }
        // A press that stops a hands-free take starts no dictation, so what else is held has no say in it.
        let stops = engine.isLocked
        let heard = stops ? MouseSample(isDown: sample.isDown, flags: 0, timestamp: sample.timestamp) : sample
        let probe = otherKeysHeldProbe
        let excluded = armedKeyCode.map { [$0] } ?? []
        // As for the shortcut: no key-state read without Accessibility.
        let asks = !stops && heldShortcut == nil
        let mapped =
            source == .mouse
            ? mouseMapper.map(heard, otherKeysHeld: { asks && probe(excluded) })
            : keyMapper.map(heard, otherKeysHeld: { asks && probe(excluded) })
        defer { if source == .triggerKey, !sample.isDown { applyTriggerKey() } }
        guard let mapped else { return }
        if sample.isDown {
            press(from: source, nanos: mapped.timestampNanos)
        } else if source != lastPress {
            // Another source has pressed since, so this release has nothing to end and would clear that take's latch.
            return
        }
        guard let gesture = engine.process(mapped.keyEvent, now: Self.date(nanos: mapped.timestampNanos)) else { return }
        dispatch(gesture, nanos: mapped.timestampNanos, from: source)
    }

    /// A press on its way to the engine.
    private func press(from source: PressSource, nanos: UInt64) {
        let switched = source != lastPress
        // A tap another source left mustn't pair with this one into a hands-free lock.
        if switched { engine.forgetLastTap() }
        lastPress = source
        owner = nil
        // Toggle mode waits for the release of the press that started a take. Another source never sends it, and it's
        // dropped when it does arrive, so this stands in for it.
        if engine.isLocked || (switched && !engine.isRecording) {
            _ = engine.process(KeyEvent(key: nil, modifiers: []), now: Self.date(nanos: nanos))
        }
        if source != .shortcut, mapper.hotkeyHeld { shortcutSpent = true }
    }

    func process(_ sample: TapSample) {
        // The trigger key's own events come through Carbon. Here they're neither the shortcut nor typing.
        if shared.isTriggerKey(sample, shortcut: shortcut, shortcutDown: mapper.hotkeyHeld) { return }
        sampleObserver?(sample)
        // Past the release there is no gesture for Esc to cancel, so it goes straight to the controller.
        if processing, !engine.isRecording, !mapper.hotkeyHeld, sample.kind == .keyDown, !sample.isAutorepeat,
            sample.keyCode == TapPolicy.escapeKeyCode, sample.userData != SyntheticEvents.stamp
        {
            eventSink.yield(.cancelled(reason: .escape))
            return
        }
        if !mapper.hotkeyTouched { shortcutSpent = false }
        if holding == .mouse || holding == .triggerKey {
            processDuringButtonHold(sample)
            return
        }
        if isLockChord(sample) {
            if let gesture = engine.lockFromChord() { dispatch(gesture, nanos: sample.timestamp) }
            return
        }
        var excluded: [UInt16] = []
        if let swallowedKey { excluded.append(swallowedKey) }
        if let shortcut { excluded.append(shortcut.keyCode) }
        if let armedKeyCode { excluded.append(armedKeyCode) }
        // Reading key state could raise an Input Monitoring prompt, so the held hot key asks nothing.
        let probe = otherKeysHeldProbe
        let asks = heldShortcut == nil
        let wasDown = mapper.hotkeyHeld
        guard let mapped = mapper.map(sample, otherKeysHeld: { asks && probe(excluded) }) else { return }
        // A spent shortcut only gets to let go, which clears a dirty chord, and to pass on Esc.
        if shortcutSpent, mapper.hotkeyHeld, sample.keyCode != TapPolicy.escapeKeyCode { return }
        if !wasDown, mapper.hotkeyHeld { press(from: .shortcut, nanos: mapped.timestampNanos) }
        if shortcut?.isCapsLock == true, sample.kind == .flagsChanged, sample.keyCode == 57 {
            if engine.isLocked {
                engine.endLock()
                dispatch(.released, nanos: sample.timestamp)
            } else if let gesture = engine.process(mapped.keyEvent, now: Self.date(nanos: mapped.timestampNanos)) {
                dispatch(gesture, nanos: sample.timestamp)
                if let lock = engine.lockFromChord() { dispatch(lock, nanos: sample.timestamp) }
                _ = engine.process(KeyEvent(key: nil, modifiers: []), now: Self.date(nanos: sample.timestamp))
            }
            return
        }
        guard let gesture = engine.process(mapped.keyEvent, now: Self.date(nanos: mapped.timestampNanos)) else { return }
        dispatch(gesture, nanos: mapped.timestampNanos)
    }

    /// While the mouse or trigger key holds a take the shortcut is only tracked, and typed keys follow these rules:
    /// Esc cancels, Space locks, another key early discards.
    private func processDuringButtonHold(_ sample: TapSample) {
        _ = mapper.map(sample, otherKeysHeld: { false })
        let shortcutDown = mapper.hotkeyHeld
        if shortcutDown { shortcutSpent = true }
        // Caps Lock counts as down until its next press, which would then be ignored too.
        if shortcut?.isCapsLock == true { mapper.resetCapsLockHold() }
        guard sample.kind == .keyDown, !sample.isAutorepeat, sample.userData != SyntheticEvents.stamp,
            engine.isRecording, !engine.isLocked
        else { return }
        // The shortcut's own key is a press of the shortcut, not typing.
        if shortcutDown, sample.keyCode == swallowedKey ?? shortcut?.keyCode { return }
        if sample.keyCode == FnCombos.spaceKeyCode, let gesture = engine.lockFromChord() {
            dispatch(gesture, nanos: sample.timestamp)
            return
        }
        // A key typed with the shortcut down is a combo of its own, such as Fn+Delete.
        if shortcutDown, sample.keyCode != TapPolicy.escapeKeyCode { return }
        let keyEvent = KeyEvent(key: Key(code: sample.keyCode), modifiers: [.fn])
        if let gesture = engine.process(keyEvent, now: Self.date(nanos: sample.timestamp)) { dispatch(gesture, nanos: sample.timestamp) }
    }

    /// Space while the hotkey is held and a recording is in progress: the hands-free toggle.
    private func isLockChord(_ sample: TapSample) -> Bool {
        sample.kind == .keyDown && !sample.isAutorepeat && sample.keyCode == FnCombos.spaceKeyCode
            && shortcut?.keyCode != FnCombos.spaceKeyCode
            && sample.userData != SyntheticEvents.stamp && mapper.hotkeyHeld && engine.isRecording && !engine.isLocked
    }

    private func dispatch(_ gesture: GestureEvent, nanos: UInt64, from source: PressSource = .shortcut) {
        defer { mapper.lockedRecording = engine.isLocked }
        switch gesture {
        case .pressed:
            takeStart = nanos
            takeSource = source
            owner = engine.isLocked ? nil : source
            setRecording(true)
            pressFromMouse = source == .mouse
            pressFromTriggerKey = source == .triggerKey
            eventSink.yield(.pressed(at: nanos))
            if engine.isLocked { eventSink.yield(.locked(at: nanos, trigger: .toggle)) }
        case let .locked(trigger):
            owner = nil
            eventSink.yield(.locked(at: takeStart, trigger: trigger))
            refreshHealth()
        case .released:
            setRecording(false)
            eventSink.yield(.released(at: nanos))
        case let .cancelled(reason):
            setRecording(false)
            eventSink.yield(.cancelled(reason: reason))
        case let .discarded(reason):
            setRecording(false)
            eventSink.yield(.discarded(reason: reason))
        }
    }

    private func setRecording(_ recording: Bool) {
        if !recording, shortcut?.isCapsLock == true {
            mapper.resetCapsLockHold()
            // A reset forgets the last tap, so after a button's or trigger key's take its double-tap could never lock.
            if takeSource == .shortcut { engine = GestureEngine(configuration: options.configuration) }
            shared.hotkeyHeld.store(false, ordering: .relaxed)
            shared.shortcutMatcher.withLock { $0 = ShortcutMatcher() }
        }
        if recording {
            if slots[.keys]?.tap == nil, let keyTap = makeTap(.keys) {
                slots[.keys] = Slot(tap: keyTap)
            }
            shared.recording.store(true, ordering: .relaxed)
        } else {
            // Cleared with or without a key tap: a take can end while the listener is stopped.
            shared.recording.store(false, ordering: .relaxed)
            // A take still processing keeps the tap up so Esc can reach it.
            if !keyTapStaysOn, !processing, let slot = slots[.keys] {
                slot.retry?.cancel()
                slot.tap?.teardown()
                slots[.keys] = nil
            }
        }
        if heldShortcut != nil { holdEscape(recording) }
        refreshHealth()
    }

    /// Takes are waiting on the engine after the key came up. While true the key tap stays installed, listen-only for
    /// Esc, and an Esc press cancels them. Esc is never swallowed here: it still reaches the app in front.
    func setProcessing(_ on: Bool) {
        guard on != processing else { return }
        processing = on
        shared.processing.store(on, ordering: .relaxed)
        if on {
            if thread != nil, slots[.keys]?.tap == nil, let keyTap = makeTap(.keys) {
                slots[.keys] = Slot(tap: keyTap)
            }
        } else if !engine.isRecording, !keyTapStaysOn, let slot = slots[.keys] {
            slot.retry?.cancel()
            slot.tap?.teardown()
            slots[.keys] = nil
        }
    }

    /// Only differences between these dates matter to the gesture engine; `nanos` is a `CGEvent.timestamp`.
    /// Diagnostics (`--tap-cycle-selftest`): installs the active key tap the way a press does, then tears it down
    /// the way a release does, without any key event. Returns whether the tap came up.
    func cycleKeyTapForSelfTest() -> Bool {
        setRecording(true)
        let installed = slots[.keys]?.tap != nil
        setRecording(false)
        return installed
    }

    nonisolated static func date(nanos: UInt64) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(nanos) / 1_000_000_000)
    }

    // MARK: - Recovery

    private func noteDisabled(_ role: TapRole) {
        guard slots[role]?.tap != nil, slots[role]?.retry == nil else { return }
        let delay = slots[role]!.recovery.disabled(at: Date())
        if delay == 0 {
            reenable(role, reason: "disabled")
        } else {
            scheduleRetry(role, after: delay)
        }
    }

    private func reenable(_ role: TapRole, reason: String) {
        slots[role]?.retry = nil
        guard let tap = slots[role]?.tap else { return }
        tap.enable()
        guard tap.isEnabled else {
            scheduleRetry(role, after: slots[role]!.recovery.enableFailed())
            return
        }
        slots[role]!.recovery.enabled(at: Date())
        Log.hotkey.info("\(String(describing: role), privacy: .public) tap re-enabled (\(reason, privacy: .public))")
        refreshHealth()
        if role == .mouse { resyncMouse() }
        resync()
    }

    private func scheduleRetry(_ role: TapRole, after delay: TimeInterval) {
        Log.hotkey.warning("\(String(describing: role), privacy: .public) tap disabled, retrying in \(delay, format: .fixed(precision: 0), privacy: .public) s")
        slots[role]?.retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.reenable(role, reason: "retry")
        }
        refreshHealth()
    }

    /// No way to ask whether an extra button is still down (CGMouseButton only names three), so a held button
    /// is treated as released: a recording ending early beats one that never ends.
    private func resyncMouse() {
        guard mouseHeld else { return }
        Log.hotkey.info("resyncing a missed mouse release")
        process(mouse: MouseSample(isDown: false, flags: 0, timestamp: HostClock.now()))
    }

    /// While a tap was off the hotkey may have been released unseen. Only a missed release is acted on:
    /// a press missed meanwhile doesn't start a recording halfway through.
    private func resync() {
        let flags = system.currentFlags
        var destinationDown = false
        if case let .remapped(code) = options.source {
            destinationDown = system.isKeyDown(code)
        }
        if let shortcut { destinationDown = system.isKeyDown(shortcut.keyCode) }
        guard
            let sample = Self.resyncSample(
                source: options.source,
                hotkeyHeld: mapper.hotkeyHeld,
                currentFlags: flags,
                destinationKeyDown: destinationDown,
                timestampNanos: HostClock.now()
            )
        else { return }
        shared.hotkeyHeld.store(false, ordering: .relaxed)
        if let shortcut { shared.shortcutMatcher.withLock { _ = $0.update(sample, shortcut: shortcut) } }
        Log.hotkey.info("resyncing a missed hotkey release")
        process(sample)
    }

    nonisolated static func resyncSample(source: HotkeySource, hotkeyHeld: Bool, currentFlags: UInt64, destinationKeyDown: Bool, timestampNanos: UInt64) -> TapSample? {
        guard hotkeyHeld else { return nil }
        switch source {
        case .fnFlag:
            guard currentFlags & CGEventFlags.maskSecondaryFn.rawValue == 0 else { return nil }
            return TapSample(kind: .flagsChanged, keyCode: ModifierState.fnKeyCode, flags: currentFlags, timestamp: timestampNanos)
        case let .remapped(code):
            guard !destinationKeyDown else { return nil }
            return TapSample(kind: .keyUp, keyCode: code, flags: currentFlags, timestamp: timestampNanos)
        case let .shortcut(shortcut):
            guard !shortcut.isCapsLock else { return nil }
            guard !destinationKeyDown || currentFlags & shortcut.requiredFlags != shortcut.requiredFlags else { return nil }
            return TapSample(
                kind: shortcut.isModifier ? .flagsChanged : .keyUp, keyCode: shortcut.keyCode,
                flags: currentFlags & ~DictationShortcut.modifierFlag(for: shortcut.keyCode), timestamp: timestampNanos)
        }
    }

    // MARK: - Health

    func monitorTick(runWatchdog: Bool) {
        // Reading the grant never prompts.
        if !system.isProcessTrusted {
            onAccessibilityLost?()
            return
        }
        if runWatchdog {
            for (role, slot) in slots where slot.retry == nil {
                if let tap = slot.tap, !tap.isEnabled { noteDisabled(role) }
            }
            onWatchdog?()
        }
        if !engine.isRecording { secureInput = system.isSecureInputEnabled }
        refreshHealth()
    }

    private func refreshHealth() {
        health = HotkeyHealth.resolve(
            tapPresent: slots[.flags]?.tap != nil || heldShortcut != nil,
            recovering: slots.values.contains { $0.retry != nil },
            secureInput: secureInput,
            recording: engine.isRecording
        )
    }

    // MARK: - Held keys

    /// True when a non-modifier key is down, so a press made while typing is refused.
    nonisolated static func liveKeysHeld(excluding: [UInt16]) -> Bool {
        typingKeysHeld(excluding: excluding) { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) }
    }

    nonisolated static func typingKeysHeld(excluding: [UInt16], isDown: (UInt16) -> Bool) -> Bool {
        (0..<128).contains { code in
            let code = UInt16(code)
            // Power is a system control, and its state can remain down after the button is released.
            return code != 0x7F && !ModifierState.isModifierKeyCode(code)
                && !excluding.contains(code)
                && isDown(code)
        }
    }
}
