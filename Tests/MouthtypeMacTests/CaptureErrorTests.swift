import Foundation
import Testing
@testable import MouthtypeMac

@Suite struct CaptureErrorTests {
    @Test func everyCaseSaysWhatHappenedAndWhatToDo() {
        let noInput = "No microphone found. Connect one or choose an input in System Settings, Sound."
        let cases: [(CaptureError, String)] = [
            (.microphoneDenied, "Mouthtype can't use the microphone. Turn it on in System Settings, Privacy & Security, Microphone."),
            (.microphonePending, "Answer the macOS microphone prompt, then try again."),
            (.noInputDevice, noInput),
            (.invalidInputFormat(sampleRate: 0, channels: 0), noInput),
            (.selectedMicrophoneUnavailable, "Your chosen microphone isn't connected. Reconnect it or choose another in Settings, Microphone."),
            (.microphonePreferenceUnreadable, "Your saved microphone choice couldn't be read. Choose one in Settings, Microphone."),
            (.engineStartFailed(NSError(domain: "test", code: 1)), "The microphone didn't start. Try again, or check System Settings, Sound."),
            (.routeChanged, "The microphone changed while recording. Try again."),
            (.notRecording, "Nothing was recorded. Try again."),
            (.busy(.dictation), "Mouthtype is already using the microphone. Try again in a moment."),
        ]
        for (error, text) in cases {
            #expect((error as any Error).localizedDescription == text)
        }
    }
}
