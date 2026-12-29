import AVFoundation
import CoreGraphics
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

/// Going on without Accessibility: the saved choice and everything that reads it.
@MainActor @Suite struct CopyOnlyTests {
    private nonisolated static let commandD = DictationShortcut(keyCode: 2, modifiers: CGEventFlags.maskCommand.rawValue, keyName: "D")

    private func diagnostics(_ defaults: UserDefaults) -> SettingsDiagnostics {
        let diagnostics = SettingsDiagnostics(defaults: defaults)
        diagnostics.microphoneStatus = .authorized
        return diagnostics
    }

    /// Setup on the Accessibility step, with everything before it in place and the speech model loaded.
    private func model(
        _ defaults: UserDefaults, shortcut: DictationShortcut? = CopyOnlyTests.commandD, input: HotkeyHealth = .listening
    ) async throws -> SetupModel {
        let diagnostics = diagnostics(defaults)
        diagnostics.shortcut = shortcut
        diagnostics.hotkeyHealth = input
        let engine = EngineHost(makeEngine: { _ in CopyOnlyEngine() })
        await engine.load()
        let model = SetupModel(diagnostics: diagnostics, engine: engine, defaults: defaults)
        _ = try await model.microphone.prepare { true }
        model.open(welcome: false)
        return model
    }

    @Test func theChoiceIsSavedAndEndsWhenTheGrantArrives() {
        let defaults = TestDefaults.make("CopyOnly")
        let first = diagnostics(defaults)
        #expect(!first.copyOnly)
        var changes = 0
        first.onCopyOnlyChange = { changes += 1 }
        first.goOnWithoutAccessibility()
        #expect(first.copyOnly && changes == 1)
        #expect(diagnostics(defaults).copyOnly)

        first.accessibilityGranted = true
        #expect(!first.copyOnly && changes == 2)
        #expect(defaults.object(forKey: CopyOnlyPreference.key) == nil)

        // Lost afterwards, so a fault again.
        first.accessibilityGranted = false
        #expect(!first.copyOnly)
        #expect(first.attention == .serious("Accessibility access needed…"))
    }

    @Test func theChoiceCantBeMadeWithTheGrant() {
        let defaults = TestDefaults.make("CopyOnly")
        let granted = diagnostics(defaults)
        granted.accessibilityGranted = true
        granted.goOnWithoutAccessibility()
        #expect(!granted.copyOnly)
        #expect(defaults.object(forKey: CopyOnlyPreference.key) == nil)
    }

    @Test func continuingWithoutItMovesOnAndSetupReachesDone() async throws {
        let defaults = TestDefaults.make("CopyOnly")
        let model = try await model(defaults)
        #expect(model.step == .accessibility)
        #expect(!model.canContinue)
        #expect(model.detail == "Accessibility pastes your words for you and lets you use the Fn key.")

        model.continueWithoutAccessibility()
        #expect(model.step == .microphoneCheck)
        #expect(model.diagnostics.copyOnly)

        model.back()
        #expect(model.step == .accessibility)
        #expect(model.resultLine == nil)
        model.settle()
        #expect(model.step == .accessibility)
        model.continueWithoutAccessibility()
        #expect(model.step == .microphoneCheck)

        // Opening Setup again doesn't stop on the step.
        model.open(welcome: false)
        #expect(model.step == .done)
        let again = try await self.model(defaults)
        #expect(again.step == .done)
    }

    @Test func aGrantArrivingOnTheStepInCopyOnlyIsPickedUp() async throws {
        let defaults = TestDefaults.make("CopyOnly")
        let model = try await model(defaults)
        model.continueWithoutAccessibility()
        model.back()
        model.diagnostics.accessibilityGranted = true
        model.settle()
        #expect(model.step == .microphoneCheck)
        #expect(!model.diagnostics.choseCopyOnly)

        // Taken away again, setup goes back to asking.
        model.open(welcome: false)
        model.diagnostics.accessibilityGranted = false
        #expect(model.step == .accessibility)
    }

    @Test(
        arguments: [
            (nil, "Fn"), (DictationShortcut(keyCode: 57, keyName: "Caps Lock"), "Caps Lock"),
            (DictationShortcut(keyCode: 61, keyName: "Right Option"), "Right Option"),
        ] as [(DictationShortcut?, String)])
    func aKeyThatNeedsTheGrantSaysWhatWorks(shortcut: DictationShortcut?, name: String) async throws {
        let model = try await model(TestDefaults.make("CopyOnly"), shortcut: shortcut, input: .off)
        #expect(!model.needsAnotherShortcut)
        model.continueWithoutAccessibility()
        model.advance()
        model.advance()
        #expect(model.step == .shortcut)
        #expect(model.needsAnotherShortcut && !model.canContinue)
        let shown = model.shortcutName
        #expect(shown.contains(name))
        #expect(model.inputDetail == "\(shown) needs Accessibility. Pick a key with ⌘, ⌥ or ⌃, or a function key.")
        #expect(model.question == "Pick another shortcut")

        // The new one is pressed as ever.
        model.diagnostics.shortcut = Self.commandD
        model.diagnostics.hotkeyHealth = .listening
        model.windowKeyChanged(true)
        #expect(!model.needsAnotherShortcut)
        #expect(model.question == "Press \(model.shortcutName) to check it")
        #expect(model.interceptShortcut(.pressed(at: 0), recording: false))
        #expect(model.shortcutPressed && model.canContinue)
        #expect(model.question == "Your shortcut works")
    }

    @Test func aRefusedShortcutSaysItIsTaken() async throws {
        let model = try await model(TestDefaults.make("CopyOnly"), input: .off)
        model.continueWithoutAccessibility()
        model.advance()
        model.advance()
        #expect(model.step == .shortcut)
        #expect(model.needsAnotherShortcut && !model.canContinue)
        #expect(model.question == "Pick another shortcut")
        #expect(model.inputDetail == "\(model.shortcutName) is taken. Pick a different one.")
    }

    @Test(arguments: [RecordingMode.hold, .toggle])
    func welcomeDoesNotPromisePastingInCopyOnly(mode: RecordingMode) async throws {
        let defaults = TestDefaults.make("CopyOnly")
        RecordingModePreference.set(mode, in: defaults)
        let model = try await model(defaults)
        let pasting = mode == .hold ? "and speak. Release to paste." : "to start and speak. Press it again to paste."
        #expect(model.welcomeEnding == pasting)
        model.continueWithoutAccessibility()
        model.back()
        model.back()
        model.back()
        #expect(model.step == .welcome)
        #expect(
            model.welcomeEnding
                == (mode == .hold
                    ? "and speak. Release, then press ⌘V to paste." : "to start and speak. Press again, then ⌘V to paste."))
        model.diagnostics.accessibilityGranted = true
        #expect(model.welcomeEnding == pasting)
    }

    @Test(arguments: [RecordingMode.hold, .toggle])
    func theInstructionsEndInPasting(mode: RecordingMode) async throws {
        let defaults = TestDefaults.make("CopyOnly")
        RecordingModePreference.set(mode, in: defaults)
        ShortcutSettings.save(Self.commandD, in: defaults)
        let model = try await model(defaults)
        let pasting = model.instructions
        #expect(!pasting.contains("⌘V"))
        model.continueWithoutAccessibility()
        #expect(model.instructions.contains("then press ⌘V to paste"))
        #expect(!model.instructions.contains("+Space"))
        model.diagnostics.accessibilityGranted = true
        #expect(model.instructions == pasting)

        let guide = HelpMenuSection.instructions(for: Self.commandD, mode: mode, copyOnly: true)
        #expect(guide.hasPrefix("Allow Microphone access in System Settings. Accessibility adds pasting."))
        #expect(guide.contains("then press ⌘V to paste"))
        #expect(!guide.contains("+Space"))
    }

    @Test(
        arguments: [
            (nil, "Fn"), (DictationShortcut(keyCode: 57, keyName: "Caps Lock"), "Caps Lock"),
            (DictationShortcut(keyCode: 61, keyName: "Right Option"), "Right Option"),
        ] as [(DictationShortcut?, String)], [RecordingMode.hold, .toggle])
    func theGuideDoesNotAskForAKeyThatCannotWork(key: (DictationShortcut?, String), mode: RecordingMode) {
        let (shortcut, name) = key
        let shown = shortcut?.displayName ?? name
        let guide = HelpMenuSection.instructions(for: shortcut, mode: mode, copyOnly: true)
        let paragraphs = guide.components(separatedBy: "\n\n")
        #expect(paragraphs[1] == "\(shown) needs Accessibility. Pick a key with ⌘, ⌥ or ⌃, or a function key.")
        #expect(paragraphs[2] == "Press Esc to cancel; Undo stays available for 5 seconds.")
        #expect(!guide.contains("hold \(shown)") && !guide.contains("press \(shown)") && !guide.contains("Tap \(shown)"))
        #expect(!HelpMenuSection.instructions(for: shortcut, mode: mode).contains("needs Accessibility"))
    }

    @Test func theRecorderSaysCopyOnlyInCopyOnly() {
        #expect(ShortcutRecorder(saved: Self.commandD).hint.hasPrefix("Hold to talk and release to insert."))
        #expect(ShortcutRecorder(saved: Self.commandD, copyOnly: true).hint.hasPrefix("Hold to talk and release to copy."))
    }

    @Test(arguments: [true, false])
    func continuingAfterALostGrantNeverGoesBack(shortcutWorks: Bool) async throws {
        let model = try await model(TestDefaults.make("CopyOnly"), shortcut: shortcutWorks ? Self.commandD : nil)
        model.diagnostics.accessibilityGranted = true
        model.settle()
        model.walk(to: .models)
        #expect(model.step == .models)
        model.diagnostics.accessibilityGranted = false
        if !shortcutWorks { model.diagnostics.hotkeyHealth = .off }
        model.settle()
        #expect(model.step == .accessibility)
        model.continueWithoutAccessibility()
        #expect(model.step == (shortcutWorks ? .models : .shortcut))
        #expect(model.cursor == .models)
    }

    private enum Grant: CaseIterable { case granted, copyOnly, neither }

    @Test(arguments: [HotkeyHealth.listening, .off])
    func theIconAndAttentionByGrantAndInput(input: HotkeyHealth) {
        for grant in Grant.allCases {
            let diagnostics = diagnostics(TestDefaults.make("CopyOnly"))
            diagnostics.accessibilityGranted = grant == .granted
            if grant == .copyOnly { diagnostics.goOnWithoutAccessibility() }
            diagnostics.hotkeyHealth = input
            let listening = input == .listening

            let icon = StatusIcon.resolve(
                phase: .idle, engineFailed: false, microphoneAllowed: true, accessibilityGranted: diagnostics.accessibilityGranted,
                inputListening: listening)
            #expect(icon == (listening || grant == .granted ? .idle : .unavailable), "\(grant)")

            let expected: SettingsDiagnostics.Attention? =
                switch (grant, listening) {
                case (.granted, true), (.copyOnly, true): nil
                case (.granted, false), (.copyOnly, false): .serious("Dictation input is off…")
                case (.neither, true): .minor("Accessibility access needed…")
                case (.neither, false): .serious("Accessibility access needed…")
                }
            #expect(diagnostics.attention == expected, "\(grant)")
        }
    }

    @Test func theMenuLineAndHealthRowSayItCopies() throws {
        let section = SystemAccessMenuSection()
        section.update(accessibilityGranted: false, copyOnly: true)
        let item = try #require(section.items.first)
        #expect(item.title == "Copies your words · Accessibility adds pasting")
        #expect(item.isEnabled && item.action != nil)
        #expect(item.attributedTitle == nil)
        #expect(AccessibilityAccess.statusText(granted: false, copyOnly: true) == item.title)
        section.update(accessibilityGranted: false)
        #expect(item.title == "Accessibility: needed")
        section.update(accessibilityGranted: true)
        #expect(item.title == "Accessibility: allowed")
    }

    @Test func theCardDropsTheAskOnlyInCopyOnly() {
        #expect(DeliveryCard.needsAccessibility("Hi.", copyOnly: true).header == "Copied. Press ⌘V to paste")
        #expect(DeliveryCard.needsAccessibility("Hi.").header == "Copied. Press ⌘V to paste\nAllow Accessibility and Mouthtype pastes for you.")
        let result = DeliveryResult(
            method: .clipboardOnly, outcome: .unknown, focusMoved: false, target: nil, finalText: "Hi.", needsAccessibility: true)
        #expect(DeliveryCard.forDelivery(result, transcript: "Hi.", copyOnly: true) == .needsAccessibility("Hi.", copyOnly: true))
        #expect(DeliveryCard.forDelivery(result, transcript: "Hi.") == .needsAccessibility("Hi."))
    }
}

private struct CopyOnlyEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Copy only"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}
