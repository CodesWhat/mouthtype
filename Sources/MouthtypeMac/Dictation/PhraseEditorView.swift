import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MouthtypeCore

/// The Transforms page: three tabs over one list each. "When you say" holds the saved phrases, "On selected text" the menu bar
/// transforms and "Your transforms" the saved instructions. A row opens its sheet, so the draft, save, cancel and delete rules are
/// the editor's own.
struct PhraseEditorView: View {
    enum Tab: String, CaseIterable {
        case phrases, selected, yours

        var title: String {
            switch self {
            case .phrases: "When you say"
            case .selected: "On selected text"
            case .yours: "Your transforms"
            }
        }
    }

    @Bindable var editor: PhraseEditor
    /// The Thorough model's state, for the status on each AI transform. Nil where the page is built without a model, as in most tests.
    var transformModel: CleanupSelection?
    /// Where the optional Edit Selection by Voice shortcut lives. Nil where the page is built without settings, as in most tests.
    var settings: SettingsModel?
    /// The saved custom transforms. Nil where the page is built without a library, as in most tests.
    var customTransforms: CustomTransformEditor?
    /// The tab the page opens on. Renders set it.
    var startTab = Tab.phrases
    /// The last delete on any tab, while it can be undone. Tests pass their own.
    @State var undo = DeleteUndo()
    @State private var picked: Tab?
    @State private var sheetOpen = false
    /// True while the phrase sheet is on screen, which `sheetOpen` says before it is.
    @State private var sheetUp = false
    @State private var customSheetOpen = false

    private var tab: Tab { picked ?? startTab }
    private var tabs: [Tab] { Tab.allCases.filter { $0 != .yours || customTransforms != nil } }

    var body: some View {
        DesignPage(title: SettingsPage.transforms.headline, titleIdentifier: "transforms-title") {
            actions
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                tabBar.padding(.bottom, 16)
                switch tab {
                case .phrases: whenYouSay
                case .selected: onSelectedText
                case .yours:
                    if let customTransforms {
                        CustomTransformsList(editor: customTransforms, undo: undo, sheetOpen: $customSheetOpen)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { DeleteUndoBar(undo: undo) }
        .sheet(isPresented: $sheetOpen, onDismiss: { editor.cancel() }) {
            PhraseFormSheet(editor: editor, undo: undo) { sheetOpen = false }
                .onAppear { sheetUp = true }
                // `onDismiss` doesn't run when the page goes from under the sheet.
                .onDisappear {
                    sheetUp = false
                    editor.endEditing()
                }
        }
        .onDisappear {
            undo.dismiss()
            // The sheet's own doesn't run if the page goes before it's up.
            if !sheetUp { editor.endEditing() }
        }
    }

    @ViewBuilder private var actions: some View {
        switch tab {
        case .phrases:
            Button("Export CSV…") { exportCSV() }
                .buttonStyle(HomeQuietButtonStyle()).fixedSize()
                .disabled(editor.items.isEmpty || editor.loadFailed)
                .accessibilityLabel("Export phrases as CSV").accessibilityIdentifier("phrase-export-csv")
            Button {
                editor.newPhrase(); sheetOpen = true
            } label: {
                Label("New phrase", systemImage: "plus")
            }
            .buttonStyle(.designPrimaryLarge).fixedSize().disabled(editor.isDirty || editor.loadFailed)
            .accessibilityLabel("New phrase").accessibilityIdentifier("phrase-new")
        case .selected:
            EmptyView()
        case .yours:
            if let customTransforms {
                Button {
                    customTransforms.newTransform(); customSheetOpen = true
                } label: {
                    Label("New transform", systemImage: "plus")
                }
                .buttonStyle(.designPrimaryLarge).fixedSize()
                .disabled(customTransforms.isDirty || customTransforms.loadFailed || customTransforms.atLimit)
                .accessibilityLabel("New transform").accessibilityIdentifier("custom-transform-new")
            }
        }
    }

    private var tabBar: some View {
        HStack(spacing: 24) {
            ForEach(tabs, id: \.self) { item in
                Button {
                    picked = item
                } label: {
                    Text(item.title).font(DesignFont.sans(14.5, .medium))
                        .foregroundStyle(item == tab ? DesignPalette.ink : DesignPalette.sideGlyph)
                        .padding(.horizontal, 2).padding(.bottom, 12)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(item == tab ? DesignPalette.ink : Color.clear).frame(height: 2)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item == tab ? .isSelected : [])
                .accessibilityIdentifier("transforms-tab-" + item.rawValue)
            }
            Spacer(minLength: 0)
        }
        .background(alignment: .bottom) { DesignHairline() }
    }

    // MARK: When you say

    @ViewBuilder private var whenYouSay: some View {
        if let error = editor.error, !sheetOpen {
            HStack(alignment: .center, spacing: 10) {
                WordsErrorLine(text: error).frame(maxWidth: .infinity, alignment: .leading)
                Button("Reload phrases") { editor.reload() }.buttonStyle(.designSecondary)
            }
            .padding(.bottom, 12)
        }
        WordsIntro(text: "Matches the whole phrase, at every cleanup level except Off.").padding(.bottom, 16)
        if editor.items.isEmpty {
            WordsEmptyNote(
                text: "Nothing saved yet. Add an email address, a signature, or text you use often.", identifier: "phrase-list-empty")
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(editor.items.enumerated()), id: \.element.trigger) { index, phrase in
                    if index > 0 { DesignHairline() }
                    phraseRow(phrase)
                }
            }
            .wordsListBorder()
        }
    }

    private func phraseRow(_ phrase: Snippet) -> some View {
        let kind = Self.kindLabel(TransformKind.of(phrase))
        let result = Self.display(phrase.expansion)
        let edit = {
            editor.select(phrase)
            sheetOpen = true
        }
        return WordsRow { shown, focus in
            Button(action: edit) {
                HStack(spacing: 12) {
                    Text(phrase.trigger).font(DesignFont.mono(12.5)).foregroundStyle(DesignPalette.ink)
                        .lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DesignPalette.sel))
                        .frame(width: 190, alignment: .leading)
                    Text(result.text).font(result.placeholder ? DesignFont.sans(14.5).italic() : DesignFont.sans(14.5))
                        .foregroundStyle(result.placeholder ? DesignPalette.sideGlyph : DesignPalette.ink)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text(kind).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
                }
                .frame(minHeight: 53).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focused(focus, equals: 1).disabled(editor.isDirty)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Edit phrase \(phrase.trigger), \(kind.lowercased())")
            .accessibilityHint(phrase.expansion)
            .accessibilityAddTraits(.isButton)
            WordsRowActions(
                shown: shown, focus: focus, disabled: editor.isDirty || editor.loadFailed,
                deleteLabel: "Delete phrase \(phrase.trigger)", edit: edit, delete: { undo.show(editor.delete(phrase)) })
        }
    }

    /// The kind in sentence case: "Text", "3 lines".
    private static func kindLabel(_ kind: TransformKind) -> String {
        let lower = kind.title.lowercased()
        return lower.prefix(1).uppercased() + lower.dropFirst()
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "mouthtype-phrases.csv"
        panel.message = "Saves every phrase as trigger,expansion."
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            editor.exportCSV(to: url)
        }
        if let window = SettingsNSWindow.existing {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
    }

    /// What a row shows for the typed text. A body that is only a placeholder reads as a description in italics, and line breaks show as ⏎.
    static func display(_ expansion: String) -> (text: String, placeholder: Bool) {
        switch expansion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "{clipboard}": return ("Whatever you copied before you started talking", true)
        case "{date}": return ("Today\u{2019}s date, like \(Date.now.formatted(date: .abbreviated, time: .omitted))", true)
        default:
            let lines = expansion.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            return (lines.joined(separator: " \u{23CE} "), false)
        }
    }

    // MARK: On selected text

    private struct MenuTransform: Identifiable {
        let id: String
        let title: String
        let detail: String
        let usesModel: Bool
    }

    private static let menuTransforms = [
        MenuTransform(id: "cleanUp", title: "Clean up", detail: "Fillers and spoken commands out. Names and numbers untouched.", usesModel: false),
        MenuTransform(id: TextTransform.fixGrammar.rawValue, title: "Fix grammar", detail: "Grammar, spelling and punctuation. Your wording stays.", usesModel: true),
        MenuTransform(id: TextTransform.shorter.rawValue, title: "Make shorter", detail: "Cuts words that add nothing. Keeps every fact and name.", usesModel: true),
        MenuTransform(id: TextTransform.moreFormal.rawValue, title: "More formal", detail: "No slang, no contractions, complete sentences.", usesModel: true),
        MenuTransform(id: TextTransform.moreCasual.rawValue, title: "More casual", detail: "Contractions and plain words.", usesModel: true),
    ]

    /// Why the AI transforms can't run, or nil when the model is ready (or the page has no model to ask).
    private var unavailableReason: String? {
        transformModel?.transformModelStatus.unavailableReason
    }

    @ViewBuilder private var onSelectedText: some View {
        WordsIntro(
            text: "Choose Transform Selection from the menu bar. You review the result first."
                + (unavailableReason.map { " \($0)" } ?? "")
        )
        .padding(.bottom, 16)
        DesignList {
            ForEach(Self.menuTransforms) { transform in
                HStack(alignment: .center, spacing: 12) {
                    Text(transform.title).font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                        .fixedSize(horizontal: false, vertical: true).frame(width: 190, alignment: .leading)
                    Text(transform.detail).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    Text(status(transform)).font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize()
                }
                .designListRow()
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("transform-" + transform.id)
            }
        }
        if let settings { voiceEditShortcutRow(settings).padding(.top, 28) }
    }

    private func voiceEditShortcutRow(_ settings: SettingsModel) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit by voice shortcut").font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                Text("Optional. Edits the selected text from a spoken instruction. Also in the menu bar.")
                    .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DesignPopup(
                title: "Edit by voice shortcut",
                selection: Binding(
                    get: { settings.voiceEditShortcut.rawValue },
                    set: { if let value = VoiceEditShortcut(rawValue: $0) { settings.setVoiceEditShortcut(value) } }),
                choices: VoiceEditShortcut.allCases.map { DesignChoice($0.displayName, $0.rawValue) }, width: 164
            )
            .accessibilityIdentifier("settings-voice-edit-shortcut")
        }
    }

    private func status(_ transform: MenuTransform) -> String {
        if !transform.usesModel { return "No model, instant" }
        guard let status = transformModel?.transformModelStatus else { return "Needs Thorough" }
        return "Thorough, \(status.stateWord.lowercased())"
    }
}

/// The New phrase and Edit phrase sheet.
struct PhraseFormSheet: View {
    @Bindable var editor: PhraseEditor
    /// Where Delete puts its Undo: the page's, so it shows once the sheet is gone.
    let undo: DeleteUndo
    var close: () -> Void
    @State private var confirmDelete = false

    @FocusState private var focus: Field?
    private enum Field { case trigger, expansion }

    var body: some View {
        WordsSheet(
            title: editor.original == nil ? "New phrase" : "Edit phrase", unsaved: editor.isDirty,
            closeIdentifier: "phrase-close", escapeCloses: true, close: cancel
        ) {
            WordsField(label: "When you say", note: "Matches the whole phrase, any capitalization.") {
                TextField("For example, my work email", text: $editor.trigger).textFieldStyle(.plain)
                    .font(DesignFont.sans(14)).focused($focus, equals: .trigger)
                    .wordsField(focused: focus == .trigger)
                    .accessibilityLabel("When you say").accessibilityIdentifier("phrase-trigger")
            }
            WordsField(label: "Type instead") {
                TextEditor(text: $editor.expansion).scrollContentBackground(.hidden)
                    .font(DesignFont.mono(12.5)).lineSpacing(3).focused($focus, equals: .expansion)
                    .padding(.vertical, 6).frame(height: 96)
                    .wordsField(focused: focus == .expansion)
                    .accessibilityLabel("Type instead").accessibilityIdentifier("phrase-expansion")
                HStack(alignment: .center, spacing: 6) {
                    Button("+ Date") { editor.expansion += "{date}" }.buttonStyle(.designSecondary).fixedSize()
                        .accessibilityLabel("Insert date placeholder")
                    Button("+ Clipboard") { editor.expansion += "{clipboard}" }.buttonStyle(.designSecondary).fixedSize()
                        .accessibilityLabel("Insert clipboard placeholder")
                    Text("{date} becomes today\u{2019}s date; {clipboard} becomes whatever you copied before dictating.")
                        .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 4)
                }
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
        .confirmationDialog("Delete this phrase?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete phrase", role: .destructive) {
                deletePhrase()
            }
        } message: {
            Text("Your unsaved changes will be lost.")
        }
    }

    /// Unsaved edits would be lost for good, so they're the one case that asks.
    private func askOrDelete() {
        if editor.isDirty { confirmDelete = true } else { deletePhrase() }
    }

    private func deletePhrase() {
        undo.show(editor.delete())
        if editor.error == nil { close() }
    }

    private func cancel() {
        editor.cancel()
        close()
    }
}
