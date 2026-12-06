import SwiftUI
import MouthtypeCore

/// The "Your transforms" card on the Transforms page: one row per saved instruction and a New row. A row opens the same kind
/// of sheet the phrases use, so save, cancel and delete follow the editor's rules.
struct CustomTransformsSection: View {
    @Bindable var editor: CustomTransformEditor
    @State private var sheetOpen = false

    var body: some View {
        DesignSection(
            eyebrow: "Your transforms \u{00B7} from the menu bar",
            footer: "Each one appears in Transform Selection and runs on the Thorough model. You review the result before anything is replaced."
        ) {
            if let error = editor.error, editor.loadFailed {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(DesignPalette.danger)
                        .font(DesignFont.sans(DesignFont.detail)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Reload") { editor.reload() }.buttonStyle(.designSecondary).accessibilityLabel("Reload your transforms")
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            ForEach(editor.items) { transform in row(transform) }
            addRow
        }
        .sheet(isPresented: $sheetOpen, onDismiss: { editor.cancel() }) {
            CustomTransformSheet(editor: editor) { sheetOpen = false }
        }
    }

    private func row(_ transform: CustomTransform) -> some View {
        Button {
            editor.select(transform)
            sheetOpen = true
        } label: {
            HStack(spacing: 12) {
                Text(transform.name).font(DesignFont.sans(DesignFont.body, .medium)).foregroundStyle(DesignPalette.ink)
                    .lineLimit(1).frame(width: 150, alignment: .leading)
                Text(transform.instruction).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignPalette.ink3)
                    .frame(width: 12).accessibilityHidden(true)
            }
            .padding(.leading, 14).padding(.trailing, 12).frame(height: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(editor.isDirty)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Edit transform \(transform.name)")
        .accessibilityHint(transform.instruction)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("custom-transform-row")
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            if editor.items.isEmpty && !editor.loadFailed {
                Text("Nothing saved yet. Try \u{201C}Turn this into a bullet list\u{201D} or \u{201C}Translate to Spanish\u{201D}.")
                    .font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.ink2)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
            }
            HStack(spacing: 8) {
                Button {
                    editor.newTransform(); sheetOpen = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundStyle(DesignPalette.accentText)
                            .frame(width: 24, height: 24).background(RoundedRectangle(cornerRadius: 6).fill(DesignPalette.accentSoft))
                            .accessibilityHidden(true)
                        Text("New custom transform").font(DesignFont.sans(DesignFont.body, .medium)).foregroundStyle(DesignPalette.accentText)
                    }
                    .padding(.leading, 6).padding(.trailing, 10).frame(height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(editor.isDirty || editor.loadFailed || editor.atLimit)
                .accessibilityLabel("New custom transform").accessibilityIdentifier("custom-transform-new")
                Spacer(minLength: 8)
                if editor.atLimit {
                    Text("Up to \(CustomTransform.maxCount) transforms.")
                        .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3).padding(.trailing, 6)
                }
            }
            .padding(.leading, 8).padding(.trailing, 10).padding(.vertical, 5)
        }
    }
}

/// The New custom transform and Edit custom transform sheet.
struct CustomTransformSheet: View {
    @Bindable var editor: CustomTransformEditor
    var close: () -> Void
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(editor.original == nil ? "New custom transform" : "Edit custom transform").designEyebrow()
                Spacer()
                if editor.isDirty { Text("Unsaved changes").font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2) }
                DesignCloseButton(label: "Close without saving") {
                    editor.cancel(); close()
                }
                .keyboardShortcut(.cancelAction).accessibilityIdentifier("custom-transform-close")
            }
            Text("Write your own.").font(DesignFont.serif(24)).foregroundStyle(DesignPalette.ink)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").font(DesignFont.sans(DesignFont.detail, .medium)).foregroundStyle(DesignPalette.ink)
                TextField("For example, Bullet list", text: $editor.name).textFieldStyle(.plain)
                    .font(DesignFont.sans(14)).padding(.horizontal, 12).frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
                    .accessibilityLabel("Name").accessibilityIdentifier("custom-transform-name")
                Text("Shown in the Transform Selection menu and panel. Up to \(CustomTransform.maxNameLength) characters.")
                    .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Instruction").font(DesignFont.sans(DesignFont.detail, .medium)).foregroundStyle(DesignPalette.ink)
                TextEditor(text: $editor.instruction).scrollContentBackground(.hidden)
                    .font(DesignFont.sans(13)).lineSpacing(3).padding(6).frame(height: 96)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignPalette.hair, lineWidth: 1))
                    .accessibilityLabel("Instruction").accessibilityIdentifier("custom-transform-instruction")
                Text("What to do to the selected text, like \u{201C}Turn this into a bullet list.\u{201D} Up to \(CustomTransform.maxInstructionLength) characters.")
                    .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = editor.error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(DesignPalette.danger)
                    .font(DesignFont.sans(DesignFont.detail)).fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 20)
        .frame(width: 520)
        .background(DesignPalette.bg)
        .confirmationDialog("Delete this transform?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Transform", role: .destructive) {
                editor.delete(); if editor.error == nil { close() }
            }
        } message: {
            Text("Your other custom transforms will stay.")
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if editor.original != nil {
                Button("Delete", role: .destructive) { confirmDelete = true }.buttonStyle(.designSecondary)
                    .disabled(editor.isDirty || editor.loadFailed)
            }
            Text("\u{2318}\u{21A9} SAVES \u{00B7} ESC CANCELS").designEyebrow().fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Cancel") {
                editor.cancel(); close()
            }.buttonStyle(.designSecondary)
            Button("Save") {
                editor.save(); if editor.error == nil && !editor.isDirty { close() }
            }
            .buttonStyle(.designPrimary).disabled(!editor.canSave)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }
}
