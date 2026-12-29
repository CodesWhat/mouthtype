import AppKit
import SwiftUI

/// The Transcribe Audio File window. It is its own window because the menu bar opens it when no Mouthtype window is up.
/// Closing it cancels the running file, pauses the queue and stops notes being made; the choose and save panels and the clear question attach to it.
@MainActor final class FileTranscriptionWindow: NSWindowController, NSWindowDelegate {
    let queue: FileTranscriptionQueue

    init(queue: FileTranscriptionQueue) {
        self.queue = queue
        let window = TranscribeNSWindow(
            contentRect: NSRect(origin: .zero, size: FileTranscriptionView.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Transcribe File"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = FileTranscriptionView.minimumSize
        window.isReleasedWhenClosed = false
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        let hosting = NSHostingView(
            rootView: FileTranscriptionView(
                queue: queue,
                choose: { [weak self] in FileTranscriptionPanels.chooseFiles(queue: queue, over: self?.window) },
                save: { [weak self] in
                    guard let model = queue.shown?.model else { return }
                    FileTranscriptionPanels.saveText(model: model, over: self?.window)
                },
                saveAll: { [weak self] in FileTranscriptionPanels.saveAll(queue: queue, over: self?.window) },
                clearFinished: { [weak self] in FileTranscriptionPanels.clearFinished(queue: queue, over: self?.window) },
                makeNotes: { FileTranscriptionPanels.makeNotes(queue: queue) },
                deleteMeeting: { [weak self] in FileTranscriptionPanels.deleteMeeting(queue: queue, over: self?.window) }))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(FileTranscriptionView.size)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    /// Opens the window, or brings it forward if it is already up.
    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        queue.cancel()
        queue.cancelNotes()
    }
}

/// The app runs without a main menu, so nothing supplies Cmd-W; handle it here.
final class TranscribeNSWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown, flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
