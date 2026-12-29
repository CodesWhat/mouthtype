import AppKit
import SwiftUI

/// The Scratchpad window. Closing it keeps the text; the model holds it until the app quits.
@MainActor final class ScratchpadWindow: NSWindowController, NSWindowDelegate {
    let model: ScratchpadModel

    init(model: ScratchpadModel, shortcutName: @escaping @MainActor () -> String) {
        self.model = model
        let window = TranscribeNSWindow(
            contentRect: NSRect(origin: .zero, size: ScratchpadView.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Scratchpad"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = ScratchpadView.minimumSize
        window.isReleasedWhenClosed = false
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        let hosting = NSHostingView(rootView: ScratchpadView(model: model, shortcutName: shortcutName))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(ScratchpadView.size)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    /// Opens the window, or brings it forward, with the cursor in the editor.
    func present() {
        model.refreshReading()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        model.focusEditor()
    }

    func windowDidBecomeKey(_ notification: Notification) { model.refreshReading() }

    func windowWillClose(_ notification: Notification) { model.closed() }

    /// Asked when quitting would lose the text, or a take still on its way to it.
    static func quitAlert(hasText: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = hasText ? "Quit with text in the Scratchpad?" : "Quit while a dictation is on its way?"
        alert.informativeText =
            hasText ? "Scratchpad text isn\u{2019}t saved. Copy it first, or it\u{2019}s lost." : "It won\u{2019}t appear in the Scratchpad."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit")
        FileTranscriptionPanels.makeCancelDefault(alert)
        return alert
    }
}
