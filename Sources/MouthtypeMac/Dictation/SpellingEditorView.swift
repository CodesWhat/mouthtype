import AppKit
import MouthtypeCore
import SwiftUI
import UniformTypeIdentifiers

/// Whether SwiftUI has taken in that the search field holds focus. It answers Escape only from then on.
struct SearchFocused: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// The Dictionary page: the title row with Import, More and New word, then suggestions, the word count with search, and the saved
/// words in one bordered list. New word and Edit word open as a sheet.
struct SpellingEditorView: View {
    @Bindable var editor: SpellingEditor
    var suggestions: SpellingSuggestionsModel
    var expandFirstSuggestion = false
    var revealAdvanced: (() -> Void)?
    /// Renders set this to open the page searching, which otherwise starts from the search button.
    var startQuery: String?
    /// The last delete, while it can be undone. Tests pass their own.
    @State var undo = DeleteUndo()
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        DesignPage(title: SettingsPage.dictionary.headline, titleIdentifier: "dictionary-title") {
            actions
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                SpellingSuggestionsSection(model: suggestions, editor: editor, expandFirst: expandFirstSuggestion)
                library
                footer
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { DeleteUndoBar(undo: undo) }
        .sheet(isPresented: Binding(get: { editor.isEditing }, set: { if !$0 { editor.cancel() } })) {
            wordSheet(undo: undo)
        }
        .sheet(isPresented: $editor.showingImport, onDismiss: editor.cancelImport) {
            SpellingImportView(editor: editor)
        }
        .onAppear {
            guard let startQuery else { return }
            query = startQuery
            searching = true
        }
        .onDisappear {
            undo.dismiss()
            if !editor.isDirty { editor.cancel() }
        }
    }

    func wordSheet(undo: DeleteUndo) -> SpellingWordSheet {
        SpellingWordSheet(
            editor: editor, undo: undo,
            revealAdvanced: revealAdvanced.map { reveal in
                {
                    // A draft stays until the caller has confirmed discarding it.
                    if !editor.isDirty { editor.cancel() }
                    reveal()
                }
            })
    }

    private var locked: Bool { editor.isDirty || editor.loadFailed }

    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleWords: [SpellingWord] {
        let needle = needle
        guard !needle.isEmpty else { return editor.words }
        return editor.words.filter { word in
            word.written.localizedCaseInsensitiveContains(needle) || word.heardForms.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Import CSV…") { chooseFile(.mouthtype) }
            .buttonStyle(HomeQuietButtonStyle()).fixedSize().disabled(locked)
            .accessibilityLabel("Import CSV").accessibilityIdentifier("spelling-import-csv")
        Menu {
            Button("Import from Wispr Flow (CSV)…") { chooseFile(.wispr) }
            Button("Import from VoiceInk (JSON)…") { chooseFile(.voiceInk) }
            Button("Import from FluidVoice (JSON)…") { chooseFile(.fluidVoice) }
            Button("Import from TypeWhisper (JSON)…") { chooseFile(.typeWhisper) }
            Button("Import from Aqua Voice (TXT, CSV, JSON)…") { chooseFile(.aqua) }
            Button("Import word list (TXT)…") { chooseFile(.wordList) }
            Divider()
            Button("Export dictionary as CSV…") { exportCSV() }.disabled(editor.items.isEmpty)
        } label: {
            Text("More…").font(DesignFont.sans(13.5, .medium)).foregroundStyle(DesignPalette.sideGlyph)
                .padding(.horizontal, 9).frame(minHeight: 30).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(locked)
        .accessibilityLabel("Import from another app or export").accessibilityIdentifier("spelling-transfer-menu")
        Button {
            editor.newSpelling()
        } label: {
            Label("New word", systemImage: "plus")
        }
        .buttonStyle(.designPrimaryLarge).fixedSize().disabled(locked)
        .accessibilityLabel("New word").accessibilityIdentifier("spelling-new-word")
    }

    @ViewBuilder private var library: some View {
        if let message = editor.importMessage {
            Label(message, systemImage: "checkmark.circle").font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
        }
        if !editor.isEditing, let error = editor.error {
            WordsErrorLine(text: error).padding(.bottom, 12)
        }
        if editor.items.isEmpty {
            WordsEmptyNote(text: "Add a name or term that Mouthtype gets wrong.", identifier: "spelling-list-empty")
        } else {
            countRow
            WordsIntro(text: "The gray words are what Mouthtype hears. It writes the word on the left instead.")
                .padding(.vertical, 16)
            if visibleWords.isEmpty {
                WordsEmptyNote(text: "No words match “\(needle)”.", identifier: "spelling-search-empty")
            } else {
                // One lazy subview, so a library of thousands builds only the rows on screen.
                LazyVStack(spacing: 0) {
                    ForEach(Array(visibleWords.enumerated()), id: \.element.id) { index, word in
                        if index > 0 { DesignHairline() }
                        wordRow(word)
                    }
                }
                .wordsListBorder()
            }
        }
    }

    private var countRow: some View {
        let count = editor.words.count
        return HStack(spacing: 8) {
            Text("\(count) word\(count == 1 ? "" : "s")").font(DesignFont.sans(13, .semibold)).foregroundStyle(DesignPalette.sideGlyph)
            Spacer(minLength: 0)
            if searching {
                TextField("Search \(count) word\(count == 1 ? "" : "s")", text: $query)
                    .textFieldStyle(.plain).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                    .focused($searchFocused)
                    .wordsField(focused: searchFocused, minHeight: 30)
                    .frame(maxWidth: 260)
                    .onExitCommand(perform: toggleSearch)
                    .onAppear { searchFocused = true }
                    .preference(key: SearchFocused.self, value: searchFocused)
                    .accessibilityLabel("Search words").accessibilityIdentifier("spelling-search")
            }
            Button(action: toggleSearch) { Image(systemName: searching ? "xmark" : "magnifyingglass") }
                .buttonStyle(WordsIconButtonStyle())
                .accessibilityLabel(searching ? "Close search" : "Search words")
                .accessibilityIdentifier("spelling-search-toggle")
        }
        .frame(height: 30)
    }

    private func toggleSearch() {
        searching.toggle()
        if !searching { query = "" }
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("Works with Basic, Fast and Thorough. Cleanup Off leaves your words unchanged.")
                .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reload library") { editor.reload() }
                .buttonStyle(HomeQuietButtonStyle()).fixedSize().disabled(editor.isDirty)
                .padding(.trailing, -9)
        }
        .padding(.top, 12)
    }

    private func wordRow(_ word: SpellingWord) -> some View {
        WordsRow { shown, focus in
            Button {
                editor.toggleStar(word)
            } label: {
                Image(systemName: word.starred ? "star.fill" : "star")
            }
            .buttonStyle(
                WordsIconButtonStyle(
                    shown: word.starred || shown, tint: word.starred ? DesignPalette.warningText : DesignPalette.sideGlyph)
            )
            .focused(focus, equals: 0).disabled(locked)
            .accessibilityLabel(word.starred ? "Favored while recognizing: \(word.written)" : "Favor \(word.written) while recognizing")
            .accessibilityAddTraits(word.starred ? .isSelected : [])
            Button {
                editor.select(word)
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(word.written).font(DesignFont.sans(15, .medium)).foregroundStyle(DesignPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        if let reason = word.warningReason {
                            Text(reason).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.warningText)
                        }
                    }
                    .frame(width: 190, alignment: .leading)
                    HeardFlow(spacing: 6) {
                        ForEach(word.heardForms, id: \.self) { HeardChip(text: $0) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if word.warning != nil {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 14)).foregroundStyle(DesignPalette.warningText)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 8).frame(minHeight: 53).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focused(focus, equals: 1).disabled(locked)
            .accessibilityLabel("Edit \(word.written), heard as \(word.heardForms.joined(separator: ", "))")
            .accessibilityValue(word.warningReason ?? "")
            WordsRowActions(
                shown: shown, focus: focus, disabled: locked, deleteLabel: "Delete \(word.written)",
                edit: { editor.select(word) }, delete: { undo.show(editor.delete(word)) })
        }
    }

    private func chooseFile(_ source: SpellingImportSource) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes =
            switch source {
            case .mouthtype, .wispr: [.commaSeparatedText]
            case .voiceInk, .fluidVoice, .typeWhisper: [.json]
            case .aqua: [.plainText, .commaSeparatedText, .json]
            case .wordList: [.plainText]
            }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = source.choosePrompt
        panel.prompt = "Preview"
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            editor.previewImport(fileURL: url, source: source)
        }
        // A sheet blocks the window, so the page can't change while the picker is open.
        if let window = SettingsNSWindow.existing {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "mouthtype-dictionary.csv"
        panel.message = "Saves every spelling as heard,written. Import CSV reads the file back."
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
}

/// A heard form in the mono chip style.
struct HeardChip: View {
    let text: String
    var body: some View {
        Text(text).font(DesignFont.mono(12.5)).foregroundStyle(DesignPalette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(DesignPalette.sel))
    }
}

/// Lays children left to right and wraps onto new lines instead of truncating or overflowing.
struct HeardFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(width: bounds.width, subviews: subviews)
        for (index, origin) in layout.origins.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(width: layout.sizes[index].width, height: layout.sizes[index].height))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint], sizes: [CGSize]) {
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.init(width: width.isFinite ? width : nil, height: nil))
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            origins.append(CGPoint(x: x, y: y))
            sizes.append(size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), origins, sizes)
    }
}

/// The New word / Edit word sheet.
struct SpellingWordSheet: View {
    @Bindable var editor: SpellingEditor
    /// Where Delete puts its Undo: the page's, so it shows once the sheet is gone.
    let undo: DeleteUndo
    /// Opens Settings on Advanced, for the Boost saved words hint. Nil hides the button. Disabled while the draft has unsaved edits.
    var revealAdvanced: (() -> Void)?
    @State private var confirmDelete = false
    @FocusState private var focus: Field?
    private enum Field { case written, heard }

    private var isNew: Bool { editor.original.isEmpty }

    var body: some View {
        WordsSheet(title: isNew ? "Save a spelling" : "Change a spelling", close: { editor.cancel() }) {
            WordsField(label: "Written") {
                TextField("For example, Mouthtype", text: $editor.written).textFieldStyle(.plain)
                    .font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                    .focused($focus, equals: .written).onSubmit { focus = .heard }
                    .wordsField(focused: focus == .written)
                    .accessibilityLabel("Written").accessibilityIdentifier("spelling-written")
            }
            WordsField(label: "Heard as", note: "Leave it empty to fix the written form only.") {
                HeardFlow(spacing: 6) {
                    ForEach(editor.heardForms, id: \.self) { form in
                        HStack(spacing: 4) {
                            Text(form).font(DesignFont.mono(12.5)).foregroundStyle(DesignPalette.ink).fixedSize(horizontal: false, vertical: true)
                            Button {
                                editor.removeHeardForm(form)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(DesignPalette.sideGlyph)
                                    .frame(width: 18, height: 18).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("Remove \(form)")
                        }
                        .padding(.leading, 8).padding(.trailing, 4).frame(minHeight: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DesignPalette.sel))
                    }
                    TextField(editor.heardForms.isEmpty ? "For example, mouth type" : "Another, then Return", text: $editor.heardInput)
                        .textFieldStyle(.plain).font(DesignFont.sans(14)).foregroundStyle(DesignPalette.ink)
                        .frame(width: 180, height: 24)
                        .focused($focus, equals: .heard).onSubmit { editor.commitHeardInput() }
                        .accessibilityLabel("Heard as").accessibilityIdentifier("spelling-heard")
                }
                .padding(.vertical, 6)
                .wordsField(focused: focus == .heard, minHeight: 40)
            }
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Favor while recognizing").font(DesignFont.sans(14.5, .medium)).foregroundStyle(DesignPalette.ink)
                    Text("Needs Boost saved words, under Advanced.")
                        .font(DesignFont.sans(13)).foregroundStyle(DesignPalette.sideGlyph).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let revealAdvanced {
                    Button("Open Advanced", action: revealAdvanced)
                        .buttonStyle(HomeQuietButtonStyle()).fixedSize()
                        .accessibilityIdentifier("spelling-open-advanced")
                }
                Toggle("Favor while recognizing", isOn: $editor.starred).labelsHidden().toggleStyle(.designSwitch)
                    .accessibilityIdentifier("spelling-favour")
            }
            messages
            WordsSheetFooter(
                delete: isNew ? nil : { askOrDelete() }, deleteDisabled: editor.loadFailed,
                deleteLabel: "Delete this word", showsHint: isNew, escapeCancels: true, cancel: { editor.cancel() }
            ) {
                Button("Save") {
                    editor.commitHeardInput(); editor.save()
                }
                .keyboardShortcut(.return, modifiers: .command).disabled(!editor.canSave)
                .accessibilityLabel("Save spelling").accessibilityIdentifier("spelling-save")
            }
        }
        .onAppear { focus = .written }
        .confirmationDialog("Delete this spelling?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete spelling", role: .destructive, action: deleteWord)
        } message: {
            Text("Your unsaved changes will be lost.")
        }
    }

    /// Unsaved edits would be lost for good, so they're the one case that asks.
    private func askOrDelete() {
        if editor.isDirty { confirmDelete = true } else { deleteWord() }
    }

    private func deleteWord() { undo.show(editor.delete()) }

    @ViewBuilder private var messages: some View {
        if let warning = editor.everydayWarning {
            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(DesignPalette.warningText)
                .font(DesignFont.sans(DesignFont.detail)).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("spelling-everyday-warning")
        }
        if let error = editor.error ?? editor.validationMessage {
            WordsErrorLine(text: error)
        }
    }
}
