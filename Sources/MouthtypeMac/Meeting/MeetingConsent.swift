import AppKit

/// The question before every recording. The answer is never remembered.
@MainActor enum MeetingConsent {
    static let title = "Record this meeting?"
    static let warning =
        "Mouthtype will record your microphone and everything this Mac plays. Make sure everyone knows they\u{2019}re being recorded. In some places they have to agree first."
    static let kept = "The recording and its transcript stay on this Mac until you delete them."

    static let keptWhilePaused =
        "The recording stays on this Mac until you delete it. History is paused, so its transcript won\u{2019}t be saved."

    /// Return and Escape both cancel, so Record takes a click.
    static func alert(historyPaused: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = warning + "\n\n" + (historyPaused ? keptWhilePaused : kept)
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Record")
        FileTranscriptionPanels.makeCancelDefault(alert)
        return alert
    }

    static func ask(historyPaused: Bool) -> Bool {
        NSApp.activate()
        return alert(historyPaused: historyPaused).runModal() == .alertSecondButtonReturn
    }
}
