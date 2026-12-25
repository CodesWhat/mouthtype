import Carbon.HIToolbox
import MouthtypeCore
import MouthtypeTestSupport

@testable import MouthtypeMac

extension AppDelegate {
    /// An app delegate whose dictionary, phrases and custom transforms live in the scratch folder, not the user's.
    static func forTesting() -> AppDelegate {
        let folder = TestScratch.folder("app-delegate")
        let delegate = AppDelegate()
        delegate.dictionary = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        delegate.phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        delegate.customTransformStore = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        // Never the real grant or a real hot key.
        delegate.inputTrusted = { true }
        delegate.shortcuts = GlobalShortcuts(register: { _, _ in (noErr, OpaquePointer(bitPattern: 1)) }, unregister: { _ in })
        delegate.makeHotkeyService = {
            HotkeyService(options: $0, otherKeysHeld: { _ in false }, system: UntrustedSystem(), keys: FakeHotKeys(), escapeKeys: FakeHotKeys())
        }
        return delegate
    }
}
