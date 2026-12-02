import AppKit
import MouthtypeCore

/// The Language submenu: Auto-detect, the Mac's candidate languages and the current explicit choice, with a check on
/// the saved setting. Picks go through the same setter as the Settings picker, and are disabled while a take runs.
@MainActor
final class LanguageMenuSection: NSObject, MenuSection, NSMenuDelegate {
    private let current: @MainActor () -> DictationLanguageSetting
    private let candidates: @MainActor () -> [DictationLanguage]
    private let select: @MainActor (DictationLanguageSetting) -> Void
    private let isBusy: @MainActor () -> Bool
    private let openSettings: @MainActor () -> Void
    private let parent = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
    private let submenu = NSMenu(title: "Language")

    var items: [NSMenuItem] { [parent] }

    init(
        current: @escaping @MainActor () -> DictationLanguageSetting,
        candidates: @escaping @MainActor () -> [DictationLanguage] = { DictationLanguageSetting.candidates() },
        select: @escaping @MainActor (DictationLanguageSetting) -> Void,
        isBusy: @escaping @MainActor () -> Bool,
        openSettings: @escaping @MainActor () -> Void
    ) {
        self.current = current
        self.candidates = candidates
        self.select = select
        self.isBusy = isBusy
        self.openSettings = openSettings
        super.init()
        submenu.autoenablesItems = false
        submenu.delegate = self
        parent.submenu = submenu
        refresh()
    }

    func refresh() {
        let saved = current()
        let busy = isBusy()
        var settings: [DictationLanguageSetting] = [.auto] + candidates().map { .explicit($0) }
        if !settings.contains(saved) { settings.append(saved) }
        submenu.removeAllItems()
        for setting in settings {
            let item = NSMenuItem(title: Self.title(for: setting), action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = setting.pickerValue
            item.state = setting == saved ? .on : .off
            item.isEnabled = !busy
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let more = NSMenuItem(title: "More Languages\u{2026}", action: #selector(showSettings), keyEquivalent: "")
        more.target = self
        more.isEnabled = !busy
        submenu.addItem(more)
    }

    static func title(for setting: DictationLanguageSetting) -> String {
        switch setting {
        case .auto: "Auto-detect"
        case let .explicit(language): language.englishName
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard !isBusy(), let value = sender.representedObject as? String,
            let setting = DictationLanguageSetting(pickerValue: value)
        else { return }
        select(setting)
        refresh()
    }

    @objc private func showSettings() {
        guard !isBusy() else { return }
        openSettings()
    }

    /// The submenu rebuilds itself each time it opens, so enablement follows the live busy state, not the one the last
    /// `refresh` saw.
    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }
}
