import Foundation
import MouthtypeCore

/// "Switch tone by voice": whether a take that opens with "formal mode", "casual mode" or "very casual mode" is cleaned with
/// that tone. Kept in UserDefaults. Off by default.
struct SpokenToneSettings {
    enum Key {
        static let enabled = "spokenToneEnabled"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Key.enabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.enabled) }
    }

    /// The matcher a take is checked with, or nil while the setting is off.
    var spokenTone: SpokenTone? {
        enabled ? SpokenTone() : nil
    }
}
