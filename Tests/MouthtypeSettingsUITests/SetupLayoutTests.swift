import AppKit
import AVFoundation
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// Every step and state, at the window's size and its minimum, in both themes: nothing may need scrolling to reach a
/// button, and no state here scrolls, the models card included.
@MainActor @Suite(.serialized) struct SetupLayoutTests {
    private func descendants(of view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap { descendants(of: $0) } }

    @MainActor private final class CardFrame { var rect: CGRect? }

    private func check(_ model: SetupModel, _ label: String, scrolls: Bool = false) async throws {
        for size in [SetupWindow.contentSize, SetupWindow.minimumSize] {
            for dark in [false, true] {
                let card = CardFrame()
                let view = SetupView(model: model, actions: SetupActions(), onCardFrame: { card.rect = $0 })
                let (host, window) = SettingsRender.host(view, dark: dark, size: size)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let name = "setup-\(label)-\(Int(size.width))-\(dark ? "dark" : "light")"
                try SettingsRender.save(bitmap, name: name)
                #expect(!window.isVisible)
                let scrollViews = descendants(of: host).filter { $0 is NSScrollView }
                if !scrolls { #expect(scrollViews.isEmpty, "\(name) has to scroll") }
                guard model.step != .welcome else { continue }
                #expect(await awaitCondition { card.rect != nil }, "\(name) reported no card")
                let rect = try #require(card.rect)
                #expect(
                    rect.minY >= SetupView.headerHeight && rect.maxY <= size.height - 15 && rect.minX >= 0 && rect.maxX <= size.width,
                    "\(name) card \(rect) doesn't fit")
            }
        }
    }

    /// Whether Return, which presses the primary button, opens the shortcut settings.
    private func returnChangesTheShortcut(_ model: SetupModel) async throws -> Bool {
        var changed = false
        var actions = SetupActions()
        actions.inputSettings = { changed = true }
        let (_, window) = SettingsRender.host(SetupView(model: model, actions: actions), dark: false, size: SetupWindow.minimumSize)
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        _ = window.performKeyEquivalent(with: event)
        let pressed = await awaitCondition(timeout: .seconds(2)) { changed }
        #expect(!window.isVisible)
        return pressed
    }

    @Test func theWindowIsTheMainWindowsSize() {
        #expect(SetupWindow.contentSize == NSSize(width: 1_350, height: 850))
        #expect(SetupWindow.minimumSize == NSSize(width: 900, height: 620))
    }

    @Test func everyStepAndStateFits() async throws {
        FontRegistry.registerBundledFonts()
        let defaults = TestDefaults.make("SetupLayout")
        let diagnostics = SettingsDiagnostics()
        let engine = EngineHost(makeEngine: { _ in LayoutEngine() })
        let listing = LayoutListing(models: [
            CleanupModelStatus(level: .light, name: "S1-mini by Superwhisper", sizeMB: 1447, status: .available, selected: true),
            CleanupModelStatus(level: .medium, name: "Gemma 4 E4B", sizeMB: 5150, status: .available, selected: false),
        ])
        let take = SetupTestTake(capture: LayoutCapture(), engine: LayoutTakeEngine(), readLevel: { -20 }, language: { .english })
        let capture = LayoutCapture()
        let micCheck = SetupMicCheck(
            capture: capture, readLevel: { -20 }, inputLine: { "Using System Default (MacBook Pro Microphone)." },
            sleep: { _ in try await Task.sleep(for: .milliseconds(5)) })
        let model = SetupModel(
            diagnostics: diagnostics, engine: engine, cleanup: listing, testTake: take, micCheck: micCheck, defaults: defaults)

        model.open(welcome: true)
        try await check(model, "welcome")
        model.advance()
        try await check(model, "microphone-ask")
        diagnostics.microphoneStatus = .denied
        try await check(model, "microphone-denied")
        diagnostics.microphoneStatus = .restricted
        try await check(model, "microphone-restricted")
        diagnostics.microphoneStatus = .authorized
        try await check(model, "microphone-prepare")
        _ = try? await model.microphone.prepare { throw CaptureError.selectedMicrophoneUnavailable }
        try await check(model, "microphone-failed")
        _ = try await model.microphone.prepare { true }
        // Each permission moves on by itself when it arrives, so its met state is reached with Back.
        model.settle()
        #expect(model.step == .accessibility)
        model.back()
        try await check(model, "microphone-allowed")
        model.advance()
        try await check(model, "accessibility")
        diagnostics.accessibilityGranted = true
        model.settle()
        #expect(model.step == .microphoneCheck)
        model.back()
        try await check(model, "accessibility-on")
        model.advance()
        try await check(model, "microphone-check")
        model.windowKeyChanged(true)
        #expect(await awaitCondition { micCheck.level > 0 })
        try await check(model, "microphone-check-live")
        capture.failure = CaptureError.busy(.dictation)
        capture.onInterrupted?()
        #expect(await awaitCondition { micCheck.error != nil })
        try await check(model, "microphone-check-error")
        model.windowKeyChanged(false)
        model.advance()
        try await check(model, "speech-preparing")
        await engine.load()
        try await check(model, "speech-ready")
        model.advance()
        diagnostics.hotkeyHealth = .secureInputOn
        try await check(model, "shortcut-secure-input")
        diagnostics.hotkeyHealth = .listening
        diagnostics.globe = GlobeKeyCheck(action: .showEmoji, fnKeyPresent: true)
        try await check(model, "shortcut-conflict")
        diagnostics.globe = nil
        try await check(model, "shortcut-waiting")
        model.windowKeyChanged(true)
        _ = model.interceptShortcut(.pressed(at: 0), recording: false)
        model.windowKeyChanged(false)
        try await check(model, "shortcut-pressed")
        model.advance()
        try await check(model, "test-take-idle")
        model.advance()
        try await check(model, "models")
        listing.models[0].status = .failed(message: "The network connection was lost. Check your connection and try again.")
        listing.models[1].status = .downloading(ModelDownloadProgress(hubCompletedUnits: 612_000_000, hubTotalUnits: 1_447_000_000))
        try await check(model, "models-failed-and-downloading")
        model.advance()
        try await check(model, "done")

        let failing = EngineHost(makeEngine: { _ in LayoutEngine(fails: true) })
        await failing.load()
        let failed = SetupModel(diagnostics: diagnostics, engine: failing, defaults: defaults)
        _ = try await failed.microphone.prepare { true }
        failed.open(welcome: false)
        #expect(failed.step == .speech)
        try await check(failed, "speech-failed")
    }

    @Test func copyOnlyStepsFit() async throws {
        FontRegistry.registerBundledFonts()
        for mode in [RecordingMode.hold, .toggle] {
            let defaults = TestDefaults.make("SetupLayout")
            RecordingModePreference.set(mode, in: defaults)
            let diagnostics = SettingsDiagnostics(defaults: defaults)
            diagnostics.microphoneStatus = .authorized
            let engine = EngineHost(makeEngine: { _ in LayoutEngine() })
            await engine.load()
            let model = SetupModel(diagnostics: diagnostics, engine: engine, defaults: defaults)
            _ = try await model.microphone.prepare { true }
            model.open(welcome: false)
            #expect(model.step == .accessibility)
            if mode == .hold { try await check(model, "copy-accessibility") }
            model.continueWithoutAccessibility()
            model.advance()
            model.advance()
            #expect(model.step == .shortcut)
            if mode == .hold {
                try await check(model, "copy-shortcut-fn")
                #expect(try await returnChangesTheShortcut(model))
            }
            let chosen = DictationShortcut(keyCode: 49, modifiers: CGEventFlags.maskAlternate.rawValue, keyName: "Space")
            ShortcutSettings.save(chosen, in: defaults)
            model.refreshInstructions()
            diagnostics.shortcut = chosen
            if mode == .hold {
                try await check(model, "copy-shortcut-refused")
                #expect(try await returnChangesTheShortcut(model))
            }
            diagnostics.hotkeyHealth = .listening
            if mode == .hold { try await check(model, "copy-shortcut-waiting") }
            model.windowKeyChanged(true)
            _ = model.interceptShortcut(.pressed(at: 0), recording: false)
            model.windowKeyChanged(false)
            if mode == .hold { try await check(model, "copy-shortcut-pressed") }
            model.advance()
            model.advance()
            #expect(model.step == .done)
            try await check(model, "copy-done-\(mode.rawValue)")
            model.open(welcome: true)
            try await check(model, "copy-welcome-\(mode.rawValue)")
            // The longest modifiers, on Space and on the longest key name, which wraps.
            let all = [CGEventFlags.maskControl, .maskAlternate, .maskShift, .maskCommand].reduce(0) { $0 | $1.rawValue }
            for (code, name) in [(49, "Space"), (117, "Forward Delete")] {
                diagnostics.shortcut = DictationShortcut(keyCode: UInt16(code), modifiers: all, keyName: name)
                try await check(model, "copy-welcome-\(name == "Space" ? "long" : "longest")-\(mode.rawValue)")
            }
        }
    }

    private func readyDiagnostics() -> SettingsDiagnostics {
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        return diagnostics
    }

    @Test(arguments: [0.2, 0.44]) func theSpeechDownloadFits(fraction: Double) async throws {
        FontRegistry.registerBundledFonts()
        let gate = ProgressGate()
        var clock = 0.0
        let engine = ProgressLayoutEngine(
            steps: [fraction - 0.01, fraction].map { .progress(ModelDownloadProgress(fraction: $0, knownTotalBytes: 483_000_000)) },
            gate: gate)
        let host = EngineHost(
            makeEngine: { _ in engine },
            uptime: {
                defer { clock += 3 }
                return clock
            })
        host.start()
        #expect(await awaitCondition(timeout: .seconds(30)) { host.downloadProgress?.fraction == fraction })
        let model = SetupModel(diagnostics: readyDiagnostics(), engine: host, defaults: TestDefaults.make("SetupLayout"))
        _ = try await model.microphone.prepare { true }
        model.open(welcome: false)
        #expect(model.step == .speech)
        try await check(model, "speech-\(Int((fraction * 100).rounded()))")
        await gate.release()
    }

    @Test(arguments: ["recording", "result", "silent", "failed", "speed", "speed-too-short", "speed-not-faster"])
    func theTestTakeFits(state: String) async throws {
        FontRegistry.registerBundledFonts()
        let capture = LayoutCapture()
        let level: Float = state == "silent" ? 0 : 0.3
        // Milliseconds of speech: the speed drawing's 8.7 seconds, or long enough to measure at a slow pace.
        let length = state == "speed" ? 8_700 : state == "speed-not-faster" ? 12_000 : 1_000
        capture.audio = CapturedAudio(
            samples: (0..<length * 16).map { level * sin(Float($0) * 0.2) }, sampleRate: 16_000, deviceUID: nil, deviceName: "Desk Mic",
            deviceTransport: "usb", firstSampleMs: 0, firstNonzeroMs: nil, captureStartMs: 0, audioMs: Double(length))
        let takeEngine = LayoutTakeEngine()
        if state == "speed" {
            takeEngine.text =
                "Send the new mockups to Sean before Friday and ask whether the settings window still needs a wider margin on the left side."
        } else if state == "speed-too-short" {
            takeEngine.text = "Testing, one two."
        } else if state == "speed-not-faster" {
            takeEngine.text = "Testing, one two, three four."
        }
        if state == "failed" { capture.failure = CaptureError.selectedMicrophoneUnavailable }
        let take = SetupTestTake(
            capture: capture, engine: takeEngine, readLevel: { -20 }, language: { .english },
            sleep: { _ in
                if state == "recording" { try await Task.sleep(for: .seconds(60)) } else { await Task.yield() }
            })
        let engine = EngineHost(makeEngine: { _ in LayoutEngine() })
        await engine.load()
        let model = SetupModel(diagnostics: readyDiagnostics(), engine: engine, testTake: take, defaults: TestDefaults.make("SetupLayout"))
        _ = try await model.microphone.prepare { true }
        model.walk(to: .testTake)
        take.start()
        if state != "recording" { #expect(await awaitCondition { !take.isBusy }) }
        #expect(model.step == .testTake)
        if state.hasPrefix("speed") {
            model.advance()
            #expect(model.step == .speed)
            try await check(model, state)
        } else {
            try await check(model, "test-take-\(state)")
        }
        await take.cancel()
    }
}

private struct LayoutEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Layout only"
    var fails = false
    func prepare() async throws { if fails { throw CocoaError(.fileReadNoSuchFile) } }
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}

@MainActor private final class LayoutCapture: DictationCapturing {
    var audio: CapturedAudio?
    var failure: (any Error)?
    var onInterrupted: (@MainActor () -> Void)?
    func start(keyDownAtNanos: UInt64) async throws { if let failure { throw failure } }
    func stop() async throws -> CapturedAudio {
        guard let audio else { throw CaptureError.notRecording }
        return audio
    }
    func cancel() async {}
}

@MainActor private final class LayoutTakeEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    var text = "Send the mockups to Sean before Friday."
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: text, processingSeconds: 0, engineID: "layout")
    }
}

@MainActor private final class LayoutListing: CleanupModelListing {
    var models: [CleanupModelStatus]
    init(models: [CleanupModelStatus]) { self.models = models }
    func cleanupModels() -> [CleanupModelStatus] { models }
    func downloadCleanupModel(_ level: CleanupLevel) {}
    func cancelCleanupDownload(_ level: CleanupLevel) {}
}

private actor ProgressGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// Reports scripted download progress, then holds the model "downloading" until the test lets go.
private actor ProgressLayoutEngine: PreparationReporting {
    nonisolated let id = "parakeet-tdt-v3"
    nonisolated let displayName = "Layout only"
    let steps: [EnginePreparation]
    let gate: ProgressGate
    init(steps: [EnginePreparation], gate: ProgressGate) {
        self.steps = steps
        self.gate = gate
    }
    func prepare() async throws {}
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
        for step in steps { await report(step) }
        await gate.wait()
    }
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}
