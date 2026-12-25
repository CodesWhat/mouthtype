import Carbon.HIToolbox
import FnRemapKit
import MouthtypeCore
import MouthtypeTestSupport

@testable import MouthtypeMac

final class FakeKeyMapping: KeyMappingStore {
    var mapping: [FnRemapMapping.Entry]?
    func read() throws -> [FnRemapMapping.Entry]? { mapping }
    func write(_ mapping: [FnRemapMapping.Entry]) -> Bool {
        self.mapping = mapping
        return true
    }
}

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
        // Never the real keyboard mapping.
        delegate.remapCoordinator = FnRemapCoordinator(
            remap: FnRemap(store: FakeKeyMapping(), defaults: TestDefaults.make("app-delegate-remap")),
            preferences: TestDefaults.make("app-delegate-remap-prefs"))
        delegate.shortcuts = GlobalShortcuts(register: { _, _ in (noErr, OpaquePointer(bitPattern: 1)) }, unregister: { _ in })
        delegate.makeHotkeyService = {
            HotkeyService(options: $0, otherKeysHeld: { _ in false }, system: UntrustedSystem(), keys: FakeHotKeys(), escapeKeys: FakeHotKeys())
        }
        return delegate
    }
}
