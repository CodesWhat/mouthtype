import Foundation

/// The user chose in Setup to go on without Accessibility. Read it through `SettingsDiagnostics.copyOnly`, which also asks
/// for the grant. Not part of a settings file.
enum CopyOnlyPreference {
    static let key = "goOnWithoutAccessibility"

    static func isChosen(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key) }

    static func set(_ chosen: Bool, in defaults: UserDefaults = .standard) {
        if chosen { defaults.set(true, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}
