import AppKit
import MouthtypeTestSupport
import SwiftUI
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct DictionaryRenderTests {
    private struct Fixture {
        let dir: URL
        let store: FileVocabulary
        let editor: SpellingEditor
        let suggestions: SpellingSuggestionsModel
        let model: SettingsModel
    }

    private func fixture(words: [(String, String)]) throws -> Fixture {
        FontRegistry.registerBundledFonts()
        let dir = TestScratch.folder("mouthtype-dictionary-render")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = FileVocabulary(url: dir.appendingPathComponent("dictionary.json"))
        for (heard, written) in words { try store.save(heard: heard, written: written) }
        let editor = SpellingEditor(store: store)
        let suggestions = SpellingSuggestionsModel(vocabulary: store, dismissedURL: dir.appendingPathComponent("dismissed.json"))
        let defaults = TestDefaults.make("DictionaryRender")
        let model = SettingsModel(defaults: defaults, spellings: editor, spellingSuggestions: suggestions)
        model.page = .dictionary
        return Fixture(dir: dir, store: store, editor: editor, suggestions: suggestions, model: model)
    }

    private let sample = [
        ("priya", "Priya"), ("pre ya", "Priya"), ("mouth type", "Mouthtype"), ("mouse type", "Mouthtype"),
        ("tahoe", "Tahoe"), ("win", "Nguyen"),
        ("a very long phrase that people say out loud before it becomes one name", "Hyprland"),
    ]

    @Test func dictionaryPageRendersWordsInLightAndDark() throws {
        let f = try fixture(words: sample)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        #expect(f.editor.words.count == 5)
        try f.store.save(heard: "omar key", written: "Omarchy")
        f.editor.reload()
        f.editor.toggleStar(try #require(f.editor.words.first))
        for dark in [false, true] {
            let bitmap = try SettingsRender.render(model: f.model, actions: SettingsActions(), dark: dark)
            #expect(bitmap.pixelsWide >= 900 && bitmap.pixelsHigh >= 620)
            try SettingsRender.save(bitmap, name: "dictionary-\(dark ? "dark" : "light")")
        }
    }

    @Test(arguments: [false, true])
    func theSmallestWindowHoldsTheDictionary(dark: Bool) throws {
        let f = try fixture(words: sample)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let bitmap = try SettingsRender.render(model: f.model, actions: SettingsActions(), dark: dark, size: NSSize(width: 900, height: 620))
        #expect(bitmap.pixelsWide >= 900)
        try SettingsRender.save(bitmap, name: "dictionary-small-\(dark ? "dark" : "light")")
    }

    @Test(arguments: [false, true])
    func searchingWithNoMatchRendersItsNote(dark: Bool) throws {
        let f = try fixture(words: sample)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let view = SpellingEditorView(editor: f.editor, suggestions: f.suggestions, startQuery: "zebra")
        let size = NSSize(width: 676, height: 564)
        let bitmap = try SettingsRender.render(view, dark: dark, size: size)
        #expect(bitmap.pixelsWide >= Int(size.width))
        try SettingsRender.save(bitmap, name: "dictionary-search-empty-\(dark ? "dark" : "light")")
    }

    @Test func escapeClosesTheOpenSearch() async throws {
        let f = try fixture(words: sample)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        _ = NSApplication.shared
        var focused = false
        let host = NSHostingView(
            rootView: SpellingEditorView(editor: f.editor, suggestions: f.suggestions, startQuery: "tahoe")
                .onPreferenceChange(SearchFocused.self) { value in MainActor.assumeIsolated { focused = value } })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 676, height: 564), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func searchField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(searchField).first
        }
        #expect(await awaitCondition(timeout: .seconds(3)) { searchField(host) != nil }, "search is open")
        let field = try #require(searchField(host))
        #expect(field.stringValue == "tahoe")
        #expect(window.makeFirstResponder(field))
        let text = try #require(window.firstResponder as? NSTextView)
        // SwiftUI learns of the focus on a later turn of the run loop, and only then answers Escape.
        #expect(await awaitCondition(timeout: .seconds(3)) { focused }, "the search field has focus")
        text.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(await awaitCondition(timeout: .seconds(3)) { searchField(host) == nil }, "Escape closes search")
    }

    @Test func emptyLibraryRendersItsNote() throws {
        let f = try fixture(words: [])
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let bitmap = try SettingsRender.render(model: f.model, actions: SettingsActions(), dark: false)
        try SettingsRender.save(bitmap, name: "dictionary-empty")
        #expect(f.editor.words.isEmpty)
    }

    @Test func newWordSheetRendersInLightAndDark() throws {
        let f = try fixture(words: sample)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        f.editor.newSpelling()
        f.editor.written = "Sean"
        f.editor.heardInput = "shawn"
        f.editor.commitHeardInput()
        f.editor.heardInput = "shaun"
        f.editor.commitHeardInput()
        f.editor.starred = true
        #expect(f.editor.canSave && f.editor.isEditing)
        for dark in [false, true] {
            let bitmap = try SettingsRender.render(SpellingWordSheet(editor: f.editor, undo: DeleteUndo()), dark: dark, size: NSSize(width: 500, height: 470))
            #expect(bitmap.pixelsWide >= 500)
            try SettingsRender.save(bitmap, name: "dictionary-new-word-\(dark ? "dark" : "light")")
        }
    }

    @Test func editSheetShowsTheEverydayWarningAndDelete() throws {
        let f = try fixture(words: sample)
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let word = try #require(f.editor.words.first { $0.written == "Nguyen" })
        #expect(word.warning != nil)
        f.editor.select(word)
        #expect(f.editor.everydayWarning?.contains("everyday English word") == true)
        let bitmap = try SettingsRender.render(SpellingWordSheet(editor: f.editor, undo: DeleteUndo()), dark: false, size: NSSize(width: 500, height: 520))
        try SettingsRender.save(bitmap, name: "dictionary-edit-word-warning")
    }
}
