import AppKit
import MouthtypeCore
import Observation
import SwiftUI

/// One person in a transcript, as the "Name speakers" sheet lists them.
struct TranscriptSpeaker: Equatable, Identifiable {
    let number: Int
    /// Nil while they are only a number.
    let name: String?
    /// The first thing they say, to tell who they are.
    let firstLine: String
    var id: Int { number }
}

/// What the sheet holds: the file and the transcript it was opened for, and what has been typed.
@MainActor @Observable
final class SpeakerNaming: Identifiable {
    let itemID: FileTranscriptionQueue.Item.ID
    let filename: String
    let transcriptRevision: Int
    let speakers: [TranscriptSpeaker]
    /// The name fields, by speaker number.
    var names: [Int: String]
    var isDirty: Bool { speakers.contains { names[$0.number, default: ""] != $0.name ?? "" } }

    init(itemID: FileTranscriptionQueue.Item.ID, filename: String, transcriptRevision: Int, speakers: [TranscriptSpeaker]) {
        self.itemID = itemID
        self.filename = filename
        self.transcriptRevision = transcriptRevision
        self.speakers = speakers
        names = Dictionary(uniqueKeysWithValues: speakers.map { ($0.number, $0.name ?? "") })
    }
}

/// The "Name speakers" sheet: each speaker with their first line and a name field.
struct SpeakerNamesSheet: View {
    private static let rowHeight: CGFloat = 66
    /// The cut goes through the fourth name field, so a list with more to scroll to doesn't look finished.
    private static let visibleRows: CGFloat = 3.25

    let queue: FileTranscriptionQueue
    @Bindable var naming: SpeakerNaming
    var close: () -> Void
    @FocusState private var focused: Int?
    /// True while an input method has marked text in the focused name field. Command-Return and Escape are its own then, as
    /// Tab is.
    @State private var composing = false
    /// A view in the sheet, to tell the sheet's window from the app's others.
    @State private var anchor = NSView()

    /// The focused name field's editor. The names are the only fields the sheet has.
    private var editor: NSTextView? {
        guard let editor = anchor.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
        return editor
    }
    private var editorHasMarkedText: Bool { editor?.hasMarkedText() == true }

    var body: some View {
        let blocker = queue.namingBlocker(naming)
        WordsSheet(
            title: "Name speakers", unsaved: naming.isDirty, closeIdentifier: "speaker-names-close", escapeCloses: !composing, close: close
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(naming.filename).font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                    .lineLimit(1).truncationMode(.middle).help(naming.filename)
                Text("One line, up to \(SpeakerName.maximumCharacters) characters. Leave a name empty to keep the number.")
                    .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize(horizontal: false, vertical: true)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(naming.speakers) { row($0).id($0.number) }
                    }
                }
                .frame(height: min(CGFloat(naming.speakers.count), Self.visibleRows) * Self.rowHeight)
                // The focused field sits in the middle where it can, so its neighbours are in view too.
                .onChange(of: focused) { _, number in if let number { proxy.scrollTo(number, anchor: .center) } }
            }
            if let blocker { WordsErrorLine(text: blocker).accessibilityIdentifier("speaker-names-blocked") }
            WordsSheetFooter(cancel: close) {
                Button("Save", action: save)
                    .disabled(blocker != nil).keyboardShortcut(composing ? nil : KeyboardShortcut(.return, modifiers: .command))
                    .accessibilityLabel("Save speaker names").accessibilityIdentifier("speaker-names-save")
            }
        }
        .onAppear { focused = naming.speakers.first?.number }
        .background(SheetAnchor(view: anchor))
        // Marking text and committing it both move the selection. Other text views' moves are none of the sheet's business.
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
            guard let editor, note.object as? NSTextView === editor else { return }
            composing = editor.hasMarkedText()
        }
    }

    private func save() {
        // A click on Save can land while text is still marked. Commit it, so what shows in the field is what is saved.
        if let editor, editor.hasMarkedText() {
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
            editor.didChangeText()
        }
        if queue.apply(naming) { close() }
    }

    private func row(_ speaker: TranscriptSpeaker) -> some View {
        let number = speaker.number
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("Speaker \(number)").font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                    .frame(width: 92, alignment: .leading).accessibilityHidden(true)
                TextField("Name", text: Binding(get: { naming.names[number, default: ""] }, set: { naming.names[number] = $0 }))
                    .textFieldStyle(.plain).font(DesignFont.sans(14)).focused($focused, equals: number)
                    .wordsField(focused: focused == number, minHeight: 30)
                    .accessibilityLabel("Name for Speaker \(number)").accessibilityHint("First line: \(speaker.firstLine)")
                    .accessibilityIdentifier("speaker-name-\(number)")
                    .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) {
                        editorHasMarkedText ? .ignored : step(from: number, back: $0.modifiers.contains(.shift))
                    }
            }
            Text(speaker.firstLine).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.ink2)
                .lineLimit(1).truncationMode(.tail).help(speaker.firstLine)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.rowHeight, alignment: .top)
    }

    /// Tab and Shift-Tab between the names. AppKit's own key loop passes over fields scrolled out of view, so it would leave
    /// the list after the ones that happen to show. At either end the key goes on as usual.
    private func step(from number: Int, back: Bool) -> KeyPress.Result {
        let numbers = naming.speakers.map(\.number)
        guard let index = numbers.firstIndex(of: number), numbers.indices.contains(index + (back ? -1 : 1)) else { return .ignored }
        focused = numbers[index + (back ? -1 : 1)]
        return .handled
    }
}

/// Puts `view` where the sheet is, so the sheet can ask it for its window.
private struct SheetAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
