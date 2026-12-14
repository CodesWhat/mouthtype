import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MouthtypeCore
import Testing

@testable import MouthtypeMac

@MainActor @Suite struct ToneShortcutTests {
    private func makeDefaults() -> (UserDefaults, () -> Void) {
        let name = "tone-shortcut-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    @Test func unsetByDefaultRegistersNothingAndStoresNothing() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        for tone in ToneShortcut.tones {
            #expect(ToneShortcut.current(tone, in: defaults) == .off)
            #expect(defaults.object(forKey: ToneShortcut.preferenceKey(tone)) == nil)
        }
        #expect(ToneShortcut.registrations(dictationShortcut: nil, in: defaults).isEmpty)
    }

    @Test func aChoiceIsStoredAndOffRemovesIt() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        ToneShortcut.set(.controlOptionCommand, tone: .casual, in: defaults)
        #expect(ToneShortcut.current(.casual, in: defaults) == .controlOptionCommand)
        #expect(ToneShortcut.current(.formal, in: defaults) == .off)
        let registered = ToneShortcut.registrations(dictationShortcut: nil, in: defaults)
        #expect(registered.map(\.tone) == [.casual])
        ToneShortcut.set(.off, tone: .casual, in: defaults)
        #expect(defaults.object(forKey: ToneShortcut.preferenceKey(.casual)) == nil)
    }

    @Test func settingsPersistThroughTheModel() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        var changes = 0
        let model = SettingsModel(defaults: defaults, onToneShortcutChanged: { changes += 1 })
        #expect(ToneShortcut.tones.allSatisfy { (model.toneShortcuts[$0] ?? .off) == .off })
        model.setToneShortcut(.controlOption, for: .formal)
        model.setToneShortcut(.controlOptionCommand, for: .veryCasual)
        #expect(changes == 2 && model.toneShortcutNotice == nil)
        let reloaded = SettingsModel(defaults: defaults)
        #expect(reloaded.toneShortcuts[.formal] == .controlOption)
        #expect(reloaded.toneShortcuts[.veryCasual] == .controlOptionCommand)
        #expect((reloaded.toneShortcuts[.casual] ?? .off) == .off)
    }

    @Test func noChoiceCollidesWithTheOtherGlobalShortcutsOrEachOther() {
        var seen: [GlobalShortcuts.Shortcut] = []
        for tone in ToneShortcut.tones {
            for choice in ToneShortcut.Choice.allCases {
                guard let combo = ToneShortcut.shortcut(choice, tone: tone) else { continue }
                #expect(combo != .pasteLast && combo != .copyLast)
                for edit in VoiceEditShortcut.allCases { #expect(combo != edit.shortcut) }
                #expect(!seen.contains(combo))
                seen.append(combo)
            }
        }
    }

    @Test func aCombinationTheDictationShortcutHoldsIsRejected() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        let main = DictationShortcut(
            keyCode: UInt16(kVK_ANSI_F), modifiers: CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue, keyName: "F")
        #expect(ToneShortcut.conflict(.controlOption, tone: .formal, dictationShortcut: main, in: defaults) != nil)
        #expect(ToneShortcut.conflict(.controlOptionCommand, tone: .formal, dictationShortcut: main, in: defaults) == nil)
        ToneShortcut.set(.controlOption, tone: .formal, in: defaults)
        #expect(ToneShortcut.registrations(dictationShortcut: main, in: defaults).isEmpty)
        #expect(ToneShortcut.registrations(dictationShortcut: nil, in: defaults).map(\.tone) == [.formal])
    }

    @Test func aCombinationThatStartsWithAModifierOnlyDictationShortcutIsRejected() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        let held = DictationShortcut(keyCode: 58, modifiers: CGEventFlags.maskControl.rawValue, keyName: "Option")
        #expect(ToneShortcut.conflict(.controlOption, tone: .formal, dictationShortcut: held, in: defaults) != nil)
        #expect(ToneShortcut.conflict(.controlOptionCommand, tone: .formal, dictationShortcut: held, in: defaults) != nil)
        ToneShortcut.set(.controlOption, tone: .formal, in: defaults)
        #expect(ToneShortcut.registrations(dictationShortcut: held, in: defaults).isEmpty)
        let fn = DictationShortcut(keyCode: 63, keyName: "Fn")
        #expect(ToneShortcut.conflict(.controlOption, tone: .formal, dictationShortcut: fn, in: defaults) == nil)
        let command = DictationShortcut(keyCode: 54, keyName: "Right Command")
        #expect(ToneShortcut.conflict(.controlOption, tone: .formal, dictationShortcut: command, in: defaults) == nil)
        #expect(ToneShortcut.conflict(.controlOptionCommand, tone: .formal, dictationShortcut: command, in: defaults) != nil)
    }

    @Test func aCombinationAnotherToneHoldsIsRejected() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        ToneShortcut.set(.controlOption, tone: .formal, in: defaults)
        let held = ToneShortcut.taken(excluding: .casual, dictationShortcut: nil, in: defaults)
        #expect(held.contains { $0.shortcut == ToneShortcut.shortcut(.controlOption, tone: .formal) })
        #expect(
            !ToneShortcut.taken(excluding: .formal, dictationShortcut: nil, in: defaults).contains {
                $0.shortcut == ToneShortcut.shortcut(.controlOption, tone: .formal)
            })
    }

    @Test func aRefusedChoiceIsNotSavedAndTheNoticeSaysWhy() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        let main = DictationShortcut(
            keyCode: UInt16(kVK_ANSI_C), modifiers: CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue, keyName: "C")
        #expect(ShortcutSettings.save(main, in: defaults))
        var changes = 0
        let model = SettingsModel(defaults: defaults, onToneShortcutChanged: { changes += 1 })
        model.setToneShortcut(.controlOption, for: .casual)
        #expect(model.toneShortcutNotice?.contains("dictation shortcut") == true)
        #expect(ToneShortcut.current(.casual, in: defaults) == .off && changes == 0)
        model.setToneShortcut(.controlOptionCommand, for: .casual)
        #expect(model.toneShortcutNotice == nil && changes == 1)
    }
}
