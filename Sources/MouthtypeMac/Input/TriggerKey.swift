import Carbon.HIToolbox
import Foundation

/// A bare function key that a foot pedal or macro key sends, which dictates like the keyboard shortcut. Off by default.
/// F19 isn't offered because the Fn remap uses it.
enum TriggerKey: String, CaseIterable, Sendable {
    case none, f13, f14, f15, f16, f17, f18, f20

    var keyCode: UInt16? {
        switch self {
        case .none: nil
        case .f13: UInt16(kVK_F13)
        case .f14: UInt16(kVK_F14)
        case .f15: UInt16(kVK_F15)
        case .f16: UInt16(kVK_F16)
        case .f17: UInt16(kVK_F17)
        case .f18: UInt16(kVK_F18)
        case .f20: UInt16(kVK_F20)
        }
    }

    var displayName: String { self == .none ? "None" : rawValue.uppercased() }
}

/// Local to this Mac: a settings file mustn't be able to arm a recording key.
enum TriggerKeyPreference {
    static let key = "triggerKey"

    static func current(_ defaults: UserDefaults = .standard) -> TriggerKey {
        guard let value = defaults.string(forKey: key), let trigger = TriggerKey(rawValue: value) else { return .none }
        return trigger
    }

    static func set(_ value: TriggerKey, in defaults: UserDefaults = .standard) {
        defaults.set(value.rawValue, forKey: key)
    }
}

/// What became of the chosen trigger key, for its Settings row.
enum TriggerKeyState: Equatable, Sendable {
    /// None is chosen, or nothing is listening.
    case off
    case listening
    /// The dictation shortcut is the same bare key.
    case clash
    /// macOS refused the registration.
    case refused
}
