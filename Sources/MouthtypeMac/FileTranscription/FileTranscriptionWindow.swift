import AppKit
import SwiftUI

/// The Transcribe Audio File window. It is its own window because the menu bar opens it when no Mouthtype window is up.
/// Closing it cancels the running file, pauses the queue, stops notes being made and drops meetings still being looked up; the choose and save panels and the clear question attach to it.
@MainActor final class FileTranscriptionWindow: NSWindowController, NSWindowDelegate {
    let queue: FileTranscriptionQueue
    /// A replace question and where its answer goes.
    private struct Question {
        let alert: NSAlert
        let answer: @MainActor (Bool) -> Void
    }
    /// The replace questions that are up, or waiting for another sheet to go.
    private var questions: [Question] = []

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
                remove: { [weak self] id in FileTranscriptionPanels.remove(id, queue: queue, over: self?.window) },
                makeNotes: { FileTranscriptionPanels.makeNotes(queue: queue) },
                deleteMeeting: { [weak self] in FileTranscriptionPanels.deleteMeeting(queue: queue, over: self?.window) }))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(FileTranscriptionView.size)
        window.delegate = self
        window.center()
        queue.askToReplace = { [weak self] filenames, hasNotes, hasNames, answer in
            guard let self, let window = self.window else { return answer(false) }
            let alert = FileTranscriptionPanels.replaceAlert(filenames, hasNotes: hasNotes, hasNames: hasNames)
            questions.append(Question(alert: alert, answer: answer))
            // AppKit holds it back while another sheet is up.
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.settle(alert, replace: response == .alertSecondButtonReturn)
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    /// Opens the window, or brings it forward if it is already up.
    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Answers a question the first time it is settled, and never again.
    private func settle(_ alert: NSAlert, replace: Bool) {
        guard let index = questions.firstIndex(where: { $0.alert === alert }) else { return }
        questions.remove(at: index).answer(replace)
    }

    func windowWillClose(_ notification: Notification) {
        // An open question counts as Cancel. It is answered here, as AppKit doesn't say that the handler of a sheet still
        // waiting behind another is run.
        for question in questions {
            settle(question.alert, replace: false)
            window?.endSheet(question.alert.window)
        }
        // Only the app can close the window under the names sheet, which would otherwise come back with it.
        queue.openNaming = nil
        // A meeting still being read from disk would otherwise start transcribing with the window gone.
        queue.windowClosed()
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
