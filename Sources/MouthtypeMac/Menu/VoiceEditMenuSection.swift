import AppKit

/// The Edit Selection by Voice command. It is only ever started from this item or the optional shortcut, never from
/// ordinary dictation. It stays enabled; the flow itself refuses with a plain reason when there is nothing to edit.
@MainActor final class VoiceEditMenuSection: NSObject, MenuSection {
    static let title = "Edit Selection by Voice"
    private let open: @MainActor () -> Void
    private let item = NSMenuItem(title: VoiceEditMenuSection.title, action: nil, keyEquivalent: "")
    var items: [NSMenuItem] { [item] }

    init(open: @escaping @MainActor () -> Void) {
        self.open = open
        super.init()
        item.target = self
        item.action = #selector(run)
    }

    @objc private func run() { open() }
}

/// The menu item and the shortcut both read and replace the selection through Accessibility, so without it they say why
/// nothing opened instead of doing nothing.
enum VoiceEditAccess {
    static let deniedMessage = PillMessage("Accessibility access needed", detail: "Allow it in System Settings", isError: true)

    @MainActor static func open(trusted: Bool, present: () -> Void, refuse: (PillMessage) -> Void) {
        if trusted { present() } else { refuse(deniedMessage) }
    }
}
