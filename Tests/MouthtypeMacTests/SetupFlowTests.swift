import AVFoundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

extension SetupModel {
    /// Opens on Welcome and continues to `target`, pressing the shortcut on the way past its check.
    func walk(to target: SetupStep) {
        open(welcome: true)
        while step < target {
            let before = step
            if before == .shortcut, !shortcutPressed {
                windowKeyChanged(true)
                _ = interceptShortcut(.pressed(at: 0), recording: false)
                _ = interceptShortcut(.released(at: 1), recording: false)
                windowKeyChanged(false)
            }
            advance()
            if step == before { break }
        }
    }
}

@MainActor private final class FlowAnnouncer: Announcer {
    var lines: [String] = []
    func announce(_ text: String) { lines.append(text) }
}

@MainActor private final class FlowCapture: DictationCapturing {
    var started = 0
    var cancelled = 0
    var failure: (any Error)?
    var onInterrupted: (@MainActor () -> Void)?
    var recording: Bool { started > cancelled }
    func start(keyDownAtNanos: UInt64) async throws {
        if let failure { throw failure }
        started += 1
    }
    func stop() async throws -> CapturedAudio { throw CaptureError.notRecording }
    func cancel() async { cancelled += 1 }
}

private struct FlowEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Flow test"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}

/// A start that fails the way the real handle's does, through the model's own preparation.
@MainActor private final class SharedPreparationCapture: DictationCapturing {
    let preparation: MicrophonePreparation
    var starts = 0
    var fails = true
    init(preparation: MicrophonePreparation) { self.preparation = preparation }
    func start(keyDownAtNanos: UInt64) async throws {
        try await preparation.start {
            starts += 1
            if fails { throw CaptureError.selectedMicrophoneUnavailable }
        }
    }
    func stop() async throws -> CapturedAudio { throw CaptureError.notRecording }
    func cancel() async {}
}

@MainActor private final class Flow {
    let diagnostics = SettingsDiagnostics()
    let capture = FlowCapture()
    let announcer = FlowAnnouncer()
    let check: SetupMicCheck
    let model: SetupModel

    init() async throws {
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        let engine = EngineHost(makeEngine: { _ in FlowEngine() })
        await engine.load()
        check = SetupMicCheck(
            capture: capture, readLevel: { -10 }, inputLine: { "Using Desk Mic." },
            sleep: { _ in try await Task.sleep(for: .milliseconds(1)) })
        model = SetupModel(
            diagnostics: diagnostics, engine: engine, micCheck: check, announcer: announcer, defaults: TestDefaults.make("SetupFlow"))
        _ = try await model.microphone.prepare { true }
    }

    /// Walks to `step` with the window key, as on screen.
    func show(_ step: SetupStep) {
        model.walk(to: step)
        model.windowKeyChanged(true)
    }
}

@MainActor @Suite(.serialized) struct SetupFlowTests {
    @Test func continueAndBackMoveOneStepAndBackUndoesNothing() async throws {
        let flow = try await Flow()
        flow.model.open(welcome: true)
        let steps: [SetupStep] = [.welcome, .microphone, .accessibility, .microphoneCheck, .speech, .shortcut]
        for step in steps {
            #expect(flow.model.step == step)
            if step == .shortcut { break }
            #expect(flow.model.canContinue, "a met step has Continue on")
            flow.model.advance()
        }
        for step in steps.reversed() {
            #expect(flow.model.step == step)
            flow.model.back()
        }
        #expect(flow.model.step == .welcome)
        #expect(flow.diagnostics.accessibilityGranted && flow.model.captureReady)
    }

    @Test func aLostRequirementTakesTheUserBackAndReturningPutsThemWhereTheyWere() async throws {
        let flow = try await Flow()
        flow.model.walk(to: .models)
        flow.diagnostics.accessibilityGranted = false
        flow.model.settle()
        #expect(flow.model.step == .accessibility && !flow.model.canContinue)
        flow.model.advance()
        #expect(flow.model.step == .accessibility)
        flow.diagnostics.accessibilityGranted = true
        flow.model.settle()
        #expect(flow.model.step == .models)
        flow.diagnostics.microphoneStatus = .denied
        #expect(flow.model.step == .microphone)
    }

    @Test func aPermissionThatArrivesWhileItsStepShowsMovesOnByItself() async throws {
        let flow = try await Flow()
        flow.diagnostics.accessibilityGranted = false
        flow.model.open(welcome: false)
        #expect(flow.model.step == .accessibility)
        flow.diagnostics.accessibilityGranted = true
        flow.model.settle()
        #expect(flow.model.step == .microphoneCheck)
        // A met step reached by Back stays put.
        flow.model.back()
        flow.model.settle()
        #expect(flow.model.step == .accessibility)
    }

    @Test(arguments: SetupStep.allCases) func openingAgainStartsAtTheFirstUnmetRequirement(left: SetupStep) async throws {
        let flow = try await Flow()
        flow.model.walk(to: left)
        flow.model.windowClosed()
        flow.diagnostics.accessibilityGranted = false
        flow.model.open(welcome: false)
        #expect(flow.model.step == .accessibility)
        flow.model.open(welcome: true)
        #expect(flow.model.step == .welcome)
        flow.diagnostics.accessibilityGranted = true
        flow.model.open(welcome: false)
        #expect(flow.model.step == .done)
    }

    @Test func theShortcutPressStartsNoTakeOnItsStepOnly() async throws {
        let flow = try await Flow()
        flow.show(.shortcut)
        #expect(flow.model.step == .shortcut && !flow.model.canContinue)
        #expect(flow.model.interceptShortcut(.pressed(at: 1), recording: false))
        #expect(flow.model.shortcutPressed && flow.model.canContinue)
        #expect(flow.model.interceptShortcut(.released(at: 2), recording: false))
        #expect(flow.announcer.lines.last == "Your shortcut works")
        // A take already recording still gets its keys.
        #expect(!flow.model.interceptShortcut(.pressed(at: 3), recording: true))
        #expect(!flow.model.interceptShortcut(.released(at: 4), recording: true))
        // Another window is in front.
        flow.model.windowKeyChanged(false)
        #expect(!flow.model.interceptShortcut(.pressed(at: 5), recording: false))
        flow.model.windowKeyChanged(true)
        for step in SetupStep.allCases where step != .shortcut {
            flow.show(step)
            #expect(!flow.model.interceptShortcut(.pressed(at: 6), recording: false), "\(step)")
            #expect(!flow.model.interceptShortcut(.released(at: 7), recording: false), "\(step)")
        }
    }

    @Test func aPressTakenOnTheStepKeepsItsReleaseAfterTheStepChanges() async throws {
        let flow = try await Flow()
        flow.show(.shortcut)
        #expect(flow.model.interceptShortcut(.pressed(at: 1), recording: false))
        flow.model.advance()
        #expect(flow.model.interceptShortcut(.released(at: 2), recording: false))
        #expect(!flow.model.interceptShortcut(.released(at: 3), recording: false))
    }

    @Test(arguments: ["continue", "back", "resign", "close", "away", "permission"])
    func theMicrophoneCheckStopsOnEveryWayOut(way: String) async throws {
        let flow = try await Flow()
        flow.show(.microphoneCheck)
        await pollUntil { flow.capture.recording && flow.check.heard }
        #expect(flow.model.step == .microphoneCheck && flow.check.inputLine == "Using Desk Mic.")
        switch way {
        case "continue": flow.model.advance()
        case "back": flow.model.back()
        case "resign": flow.model.windowKeyChanged(false)
        case "close": flow.model.windowClosed()
        case "away": flow.model.screenChanged(away: true)
        default:
            flow.diagnostics.accessibilityGranted = false
            flow.model.settle()
        }
        await flow.check.finished()
        #expect(!flow.check.isRunning && !flow.capture.recording)
        #expect(flow.capture.started == flow.capture.cancelled)
    }

    @Test func aCheckThatCannotStartSaysWhyAndDoesNotRetryByItself() async throws {
        let flow = try await Flow()
        flow.capture.failure = CaptureError.selectedMicrophoneUnavailable
        flow.show(.microphoneCheck)
        await flow.check.finished()
        #expect(flow.check.error != nil && !flow.check.isRunning)
        flow.model.settle()
        #expect(flow.capture.started == 0)
    }

    @Test func aFailedCheckStaysOnItsStepUntilTriedAgain() async throws {
        let flow = try await Flow()
        let preparation = flow.model.microphone
        let capture = SharedPreparationCapture(preparation: preparation)
        let check = SetupMicCheck(capture: capture, readLevel: { -10 }, sleep: { _ in try await Task.sleep(for: .milliseconds(1)) })
        let model = SetupModel(
            diagnostics: flow.diagnostics, engine: flow.model.engine, microphone: preparation, micCheck: check, announcer: flow.announcer,
            defaults: TestDefaults.make("SetupFlow"))
        model.walk(to: .microphoneCheck)
        model.windowKeyChanged(true)
        await check.finished()
        #expect(check.error != nil && !preparation.isUsable)
        model.settle()
        #expect(model.step == .microphoneCheck && !model.canContinue)
        _ = try await preparation.prepare { true }
        model.settle()
        model.windowKeyChanged(false)
        model.windowKeyChanged(true)
        await check.finished()
        #expect(model.step == .microphoneCheck && check.error != nil && capture.starts == 1)
        #expect(model.detail == "Nothing is pasted or saved.")
        capture.fails = false
        model.retryMicCheck()
        await pollUntil { capture.starts == 2 && preparation.isUsable }
        #expect(model.step == .microphoneCheck && check.error == nil && check.isRunning)
        model.windowClosed()
        await check.finished()
    }

    @Test func aChangedInputRestartsTheCheckAndShowsAFailure() async throws {
        let flow = try await Flow()
        flow.show(.microphoneCheck)
        await pollUntil { flow.capture.started == 1 }
        flow.model.microphone.invalidate()
        flow.capture.onInterrupted?()
        await pollUntil { flow.capture.started == 2 }
        #expect(flow.model.step == .microphoneCheck && flow.capture.cancelled == 1)
        flow.capture.failure = CaptureError.selectedMicrophoneUnavailable
        flow.capture.onInterrupted?()
        await pollUntil { flow.check.error != nil }
        #expect(flow.model.step == .microphoneCheck && flow.capture.cancelled == 2)
    }

    @Test func aPreparationInFlightOnALaterStepChangesNothing() async throws {
        let flow = try await Flow()
        flow.show(.speech)
        let heard = flow.announcer.lines
        var release: CheckedContinuation<Bool, any Error>?
        let preparation = Task {
            try await flow.model.microphone.prepare { try await withCheckedThrowingContinuation { release = $0 } }
        }
        await pollUntil { release != nil }
        #expect(flow.model.capturePreparing)
        flow.model.settle()
        #expect(flow.model.step == .speech && flow.announcer.lines == heard)
        release?.resume(returning: true)
        _ = try await preparation.value
        flow.model.settle()
        #expect(flow.model.step == .speech && flow.announcer.lines == heard)
    }

    @Test func aMousePressIsTakenButDoesNotCountAsTheShortcut() async throws {
        let flow = try await Flow()
        flow.show(.shortcut)
        #expect(flow.model.interceptShortcut(.pressed(at: 1), recording: false, fromMouse: true))
        #expect(!flow.model.shortcutPressed && !flow.model.canContinue)
        #expect(flow.model.interceptShortcut(.released(at: 2), recording: false))
    }

    @Test func voiceOverHearsEachStepByNameAndNumber() async throws {
        let flow = try await Flow()
        flow.model.open(welcome: true)
        flow.model.windowKeyChanged(true)
        flow.model.advance()
        #expect(
            flow.announcer.lines == ["Welcome, step 1 of 10. Talk instead of typing", "Permissions, step 2 of 10. Let’s hear you"])
    }
}
