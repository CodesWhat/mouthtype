import AVFoundation
import Foundation

/// The steps of Setup, in order.
enum SetupStep: Int, CaseIterable, Comparable {
    case welcome, microphone, accessibility, microphoneCheck, speech, shortcut, testTake, speed, models, done

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// The names along the top of the window.
    static let groups = ["Welcome", "Permissions", "Set up", "Try it", "Personalize"]

    var group: String {
        switch self {
        case .welcome: Self.groups[0]
        case .microphone, .accessibility: Self.groups[1]
        case .microphoneCheck, .speech, .shortcut: Self.groups[2]
        case .testTake, .speed: Self.groups[3]
        case .models, .done: Self.groups[4]
        }
    }

    var progress: Double {
        switch self {
        case .welcome: 0.08
        case .microphone: 0.20
        case .accessibility: 0.32
        case .microphoneCheck: 0.42
        case .speech: 0.50
        case .shortcut: 0.60
        case .testTake: 0.70
        case .speed: 0.78
        case .models: 0.90
        case .done: 1
        }
    }
}

struct SetupReadiness {
    var microphone: AVAuthorizationStatus
    var accessibility: Bool
    var input: HotkeyHealth
    var speech: EngineState
    var captureReady: Bool
    var globeConflict: Bool = false
    /// The user chose to go on without Accessibility, which meets that step.
    var copyOnly: Bool = false

    static let requirements: [SetupStep] = [.microphone, .accessibility, .speech, .shortcut]

    /// Whether what `step` requires is in place. A step with no requirement always is.
    func isMet(_ step: SetupStep) -> Bool {
        switch step {
        case .microphone: return microphone == .authorized && captureReady
        case .accessibility: return accessibility || copyOnly
        case .speech:
            if case .ready = speech { return true }
            return false
        case .shortcut: return input == .listening && !globeConflict
        default: return true
        }
    }

    /// The first requirement that isn't met. No later step shows without it.
    var firstUnmet: SetupStep? { Self.requirements.first { !isMet($0) } }

    var isReady: Bool { firstUnmet == nil }
}

@MainActor enum SetupLaunchPolicy {
    static let presentedKey = "SetupPresented"
    static func claimPresentation(defaults: UserDefaults, microphone: AVAuthorizationStatus, accessibility: Bool) -> Bool {
        guard !defaults.bool(forKey: presentedKey) else { return false }
        defaults.set(true, forKey: presentedKey)
        return microphone != .authorized || !accessibility
    }
}
