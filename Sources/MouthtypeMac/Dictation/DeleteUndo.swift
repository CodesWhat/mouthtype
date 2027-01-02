import Observation
import SwiftUI

/// What a delete took out, and how to put it back.
struct DeletedItem {
    let name: String
    /// Puts it back where it was. Nil once it is saved again, else why it couldn't be.
    let restore: @MainActor () -> String?
}

/// The one delete that can still be undone on the Dictionary or Transforms page. The next delete replaces it, and leaving the page or
/// `lifetime` passing drops it. After a failed Undo it stays until one of the first two, so a save that fails never loses the item.
@MainActor @Observable final class DeleteUndo {
    private(set) var item: DeletedItem?
    private(set) var failure: String?
    @ObservationIgnored var announcer: any Announcer = SystemAnnouncer()
    /// Tests change it.
    @ObservationIgnored var lifetime = Duration.seconds(8)
    @ObservationIgnored private var expiry: Task<Void, Never>?

    var message: String? { item.map { "Deleted \u{201C}\($0.name)\u{201D}" } }

    /// Offers Undo for a delete that worked. Nil, a delete that didn't, leaves the last offer alone.
    func show(_ deleted: DeletedItem?) {
        guard let deleted else { return }
        expiry?.cancel()
        item = deleted
        failure = nil
        announcer.announce("Deleted \u{201C}\(deleted.name)\u{201D}. Undo is available.")
        expiry = Task { [weak self, lifetime] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    func undo() {
        guard let item else { return }
        expiry?.cancel()
        guard let problem = item.restore() else { return dismiss() }
        let text = "Couldn\u{2019}t undo. \(problem)"
        failure = text
        announcer.announce(text)
    }

    func dismiss() {
        expiry?.cancel()
        expiry = nil
        item = nil
        failure = nil
    }
}

/// The "Deleted" line and its Undo, held at the foot of the page so it's in view however far the list is scrolled.
struct DeleteUndoBar: View {
    var undo: DeleteUndo

    var body: some View {
        if let message = undo.message {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Label(message, systemImage: "checkmark.circle").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Undo", action: undo.undo).buttonStyle(.designSecondary).fixedSize()
                        .accessibilityLabel("Undo: \(message)").accessibilityIdentifier("delete-undo")
                }
                if let failure = undo.failure { WordsErrorLine(text: failure) }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DesignPalette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DesignPalette.hair2, lineWidth: 1))
            .frame(maxWidth: DesignFrame.columnWidth)
            .padding(.horizontal, DesignFrame.margin).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(DesignPalette.panel)
            .accessibilityElement(children: .contain)
        }
    }
}
