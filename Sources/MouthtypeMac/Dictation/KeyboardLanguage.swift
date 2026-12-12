import Carbon.HIToolbox
import Foundation
import MouthtypeCore

/// Where the current keyboard input source's languages come from. A protocol so tests don't depend on the machine's layout.
@MainActor
protocol KeyboardInputSourceReading {
    /// The language codes the current input source declares, most specific first. Empty when they can't be read.
    func languages() -> [String]
}

/// The Text Input Sources service. It has to be called on the main thread.
struct SystemKeyboardInputSource: KeyboardInputSourceReading {
    func languages() -> [String] {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages)
        else { return [] }
        return (Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as? [String]) ?? []
    }
}

/// "Match keyboard language": off by default. When on, a take starts in the language of the keyboard layout in use, if the
/// engine supports it. The saved language setting is never changed.
enum MatchKeyboardLanguageSetting {
    static let key = "matchKeyboardLanguage"
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key) }
    static func set(_ enabled: Bool, in defaults: UserDefaults = .standard) { defaults.set(enabled, forKey: key) }
}

struct KeyboardLanguageMatcher {
    var isEnabled: @MainActor () -> Bool = { MatchKeyboardLanguageSetting.isEnabled() }
    var reader: any KeyboardInputSourceReading = SystemKeyboardInputSource()

    /// The supported language for the keyboard's primary language, nil when the setting is off, the input source declares
    /// none, or its primary language isn't one Mouthtype transcribes.
    @MainActor func language() -> DictationLanguage? {
        guard isEnabled(), let primary = reader.languages().first else { return nil }
        return DictationLanguage(code: primary)
    }
}
