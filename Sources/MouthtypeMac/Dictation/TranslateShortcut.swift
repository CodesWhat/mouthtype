import Carbon.HIToolbox
import Foundation
import MouthtypeCore

/// The optional global shortcut that starts a take translated before delivery, and the language it goes into. The next
/// press of it, of a tone shortcut, or of the dictation toggle ends the take. Unset by default.
enum TranslateShortcut {
    typealias Choice = ToneShortcut.Choice

    static let preferenceKey = "translateShortcut"
    static let targetKey = "translateTargetLanguage"

    static func displayName(_ choice: Choice) -> String {
        switch choice {
        case .off: "Off"
        case .controlOption: "⌃⌥T"
        case .controlOptionCommand: "⌃⌥⌘T"
        }
    }

    static func shortcut(_ choice: Choice) -> GlobalShortcuts.Shortcut? {
        switch choice {
        case .off: nil
        case .controlOption: GlobalShortcuts.Shortcut(keyCode: kVK_ANSI_T, modifiers: controlKey | optionKey)
        case .controlOptionCommand: GlobalShortcuts.Shortcut(keyCode: kVK_ANSI_T, modifiers: controlKey | optionKey | cmdKey)
        }
    }

    static func current(_ defaults: UserDefaults = .standard) -> Choice {
        defaults.string(forKey: preferenceKey).flatMap(Choice.init(rawValue:)) ?? .off
    }

    static func set(_ choice: Choice, in defaults: UserDefaults = .standard) {
        if choice == .off { defaults.removeObject(forKey: preferenceKey) } else { defaults.set(choice.rawValue, forKey: preferenceKey) }
    }

    /// The saved target language as a BCP 47 identifier, nil until one is chosen.
    static func targetIdentifier(_ defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: targetKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func target(_ defaults: UserDefaults = .standard) -> Locale.Language? {
        targetIdentifier(defaults).map { Locale.Language(identifier: $0) }
    }

    static func setTarget(_ identifier: String?, in defaults: UserDefaults = .standard) {
        if let identifier, !identifier.isEmpty {
            defaults.set(identifier, forKey: targetKey)
        } else {
            defaults.removeObject(forKey: targetKey)
        }
    }

    /// The combinations something else already holds, every tone's shortcut included.
    static func taken(
        dictationShortcut: DictationShortcut?, in defaults: UserDefaults = .standard
    ) -> [(name: String, shortcut: GlobalShortcuts.Shortcut)] {
        ToneShortcut.sharedHolders(dictationShortcut: dictationShortcut, in: defaults)
            + ToneShortcut.toneHolders(excluding: nil, in: defaults)
    }

    /// Why this choice can't be used, or nil when nothing else holds the combination.
    static func conflict(_ choice: Choice, dictationShortcut: DictationShortcut?, in defaults: UserDefaults = .standard) -> String? {
        guard let combo = shortcut(choice) else { return nil }
        return ToneShortcut.conflict(
            combo, named: displayName(choice), dictationShortcut: dictationShortcut,
            holders: taken(dictationShortcut: dictationShortcut, in: defaults))
    }

    /// What to register now: the saved combination, once a language is chosen too and nothing else holds it.
    static func registration(dictationShortcut: DictationShortcut?, in defaults: UserDefaults = .standard) -> GlobalShortcuts.Shortcut? {
        let choice = current(defaults)
        guard targetIdentifier(defaults) != nil, conflict(choice, dictationShortcut: dictationShortcut, in: defaults) == nil else {
            return nil
        }
        return shortcut(choice)
    }
}
