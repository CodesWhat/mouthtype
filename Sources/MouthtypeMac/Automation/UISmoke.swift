import ApplicationServices
import Foundation
import MouthtypeCore

/// Hooks for the CI UI smoke test (Tests/UISmoke). All of it is inert unless the process was launched with
/// `MOUTHTYPE_UI_SMOKE=1`, the same flag that moves the app's data to a temp folder (see `SupportRoot`). Without it a build
/// has no fake engine, no fake capture, no ready marker and no `mouthtype://smoke/dictate` link.
enum UISmoke {
    /// What the fake engine "hears". The smoke test looks for this text on the Copy card.
    static let transcript = "Mouthtype smoke test take."
    /// Set on the status item once launch has fully finished, so a test can wait on it instead of a fixed sleep.
    static let readyIdentifier = "mouthtype-ready"

    /// The second, explicit opt-in for the insertion smoke. With it a smoke run reads the real Accessibility focus and
    /// delivers into the frontmost app instead of always landing on the Copy card. It does nothing without `MOUTHTYPE_UI_SMOKE=1`.
    static let insertVariable = "MOUTHTYPE_UI_SMOKE_INSERT"

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[SupportRoot.smokeVariable] == "1"
    }

    /// Whether this smoke run delivers into a real app. Needs both flags, each the exact value `1`.
    static func insertsForReal(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        isEnabled(environment: environment) && environment[insertVariable] == "1"
    }

    /// Whether this process may prepare or open the real microphone. A smoke run dictates with the fake capture, so it never does.
    static func usesRealMicrophone(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !isEnabled(environment: environment)
    }

    /// What `handle` did with a link.
    enum Outcome: Equatable {
        /// Not a smoke link. The caller treats it like any other.
        case notSmoke
        /// A smoke link while the flag is off: logged and dropped.
        case ignored
        case performed
    }

    /// `mouthtype://smoke/dictate`, and nothing else.
    static func isDictateLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == AutomationURL.scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.host?.lowercased() == "smoke" && components.path == "/dictate"
    }

    /// Runs `dictate` for the smoke link when the flag is on. With the flag off the link is logged and ignored, so a release
    /// build exposes nothing a web page or another app could reach.
    @MainActor static func handle(
        _ url: URL, environment: [String: String] = ProcessInfo.processInfo.environment, dictate: @MainActor () -> Void
    ) -> Outcome {
        guard isDictateLink(url) else { return .notSmoke }
        guard isEnabled(environment: environment) else {
            Log.app.info("smoke link ignored: not a smoke run")
            return .ignored
        }
        Log.app.info("smoke dictation")
        dictate()
        return .performed
    }

    /// The fake capture and engine a smoke run dictates with, or nil outside one. The capture never opens the microphone
    /// and the engine never loads a model.
    @MainActor static func fakes(environment: [String: String] = ProcessInfo.processInfo.environment) -> (capture: any DictationCapturing, engine: any DictationEngine)? {
        guard isEnabled(environment: environment) else { return nil }
        return (SmokeCapture(), SmokeEngine())
    }

    /// The focus reader a smoke run delivers with, or nil to use the real Accessibility reader (outside a smoke run, and in one
    /// that also set `MOUTHTYPE_UI_SMOKE_INSERT=1`, which wants the take pasted into the frontmost app).
    @MainActor static func focus(environment: [String: String] = ProcessInfo.processInfo.environment) -> FocusReading? {
        guard isEnabled(environment: environment), !insertsForReal(environment: environment) else { return nil }
        return SmokeFocus()
    }

    /// The Accessibility check a run delivers with. A smoke run that doesn't insert for real posts into no app, so it counts as
    /// granted: CI's runner has no grant, and the take still has to take the ordinary path to the Copy card.
    static func trust(environment: [String: String] = ProcessInfo.processInfo.environment) -> @MainActor () -> Bool {
        guard isEnabled(environment: environment), !insertsForReal(environment: environment) else { return { AXIsProcessTrusted() } }
        return { true }
    }

    /// Two seconds of a steady tone at 16 kHz: loud enough to count as speech, so the take goes on to the engine.
    static func tone(seconds: Double = 2) -> [Float] {
        let rate = 16_000.0
        return (0..<Int(seconds * rate)).map { Float(0.3 * sin(2 * Double.pi * 440 * Double($0) / rate)) }
    }
}

/// A capture that records nothing and hands back a tone.
@MainActor
final class SmokeCapture: DictationCapturing {
    private var recording = false

    func start(keyDownAtNanos: UInt64) async throws { recording = true }

    func stop() async throws -> CapturedAudio {
        guard recording else { throw CaptureError.notRecording }
        recording = false
        let samples = UISmoke.tone()
        return CapturedAudio(
            samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: "UI smoke", deviceTransport: "synthetic",
            firstSampleMs: 0, firstNonzeroMs: 0, captureStartMs: 0, audioMs: Double(samples.count) / 16)
    }

    func cancel() async { recording = false }
}

/// An engine that is always ready and answers every take with `UISmoke.transcript`.
@MainActor
final class SmokeEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }

    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: UISmoke.transcript, processingSeconds: 0, engineID: "ui-smoke")
    }
}

/// A focus reader that never finds a frontmost app. A smoke run has no paste target, so a take lands on the "Nothing to
/// paste into" card instead of pasting into whatever is frontmost on the runner.
@MainActor
final class SmokeFocus: FocusReading {
    var isSecureInputEnabled: Bool { false }
    func snapshot() -> FocusSnapshot { FocusSnapshot() }
    func probe() -> FocusProbe { FocusProbe(pid: nil, element: nil, isSecure: false) }
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor { .unknown }
}
