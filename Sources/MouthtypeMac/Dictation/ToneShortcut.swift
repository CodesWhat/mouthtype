import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore

/// The optional global shortcut for each tone (Formal, Casual, Very casual). One press starts a take cleaned in that tone
/// and the next press of it, of another tone's shortcut, or of the dictation toggle ends it. A short list of
/// combinations per tone, like `VoiceEditShortcut`, so there is nothing to record. Unset by default.
enum ToneShortcut {
    enum Choice: String, CaseIterable {
        case off, controlOption, controlOptionCommand
    }

    static let tones: [StylePreset] = [.formal, .casual, .veryCasual]

    static func preferenceKey(_ tone: StylePreset) -> String { "toneShortcut.\(tone.rawValue)" }

    /// Each tone has its own key, so two tones can never share a combination.
    private static func key(for tone: StylePreset) -> (code: Int, label: String) {
        switch tone {
        case .formal: (kVK_ANSI_F, "F")
        case .veryCasual: (kVK_ANSI_V, "V")
        default: (kVK_ANSI_C, "C")
        }
    }

    static func displayName(_ choice: Choice, tone: StylePreset) -> String {
        switch choice {
        case .off: "Off"
        case .controlOption: "⌃⌥" + key(for: tone).label
        case .controlOptionCommand: "⌃⌥⌘" + key(for: tone).label
        }
    }

    static func shortcut(_ choice: Choice, tone: StylePreset) -> GlobalShortcuts.Shortcut? {
        let code = key(for: tone).code
        switch choice {
        case .off: return nil
        case .controlOption: return GlobalShortcuts.Shortcut(keyCode: code, modifiers: controlKey | optionKey)
        case .controlOptionCommand: return GlobalShortcuts.Shortcut(keyCode: code, modifiers: controlKey | optionKey | cmdKey)
        }
    }

    static func current(_ tone: StylePreset, in defaults: UserDefaults = .standard) -> Choice {
        defaults.string(forKey: preferenceKey(tone)).flatMap(Choice.init(rawValue:)) ?? .off
    }

    static func set(_ choice: Choice, tone: StylePreset, in defaults: UserDefaults = .standard) {
        if choice == .off {
            defaults.removeObject(forKey: preferenceKey(tone))
        } else {
            defaults.set(choice.rawValue, forKey: preferenceKey(tone))
        }
    }

    /// The combinations something else already holds, with a name for the message: Paste Last, Copy Last, Edit by voice,
    /// the dictation shortcut, every other tone's shortcut and the translate shortcut.
    static func taken(
        excluding tone: StylePreset, dictationShortcut: DictationShortcut?, in defaults: UserDefaults = .standard
    ) -> [(name: String, shortcut: GlobalShortcuts.Shortcut)] {
        var held = sharedHolders(dictationShortcut: dictationShortcut, in: defaults) + toneHolders(excluding: tone, in: defaults)
        if let combo = TranslateShortcut.shortcut(TranslateShortcut.current(defaults)) { held.append(("the translate shortcut", combo)) }
        return held
    }

    /// What every take-starting shortcut has to stay clear of.
    static func sharedHolders(
        dictationShortcut: DictationShortcut?, in defaults: UserDefaults
    ) -> [(name: String, shortcut: GlobalShortcuts.Shortcut)] {
        var held: [(name: String, shortcut: GlobalShortcuts.Shortcut)] = [
            ("Paste Last Take", .pasteLast), ("Copy Last Take", .copyLast),
        ]
        if let voiceEdit = VoiceEditShortcut.current(defaults).shortcut { held.append(("Edit by voice", voiceEdit)) }
        if let dictationShortcut, !dictationShortcut.isModifier, let combo = carbon(dictationShortcut) {
            held.append(("the dictation shortcut", combo))
        }
        return held
    }

    static func toneHolders(
        excluding tone: StylePreset?, in defaults: UserDefaults
    ) -> [(name: String, shortcut: GlobalShortcuts.Shortcut)] {
        tones.filter { $0 != tone }.compactMap { other in
            shortcut(current(other, in: defaults), tone: other).map { ("the \(other.title) tone shortcut", $0) }
        }
    }

    /// Why this choice can't be used, or nil when nothing else holds the combination.
    static func conflict(
        _ choice: Choice, tone: StylePreset, dictationShortcut: DictationShortcut?, in defaults: UserDefaults = .standard
    ) -> String? {
        guard let combo = shortcut(choice, tone: tone) else { return nil }
        return conflict(
            combo, named: displayName(choice, tone: tone), dictationShortcut: dictationShortcut,
            holders: taken(excluding: tone, dictationShortcut: dictationShortcut, in: defaults))
    }

    static func conflict(
        _ combo: GlobalShortcuts.Shortcut, named name: String, dictationShortcut: DictationShortcut?,
        holders: [(name: String, shortcut: GlobalShortcuts.Shortcut)]
    ) -> String? {
        // A modifier-only dictation shortcut starts a take as soon as its modifiers are down, before the letter key
        // lands, so a combination that begins with those modifiers would start an ordinary take instead.
        if let dictationShortcut, let prefix = modifierPrefix(of: dictationShortcut), combo.modifiers & prefix == prefix {
            return "\(name) starts with \(dictationShortcut.displayName), which starts a take first. Pick another."
        }
        guard let holder = holders.first(where: { $0.shortcut == combo }) else { return nil }
        return "\(name) is already \(holder.name). Pick another."
    }

    /// What to register now: each tone's saved combination that nothing else holds.
    static func registrations(
        dictationShortcut: DictationShortcut?, in defaults: UserDefaults = .standard
    ) -> [(tone: StylePreset, shortcut: GlobalShortcuts.Shortcut)] {
        tones.compactMap { tone in
            let choice = current(tone, in: defaults)
            guard let combo = shortcut(choice, tone: tone),
                conflict(choice, tone: tone, dictationShortcut: dictationShortcut, in: defaults) == nil
            else { return nil }
            return (tone, combo)
        }
    }

    private static func carbonModifiers(_ flags: UInt64) -> Int {
        let pairs: [(UInt64, Int)] = [
            (CGEventFlags.maskControl.rawValue, controlKey), (CGEventFlags.maskAlternate.rawValue, optionKey),
            (CGEventFlags.maskCommand.rawValue, cmdKey), (CGEventFlags.maskShift.rawValue, shiftKey),
        ]
        return pairs.reduce(0) { $0 | (flags & $1.0 != 0 ? $1.1 : 0) }
    }

    /// The modifiers a modifier-only dictation shortcut needs held, as Carbon flags. Nil for any other shortcut, and for one
    /// that needs Fn, which no tone combination includes.
    private static func modifierPrefix(of shortcut: DictationShortcut) -> Int? {
        guard shortcut.isModifier, shortcut.requiredFlags & CGEventFlags.maskSecondaryFn.rawValue == 0 else { return nil }
        return carbonModifiers(shortcut.requiredFlags)
    }

    /// The dictation shortcut as a Carbon combination, so the two can be compared.
    static func carbon(_ shortcut: DictationShortcut) -> GlobalShortcuts.Shortcut? {
        guard shortcut.modifiers & CGEventFlags.maskSecondaryFn.rawValue == 0 else { return nil }
        return GlobalShortcuts.Shortcut(keyCode: Int(shortcut.keyCode), modifiers: carbonModifiers(shortcut.modifiers))
    }
}
