import SwiftUI
import MouthtypeCore

/// The "Your transforms" tab: one row per saved instruction. A row opens the same kind of sheet the phrases use, so save, cancel
/// and delete follow the editor's rules. The page's title row holds New transform and sets `sheetOpen`.
struct CustomTransformsList: View {
    @Bindable var editor: CustomTransformEditor
    var undo: DeleteUndo
    @Binding var sheetOpen: Bool
    @State private var sheetUp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = editor.error, !sheetOpen {
                HStack(alignment: .center, spacing: 10) {
                    WordsErrorLine(text: error).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Reload") { editor.reload() }.buttonStyle(.designSecondary).accessibilityLabel("Reload your transforms")
                }
                .padding(.bottom, 12)
            }
            WordsIntro(text: "Each runs on the Thorough model from Transform Selection. You review the result first.")
                .padding(.bottom, 16)
            if !editor.items.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(Array(editor.items.enumerated()), id: \.element.id) { index, transform in
                        if index > 0 { DesignHairline() }
                        row(transform)
                    }
                }
                .wordsListBorder()
            } else if !editor.loadFailed {
                WordsEmptyNote(
                    text: "Nothing saved yet. Try \u{201C}Turn this into a bullet list\u{201D} or \u{201C}Translate to Spanish\u{201D}.",
                    identifier: "custom-transform-list-empty")
            }
            if editor.atLimit {
                Text("Up to \(CustomTransform.maxCount) transforms.")
                    .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).padding(.top, 12)
            }
        }
        .sheet(isPresented: $sheetOpen, onDismiss: { editor.cancel() }) {
            CustomTransformSheet(editor: editor, undo: undo) { sheetOpen = false }
                .onAppear { sheetUp = true }
                .onDisappear {
                    sheetUp = false
                    editor.endEditing()
                }
        }
        // A list that goes before its sheet is up gets no `onDisappear` from the sheet. The parent keeps `sheetOpen`, so it's shut
        // too, or coming back would open a sheet over an editor that isn't editing.
        .onDisappear {
            guard !sheetUp else { return }
            sheetOpen = false
            editor.endEditing()
        }
    }

    private func row(_ transform: CustomTransform) -> some View {
        let edit = {
            editor.select(transform)
            sheetOpen = true
        }
        return WordsRow { _, focus in
            Button(action: edit) {
                HStack(spacing: 12) {
                    Text(transform.name).font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                        .lineLimit(1).frame(width: 190, alignment: .leading)
                    Text(transform.instruction).font(DesignFont.sans(14.5)).foregroundStyle(DesignPalette.ink)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 53).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focused(focus, equals: 1).disabled(editor.isDirty)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Edit transform \(transform.name)")
            .accessibilityHint(transform.instruction)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("custom-transform-row")
            WordsRowMenu(label: "Actions for \(transform.name)") {
                Button("Edit", action: edit)
                Button("Delete transform \(transform.name)", role: .destructive) { undo.show(editor.delete(transform)) }
            }
            .focused(focus, equals: 2)
            .disabled(editor.isDirty || editor.loadFailed)
        }
    }
}

/// The New transform and Edit transform sheet for a custom transform.
struct CustomTransformSheet: View {
    @Bindable var editor: CustomTransformEditor
    /// Where Delete puts its Undo: the page's, so it shows once the sheet is gone.
    let undo: DeleteUndo
    var close: () -> Void
    @State private var confirmDelete = false

    @FocusState private var focus: Field?
    private enum Field { case name, instruction }

    var body: some View {
        WordsSheet(
            title: editor.original == nil ? "New transform" : "Edit transform", unsaved: editor.isDirty,
            closeIdentifier: "custom-transform-close", escapeCloses: true, close: cancel
        ) {
            WordsField(label: "Name", note: "Shown in the Transform Selection menu and panel. Up to \(CustomTransform.maxNameLength) characters.") {
                TextField("For example, Bullet list", text: $editor.name).textFieldStyle(.plain)
                    .font(DesignFont.sans(14)).focused($focus, equals: .name)
                    .wordsField(focused: focus == .name)
                    .accessibilityLabel("Name").accessibilityIdentifier("custom-transform-name")
            }
            WordsField(
                label: "Instruction",
                note: "What to do to the selected text, like \u{201C}Turn this into a bullet list.\u{201D} Up to \(CustomTransform.maxInstructionLength) characters."
            ) {
                TextEditor(text: $editor.instruction).scrollContentBackground(.hidden)
                    .font(DesignFont.sans(14)).lineSpacing(3).focused($focus, equals: .instruction)
                    .padding(.vertical, 6).frame(height: 96)
                    .wordsField(focused: focus == .instruction)
                    .accessibilityLabel("Instruction").accessibilityIdentifier("custom-transform-instruction")
            }
            if let error = editor.error { WordsErrorLine(text: error) }
            WordsSheetFooter(
                delete: editor.original == nil ? nil : { askOrDelete() },
                deleteDisabled: editor.loadFailed, cancel: cancel
            ) {
                Button("Save") {
                    editor.save(); if editor.error == nil && !editor.isDirty { close() }
                }
                .disabled(!editor.canSave)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .confirmationDialog("Delete this transform?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete transform", role: .destructive) {
                deleteTransform()
            }
        } message: {
            Text("Your unsaved changes will be lost.")
        }
    }

    /// Unsaved edits would be lost for good, so they're the one case that asks.
    private func askOrDelete() {
        if editor.isDirty { confirmDelete = true } else { deleteTransform() }
    }

    private func deleteTransform() {
        undo.show(editor.delete())
        if editor.error == nil { close() }
    }

    private func cancel() {
        editor.cancel()
        close()
    }
}
