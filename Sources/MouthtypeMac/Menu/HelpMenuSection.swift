import AppKit
import MouthtypeCore

@MainActor
final class HelpMenuSection: NSObject, MenuSection {
    static let instructions = """
        Allow Microphone and Accessibility access in System Settings.

        Click a text field, hold Fn and speak, then release to paste.

        For hands-free dictation, double-tap Fn or press Fn+Space. Tap Fn to stop. Press Esc to cancel; Undo stays available for 5 seconds.

        Speech is transcribed on this Mac. Models download when needed. Text history stays on this Mac. Audio cleanup at launch removes recordings past the age and size limits in Settings (90 days and 2 GB by default).
        """
    private let item = NSMenuItem(title: "How to Use Mouthtype…", action: nil, keyEquivalent: "")
    private let onShow: @MainActor () -> Void
    var items: [NSMenuItem] { [item] }

    init(onShow: @escaping @MainActor () -> Void = HelpMenuSection.showGuide) {
        self.onShow = onShow
        super.init()
        item.target = self
        item.action = #selector(show)
    }

    @objc private func show() { onShow() }

    /// What to do about a key macOS can't report without the grant. Setup's shortcut step says the same.
    static func needsAccessibility(_ key: String) -> String {
        "\(key) needs Accessibility. Pick a key with ⌘, ⌥ or ⌃, or a function key."
    }

    static func instructions(for shortcut: DictationShortcut?, mode: RecordingMode = .hold, copyOnly: Bool = false) -> String {
        let key = shortcut?.displayName ?? "Fn"
        var text = instructions.replacingOccurrences(of: "Fn", with: key)
        if mode == .toggle || shortcut?.isCapsLock == true {
            text = text.replacingOccurrences(of: "hold \(key) and speak, then release to paste", with: "press \(key) to start, speak, then press it again to stop and paste")
            if let paragraph = text.components(separatedBy: "\n\n").first(where: { $0.hasPrefix("For hands-free") }) {
                let detail =
                    shortcut?.isCapsLock == true
                    ? "Caps Lock uses a toggle, not a hold. Its system Caps Lock state may also change."
                    : "Recording stays on after you release the shortcut."
                text = text.replacingOccurrences(of: paragraph, with: "\(detail) Press Esc to cancel; Undo stays available for 5 seconds.")
            }
        }
        if shortcut?.keyCode == 49 { text = text.replacingOccurrences(of: " or press \(key)+Space", with: "") }
        if shortcut?.keyCode == 53 { text = text.replacingOccurrences(of: "Press Esc to cancel", with: "Use Cancel Dictation in the menu to cancel hands-free recording") }
        if copyOnly {
            for (pasting, copying) in [
                ("Microphone and Accessibility access in System Settings.", "Microphone access in System Settings. Accessibility adds pasting."),
                ("then release to paste", "release, then press ⌘V to paste"),
                ("then press it again to stop and paste", "press it again to stop, then press ⌘V to paste"),
                (" or press \(key)+Space", ""),
            ] { text = text.replacingOccurrences(of: pasting, with: copying) }
            // A key that can't work without the grant isn't one to tell them to press.
            if shortcut?.worksWithoutAccessibility != true {
                var paragraphs = text.components(separatedBy: "\n\n")
                let cancel = shortcut?.keyCode == 53 ? "Use Cancel Dictation in the menu to cancel hands-free recording" : "Press Esc to cancel"
                paragraphs[1] = needsAccessibility(key)
                paragraphs[2] = "\(cancel); Undo stays available for 5 seconds."
                text = paragraphs.joined(separator: "\n\n")
            }
        }
        return text
    }

    static func showGuide() { showGuide(copyOnly: false) }

    static func showGuide(copyOnly: Bool) {
        let alert = NSAlert()
        alert.messageText = "How to Use Mouthtype"
        alert.informativeText = instructions(for: ShortcutSettings.load(), mode: RecordingModePreference.current(), copyOnly: copyOnly)
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Microphone Settings")
        alert.addButton(withTitle: "Accessibility Settings")
        NSApp.activate()
        switch alert.runModal() {
        case .alertSecondButtonReturn: NSWorkspace.shared.open(MicrophoneAccess.settingsURL)
        case .alertThirdButtonReturn: NSWorkspace.shared.open(AccessibilityAccess.settingsURL)
        default: break
        }
    }
}
