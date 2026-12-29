// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import Foundation

/// Why a recording could not start or produced nothing usable. Each case has
/// a one-line `userMessage` for the overlay; `description` adds the details
/// for the log. Neither ever contains audio or transcript text.
enum CaptureError: LocalizedError, CustomStringConvertible {
    /// Microphone access is denied or restricted for this app.
    case microphoneDenied
    /// The system has not asked yet, or the prompt is still open.
    case microphonePending
    /// Core Audio reports no default input device.
    case noInputDevice
    case selectedMicrophoneUnavailable
    case microphonePreferenceUnreadable
    /// The input reports a format that cannot be recorded (0 Hz or 0 channels).
    case invalidInputFormat(sampleRate: Double, channels: UInt32)
    /// The audio unit failed to build or start.
    case engineStartFailed(Error)
    /// The input route changed mid-recording (a device was connected or
    /// removed, or its format changed). The partial capture was discarded.
    case routeChanged
    /// `stop()` without a recording in progress.
    case notRecording
    /// Another consumer is recording; the microphone takes one recording at a time.
    case busy(CaptureOwner)

    var userMessage: String {
        switch self {
        case .microphoneDenied:
            return "microphone access denied: System Settings → Privacy & Security → Microphone"
        case .microphonePending:
            return "microphone access not granted yet: answer the macOS prompt, then try again"
        case .noInputDevice, .invalidInputFormat:
            return "no microphone available: choose an input in System Settings → Sound"
        case .selectedMicrophoneUnavailable:
            return "chosen microphone unavailable: choose an input in Mouthtype Settings"
        case .microphonePreferenceUnreadable:
            return "saved microphone choice is unreadable: choose an input in Mouthtype Settings"
        case .engineStartFailed:
            return "microphone failed to start: try again, or check System Settings → Sound"
        case .routeChanged:
            return "microphone changed while recording: nothing captured, try again"
        case .notRecording:
            return "no recording in progress"
        case .busy:
            return "microphone in use by another Mouthtype recording: try again in a moment"
        }
    }

    /// What Setup and the microphone test show: the cause and the next step.
    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Mouthtype can't use the microphone. Turn it on in System Settings, Privacy & Security, Microphone."
        case .microphonePending:
            return "Answer the macOS microphone prompt, then try again."
        case .noInputDevice, .invalidInputFormat:
            return "No microphone found. Connect one or choose an input in System Settings, Sound."
        case .selectedMicrophoneUnavailable:
            return "Your chosen microphone isn't connected. Reconnect it or choose another in Settings, Microphone."
        case .microphonePreferenceUnreadable:
            return "Your saved microphone choice couldn't be read. Choose one in Settings, Microphone."
        case .engineStartFailed:
            return "The microphone didn't start. Try again, or check System Settings, Sound."
        case .routeChanged:
            return "The microphone changed while recording. Try again."
        case .notRecording:
            return "Nothing was recorded. Try again."
        case .busy:
            return "Mouthtype is already using the microphone. Try again in a moment."
        }
    }

    var description: String {
        switch self {
        case .invalidInputFormat(let sampleRate, let channels):
            return "\(userMessage) (input reports \(sampleRate) Hz, \(channels) ch)"
        case .engineStartFailed(let error):
            let code = (error as NSError).code
            return "\(userMessage) (unit: \((error as NSError).domain) \(code))"
        default:
            return userMessage
        }
    }
}
