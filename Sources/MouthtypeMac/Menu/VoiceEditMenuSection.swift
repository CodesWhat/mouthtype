import AppKit

enum VoiceEditMode: String, CaseIterable {
    case selection = "Edit Selection by Voice"
    case lastTake = "Edit Last Take by Voice"
    case draft = "Draft by Voice"
}

@MainActor final class VoiceEditMenuSection: NSObject, MenuSection {
    private let open: @MainActor (VoiceEditMode) -> Void
    private(set) var items: [NSMenuItem] = []

    init(open: @escaping @MainActor (VoiceEditMode) -> Void) {
        self.open = open
        super.init()
        items = VoiceEditMode.allCases.map { mode in
            let item = NSMenuItem(title: mode.rawValue, action: #selector(run(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode
            return item
        }
    }

    @objc private func run(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? VoiceEditMode { open(mode) }
    }
}

/// The menu item and the shortcut both read and replace the selection through Accessibility, so without it they say why
/// nothing opened instead of doing nothing.
enum VoiceEditAccess {
    static let deniedMessage = PillMessage("Accessibility access needed", detail: "Allow it in System Settings", isError: true)

    @MainActor static func open(trusted: Bool, present: () -> Void, refuse: (PillMessage) -> Void) {
        if trusted { present() } else { refuse(deniedMessage) }
    }
}
