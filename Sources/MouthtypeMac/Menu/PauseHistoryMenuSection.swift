import AppKit

/// The Pause History item: checked while takes leave no text or audio behind. It stays checked until it is turned off.
@MainActor
final class PauseHistoryMenuSection: NSObject, MenuSection {
    private let isPaused: @MainActor () -> Bool
    private let setPaused: @MainActor (Bool) -> Void
    private let item = NSMenuItem(title: "Pause History", action: nil, keyEquivalent: "")

    var items: [NSMenuItem] { [item] }

    init(isPaused: @escaping @MainActor () -> Bool, setPaused: @escaping @MainActor (Bool) -> Void) {
        self.isPaused = isPaused
        self.setPaused = setPaused
        super.init()
        item.target = self
        item.action = #selector(toggle)
        item.toolTip = "While on, new takes keep no text or audio. Stats still count them."
        refresh()
    }

    func refresh() {
        item.state = isPaused() ? .on : .off
    }

    @objc private func toggle() {
        setPaused(!isPaused())
        refresh()
    }
}
