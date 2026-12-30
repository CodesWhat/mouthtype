import AVFoundation
import Foundation
import MouthtypeCore
import Observation

@MainActor @Observable final class SetupModel {
    let diagnostics: SettingsDiagnostics
    let engine: EngineHost
    let microphone: MicrophonePreparation
    private let cleanup: (any CleanupModelListing)?
    var captureReady: Bool { microphone.isUsable }
    var capturePreparing: Bool { microphone.isPreparing }
    var captureError: String? { microphone.error }
    private let defaults: UserDefaults
    var instructions: String { diagnostics.copyOnly ? copyInstructions : pasteInstructions }
    private var pasteInstructions = ""
    private var copyInstructions = ""
    /// The optional test take. Nil where setup has no capture to record with.
    let testTake: SetupTestTake?
    /// The live level on the microphone check. Nil where setup has no capture to listen with.
    let micCheck: SetupMicCheck?
    /// The result of the test take the user continued from. Nil after a skipped or silent take, so its step isn't shown.
    private(set) var speed: SetupSpeed?
    @ObservationIgnored var announcer: any Announcer
    /// Where the user has got to. The step on screen is this or an unmet requirement before it.
    private(set) var cursor = SetupStep.welcome
    private(set) var windowIsKey = false
    private(set) var screenAway = false
    private var pressedShortcut: String?
    /// A permission step that is showing unmet, so it moves on by itself when the permission arrives.
    @ObservationIgnored private var waitingFor: SetupStep?
    @ObservationIgnored private var swallowingShortcut = false
    @ObservationIgnored private var announcedStep: SetupStep?
    @ObservationIgnored private var announcedResult: String?
    private(set) var boostStatus = VocabularyBoostStatusCenter.current
    private let onBoostSavedWordsChanged: @MainActor (Bool) -> Void
    private let namesModelCached: () -> Bool

    init(
        diagnostics: SettingsDiagnostics, engine: EngineHost, microphone: MicrophonePreparation = MicrophonePreparation(),
        cleanup: (any CleanupModelListing)? = nil, testTake: SetupTestTake? = nil, micCheck: SetupMicCheck? = nil,
        announcer: any Announcer = SystemAnnouncer(), defaults: UserDefaults = .standard,
        onBoostSavedWordsChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        namesModelCached: @escaping () -> Bool = { VocabularyBoostModel.isCached }
    ) {
        self.namesModelCached = namesModelCached
        self.onBoostSavedWordsChanged = onBoostSavedWordsChanged
        self.testTake = testTake
        self.micCheck = micCheck
        self.announcer = announcer
        self.cleanup = cleanup
        self.diagnostics = diagnostics
        self.engine = engine
        self.microphone = microphone
        self.defaults = defaults
        refreshInstructions()
        NotificationCenter.default.addObserver(forName: .vocabularyBoostStatusChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.boostStatus = VocabularyBoostStatusCenter.current }
        }
    }

    /// A check or take that failed to start stays on its own step, where it says why.
    private var failureHoldsStep: Bool {
        switch cursor {
        // Running covers a retry, or a restart after the input changed, that hasn't answered yet.
        case .microphoneCheck: return micCheck?.error != nil || micCheck?.isRunning == true
        // Busy covers an input change mid-take, before the take has said so.
        case .testTake:
            guard testTake?.owner == .setup else { return false }
            if case .failed? = testTake?.state { return true }
            return testTake?.isBusy == true
        default: return false
        }
    }

    var step: SetupStep {
        guard let unmet = readiness.firstUnmet else { return cursor }
        return min(cursor, unmet)
    }

    /// Starts over, on Welcome or at the first requirement that isn't met.
    func open(welcome: Bool) {
        pressedShortcut = nil
        swallowingShortcut = false
        waitingFor = nil
        announcedStep = nil
        announcedResult = nil
        speed = nil
        micCheck?.reset()
        if testTake?.owner == .setup { testTake?.reset() }
        cursor = welcome ? .welcome : readiness.firstUnmet ?? .done
        settle()
    }

    private func neighbour(of step: SetupStep, by offset: Int) -> SetupStep? {
        let steps = SetupStep.allCases.filter { ($0 != .testTake || testTake != nil) && ($0 != .speed || speed != nil) }
        guard let index = steps.firstIndex(of: step), steps.indices.contains(index + offset) else { return nil }
        return steps[index + offset]
    }

    var canContinue: Bool {
        switch step {
        case .microphoneCheck: captureReady
        case .shortcut: readiness.isMet(.shortcut) && shortcutPressed
        case .testTake: !(testTake?.owner == .setup && testTake?.isBusy == true)
        case .done: false
        default: readiness.isMet(step)
        }
    }

    func advance() {
        let shown = step
        guard canContinue else { return }
        if shown == .testTake {
            speed = measuredTestTake
            if testTake?.owner == .setup { testTake?.reset() }
        }
        guard let next = neighbour(of: shown, by: 1) else { return }
        cursor = next
        settle()
    }

    /// Goes back one step. Nothing granted, downloaded or set is undone.
    func back() {
        guard let previous = neighbour(of: step, by: -1) else { return }
        cursor = previous
        settle()
    }

    private var measuredTestTake: SetupSpeed? {
        guard testTakeSucceeded, case let .finished(outcome)? = testTake?.state else { return nil }
        let savedTypingWPM = TypingBaselinePreference.saved(defaults)
        return SetupSpeed(
            transcript: outcome.transcript, speechMs: outcome.speechMs, typingWPM: savedTypingWPM ?? StatsEngine.defaultTypingWPM,
            typingIsMeasured: savedTypingWPM != nil)
    }

    /// Goes to the test take again, from its result or from Done.
    func revisitTestTake() {
        guard step == .done || step == .speed, testTake != nil else { return }
        speed = nil
        cursor = .testTake
        settle()
    }

    /// Saves the choice to go on without the grant and leaves the Accessibility step.
    func continueWithoutAccessibility() {
        guard step == .accessibility, let next = neighbour(of: .accessibility, by: 1) else { return }
        diagnostics.goOnWithoutAccessibility()
        // The grant can be lost further on, which brings this step back without moving the cursor.
        cursor = max(cursor, next)
        settle()
    }

    /// How the sentence under Welcome's picture ends, after the key.
    var welcomeEnding: String {
        switch (holdsToTalk, diagnostics.copyOnly) {
        case (true, false): "and speak. Release to paste."
        case (false, false): "to start and speak. Press it again to paste."
        case (true, true): "and speak. Release, then press ⌘V to paste."
        case (false, true): "to start and speak. Press again, then ⌘V to paste."
        }
    }

    /// Copy only, on a shortcut that can't work: macOS can't report the key without the grant, or it refused the hot key.
    var needsAnotherShortcut: Bool {
        diagnostics.copyOnly && (diagnostics.shortcut?.worksWithoutAccessibility != true || diagnostics.hotkeyHealth == .off)
    }

    /// Whether what a step waits for has really arrived. Going on without Accessibility doesn't count as it arriving.
    private func arrived(_ step: SetupStep) -> Bool {
        step == .accessibility ? diagnostics.accessibilityGranted : readiness.isMet(step)
    }

    /// Runs after anything that can change the step: moves on from a permission that arrived, starts or stops the live
    /// checks and tells VoiceOver what changed.
    func settle() {
        if let waiting = waitingFor, cursor == waiting, arrived(waiting), let next = neighbour(of: waiting, by: 1) {
            cursor = next
        }
        let shown = step
        let permission = shown == .microphone || shown == .accessibility
        waitingFor = permission && shown == cursor && !arrived(shown) ? shown : nil
        syncLiveChecks()
        announce()
    }

    func windowKeyChanged(_ isKey: Bool) {
        windowIsKey = isKey
        settle()
    }

    func screenChanged(away: Bool) {
        guard away != screenAway else { return }
        screenAway = away
        settle()
    }

    func retryMicCheck() {
        announcedResult = nil
        micCheck?.retry()
        settle()
    }

    /// A new take's result is read even when it matches the last one.
    func startTestTake() {
        announcedResult = nil
        testTake?.start(owner: .setup)
    }

    func resetTestTake() {
        announcedResult = nil
        testTake?.reset()
    }

    func windowClosed() {
        windowIsKey = false
        micCheck?.reset()
        if let testTake { Task { await testTake.cancel(owner: .setup) } }
    }

    private func syncLiveChecks() {
        if let micCheck {
            if step != .microphoneCheck {
                micCheck.reset()
            } else if !windowIsKey || screenAway {
                micCheck.stop()
            } else if micCheck.error == nil {
                micCheck.start()
            }
        }
        if let testTake, testTake.owner == .setup, testTake.isBusy, step != .testTake {
            Task { await testTake.cancel(owner: .setup) }
        }
    }

    private func announce() {
        guard windowIsKey else { return }
        let shown = step
        if shown != announcedStep {
            announcedStep = shown
            announcedResult = resultLine
            // The speed step is its result, so it is read whole on arrival.
            let heading = shown == .speed ? speed?.spoken ?? title : title
            announcer.announce("\(shown.group), step \(shown.rawValue + 1) of \(SetupStep.allCases.count). \(heading)")
        } else if let result = resultLine, result != announcedResult {
            announcedResult = result
            announcer.announce(result)
        }
    }

    /// What the live check on this step has found, once it has found something.
    var resultLine: String? {
        switch step {
        case .microphone: readiness.isMet(.microphone) ? "Microphone allowed." : captureError
        case .accessibility: diagnostics.accessibilityGranted ? "Accessibility is on." : nil
        case .microphoneCheck: micCheck?.error ?? (micCheck?.heard == true ? "The bars are moving." : nil)
        case .speech:
            if readiness.isMet(.speech) { "The speech model is ready." } else if case .failed = engine.downloadStatus { engine.statusText } else { nil }
        case .shortcut: readiness.isMet(.shortcut) && shortcutPressed ? question : nil
        case .testTake: testTakeResult
        case .speed: speed?.spoken
        default: nil
        }
    }

    private var testTakeResult: String? {
        guard let testTake, testTake.owner == .setup else { return nil }
        switch testTake.state {
        case let .finished(outcome): return outcome.heardSpeech ? "Heard: \(outcome.transcript)" : "Nothing was heard."
        case let .failed(message): return message
        default: return nil
        }
    }

    var testTakeSucceeded: Bool {
        guard let testTake, testTake.owner == .setup, case let .finished(outcome) = testTake.state else { return false }
        return outcome.heardSpeech
    }

    var shortcutName: String { diagnostics.shortcut?.displayName ?? "Fn" }
    var shortcutPressed: Bool { pressedShortcut == shortcutName }
    var holdsToTalk: Bool { RecordingModePreference.current(defaults) == .hold && diagnostics.shortcut?.isCapsLock != true }

    /// Takes the user's shortcut while the shortcut check is showing, so the press starts no take. True when the event is
    /// taken. A press taken keeps its release even if the step has changed by then. A press of the mouse trigger is taken
    /// too, but says nothing about the shortcut.
    func interceptShortcut(_ event: HotkeyEvent, recording: Bool, fromMouse: Bool = false) -> Bool {
        switch event {
        case .pressed:
            swallowingShortcut = windowIsKey && step == .shortcut && !recording
            guard swallowingShortcut else { return false }
            guard !fromMouse else { return true }
            pressedShortcut = shortcutName
            settle()
            return true
        case .locked:
            defer { swallowingShortcut = false }
            return swallowingShortcut
        case .released, .cancelled, .discarded:
            defer { swallowingShortcut = false }
            return swallowingShortcut
        }
    }

    var title: String {
        switch step {
        case .welcome: "Talk instead of typing"
        case .microphone: "Let’s hear you"
        case .accessibility: "Put your words to work"
        case .microphoneCheck: "Say something"
        case .speech: "Keep recognition on your Mac"
        case .shortcut: "Check your shortcut"
        case .testTake: "Your first take"
        case .speed: speed?.title ?? "That works"
        case .models: "Choose your models"
        case .done: "You’re ready to talk"
        }
    }

    var detail: String {
        switch step {
        case .welcome: "Speech is transcribed on this Mac."
        case .microphone: "Audio stays on this Mac."
        case .accessibility:
            diagnostics.accessibilityGranted
                ? "Accessibility lets your shortcut work and puts text into your chosen app."
                : "Accessibility pastes your words for you and lets you use the Fn key."
        case .microphoneCheck: micCheck?.error == nil ? "Listening. Nothing is pasted or saved." : "Nothing is pasted or saved."
        case .speech: "Downloaded once. Recognition runs on your Mac."
        case .shortcut:
            readiness.isMet(.shortcut)
                ? "Mouthtype is listening for \(diagnostics.shortcut == nil ? "the Fn (Globe) key" : shortcutName)."
                : "Mouthtype can’t use \(shortcutName) yet."
        case .testTake: "Nothing is pasted or saved."
        case .speed: speed?.detail ?? ""
        case .models: "Only speech is required. Fast and Thorough use Basic until ready."
        case .done: "Change your shortcut or recording behavior in Settings."
        }
    }

    /// The heading inside the card.
    var question: String {
        switch step {
        case .welcome: ""
        case .microphone: readiness.isMet(.microphone) ? "Your microphone is ready" : "Can Mouthtype use your microphone?"
        case .accessibility: diagnostics.accessibilityGranted ? "Accessibility is on" : "Turn Mouthtype on in System Settings"
        case .microphoneCheck: micCheck?.error == nil ? "Do the bars move when you talk?" : "The microphone check isn’t running"
        case .speech:
            switch engine.downloadStatus {
            case .failed: "The speech model didn’t load"
            case .downloading: "Downloading the speech model"
            case .done: "The speech model is ready"
            case .preparing, .available: readiness.isMet(.speech) ? "The speech model is ready" : "Preparing the speech model"
            }
        case .shortcut:
            if needsAnotherShortcut {
                "Pick another shortcut"
            } else {
                readiness.isMet(.shortcut) && shortcutPressed ? "Your shortcut works" : "Press \(shortcutName) to check it"
            }
        case .testTake: testTakeQuestion
        case .speed: if case .faster = speed?.verdict { "How fast you spoke" } else { "Is this what you said?" }
        case .models: "Want cleanup models too?"
        case .done: "Try it in any app"
        }
    }

    private var testTakeQuestion: String {
        guard let testTake, testTake.owner == .setup else { return "Want to try a test take?" }
        switch testTake.state {
        case .idle: return "Want to try a test take?"
        case .recording: return "Say a few words"
        case .transcribing: return "Transcribing"
        case let .finished(outcome): return outcome.heardSpeech ? "Is this what you said?" : "Nothing was heard"
        case .failed: return "The test take didn’t work"
        }
    }

    /// Does what turning on Boost saved words and Names on screen in Settings > Advanced does: the same two settings, and the
    /// same change callback, which hands the engine the bias and so starts the model download.
    func turnOnNames() {
        VocabularyBoostSetting.set(true, in: defaults)
        ContextNamesSetting.set(true, in: defaults)
        boostStatus = VocabularyBoostStatusCenter.current
        onBoostSavedWordsChanged(true)
    }

    /// Fast and Thorough, with their download state. Empty when the app gave setup no cleanup models.
    var cleanupModels: [CleanupModelStatus] { cleanup?.cleanupModels() ?? [] }

    func downloadCleanupModel(_ level: CleanupLevel) { cleanup?.downloadCleanupModel(level) }
    func cancelCleanupDownload(_ level: CleanupLevel) { cleanup?.cancelCleanupDownload(level) }

    var readiness: SetupReadiness {
        SetupReadiness(
            microphone: diagnostics.microphoneStatus, accessibility: diagnostics.accessibilityGranted,
            input: diagnostics.hotkeyHealth, speech: engine.state,
            captureReady: captureReady || failureHoldsStep,
            globeConflict: diagnostics.canRemapFn && !diagnostics.remapChecked && diagnostics.globe?.hasConflict == true,
            copyOnly: diagnostics.copyOnly)
    }

    var inputDetail: String {
        if diagnostics.hotkeyHealth == .secureInputOn { return "Leave the password or other secure field to use dictation." }
        if needsAnotherShortcut {
            // A key that works without the grant and still isn't listening was refused.
            return diagnostics.shortcut?.worksWithoutAccessibility == true
                ? "\(shortcutName) is taken. Pick a different one."
                : HelpMenuSection.needsAccessibility(shortcutName)
        }
        if readiness.globeConflict { return "Fn also opens a system action. Choose Fn remapping or another shortcut with Change shortcut." }
        return diagnostics.inputDescription
    }

    func refreshInstructions() {
        pasteInstructions = dictatingInstructions(copyOnly: false)
        copyInstructions = dictatingInstructions(copyOnly: true)
    }

    private func dictatingInstructions(copyOnly: Bool) -> String {
        HelpMenuSection.instructions(
            for: ShortcutSettings.load(defaults), mode: RecordingModePreference.current(defaults), copyOnly: copyOnly
        )
        .components(separatedBy: "\n\n").dropFirst().first
            ?? "Click a text field in another app, then use your dictation shortcut."
    }

    /// Every model Setup knows about, in page order: the required speech model, then the optional cleanup and names models.
    var modelEntries: [SetupModelEntry] {
        var entries = [speechEntry]
        entries += cleanupModels.map { SetupModelEntry(cleanup: $0) }
        if supportsNamesModel { entries.append(namesEntry) }
        return entries
    }

    var activeModelDownloads: [SetupModelEntry] {
        modelEntries.filter { entry in
            guard entry.id != .speech else { return false }
            switch entry.state {
            case .downloading, .preparing: return true
            default: return false
            }
        }
    }

    /// The Names model boosts the Parakeet engines. Whisper has no use for it, so its Download would do nothing.
    var supportsNamesModel: Bool { !engine.engineID.hasPrefix("whisper") }

    private var speechEntry: SetupModelEntry {
        let state: SetupModelState
        if case .ready = engine.state {
            state = .ready
        } else {
            switch engine.downloadStatus {
            case .failed: state = .failed(engine.statusText)
            case let .downloading(progress): state = .downloading(fraction: progress.fraction, caption: ModelDownloadFormat.caption(progress))
            case .done: state = .ready
            case .preparing, .available: state = .preparing
            }
        }
        let whisper = engine.engineID == WhisperEngine.turboID
        return SetupModelEntry(
            id: .speech, title: "Speech model", size: whisper ? "About 1.6 GB" : "About 480 MB",
            detail: whisper ? "Required. Uses Whisper Turbo." : "Required.", state: state)
    }

    private var namesEntry: SetupModelEntry {
        let state: SetupModelState
        if !VocabularyBoostSetting.isEnabled(defaults) {
            state = .available
        } else {
            switch boostStatus {
            case .ready: state = .ready
            case let .downloading(fraction): state = .downloading(fraction: fraction ?? 0, caption: boostStatus.text)
            case .off: state = namesModelCached() ? .ready : .available
            case .preparing: state = .preparing
            case let .failed(message): state = .failed(message)
            }
        }
        return SetupModelEntry(
            id: .names, title: "Names model", size: "About 100 MB", detail: "Spells saved and on-screen names.", state: state)
    }
}

/// One row on the Models page: what it is, its size, why you'd want it, and where it stands.
struct SetupModelEntry: Identifiable, Equatable {
    enum Kind: Hashable { case speech, cleanup(CleanupLevel), names }
    var id: Kind
    var title: String
    var size: String
    var detail: String
    var state: SetupModelState
    var selected = false

    init(id: Kind, title: String, size: String, detail: String, state: SetupModelState, selected: Bool = false) {
        self.id = id
        self.title = title
        self.size = size
        self.detail = detail
        self.state = state
        self.selected = selected
    }

    init(cleanup model: CleanupModelStatus) {
        let state: SetupModelState
        switch model.status {
        case .available: state = .available
        case let .downloading(progress): state = .downloading(fraction: progress.fraction, caption: ModelDownloadFormat.caption(progress))
        case .preparing: state = .preparing
        case .done: state = .ready
        case let .failed(message): state = .failed(message)
        }
        self.init(
            id: .cleanup(model.level), title: "\(model.level.title) cleanup",
            size: ModelDownloadFormat.size(Int64(model.sizeMB) * 1_000_000),
            detail: model.level == .light ? "Faster cleanup with light edits." : "Fuller edits that follow your style.",
            state: state, selected: model.selected)
    }
}

enum SetupModelState: Equatable {
    case ready, available, preparing
    case downloading(fraction: Double, caption: String)
    case failed(String)
}
