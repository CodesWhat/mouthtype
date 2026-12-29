import AppKit
import MouthtypeCore
import SwiftUI
import Testing
@testable import MouthtypeMac

private final class SpokenLines: Announcer {
    private(set) var lines: [String] = []
    func announce(_ text: String) { lines.append(text) }
}

@MainActor @Suite(.serialized) struct DeleteUndoTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-undo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func words(in folder: URL) throws -> (FileVocabulary, SpellingEditor) {
        let store = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try Data(
            """
            [
              { "heard": "shawn", "written": "Sean", "starred": true, "note": "keep me" },
              { "heard": "mouth type", "written": "Mouthtype" },
              { "heard": "shaun", "written": "Sean", "starred": true },
              { "heard": "tahoe", "written": "Tahoe" }
            ]
            """.utf8
        ).write(to: store.url)
        return (store, SpellingEditor(store: store))
    }

    private func objects(_ url: URL) throws -> [NSDictionary] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [NSDictionary])
    }

    /// `block` with the folder refusing new files, so every atomic write in it fails.
    private func refusingWrites(_ folder: URL, _ block: () throws -> Void) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try block()
    }

    @Test func undoPutsAWordBackWhereItWasWithEverythingItHeld() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, editor) = try words(in: dir)
        let before = try objects(store.url)
        let word = try #require(editor.words.first { $0.written == "Sean" })
        let item = try #require(editor.delete(word))
        #expect(item.name == "Sean" && editor.words.map(\.written) == ["Mouthtype", "Tahoe"])
        #expect(item.restore() == nil)
        // A rewrite gives every rule a starred key, so compare what each rule held, not the file's text.
        let after = try objects(store.url)
        #expect(after.map { $0["heard"] as? String } == before.map { $0["heard"] as? String })
        #expect(after[0]["note"] as? String == "keep me" && after[0]["starred"] as? Bool == true)
        #expect(editor.words.map(\.written) == ["Sean", "Mouthtype", "Tahoe"])
    }

    @Test func undoPutsAPhraseAndATransformBackInTheirOldPlaces() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FilePhrases(url: dir.appendingPathComponent("phrases.json"))
        for (trigger, expansion) in [("one", "1"), ("two", "2"), ("three", "3")] {
            try store.save(original: nil, phrase: Snippet(trigger: trigger, expansion: expansion))
        }
        let phrases = PhraseEditor(store: store)
        let before = try store.all()
        let phrase = try #require(phrases.delete(before[1]))
        #expect(phrase.name == "two" && phrases.items.map(\.trigger) == ["one", "three"])
        #expect(phrase.restore() == nil)
        #expect(try store.all() == before && phrases.items == before)

        let transforms = CustomTransformStore(url: dir.appendingPathComponent("custom-transforms.json"))
        for name in ["A", "B", "C"] { try transforms.save(name: name, instruction: "Do \(name).") }
        let custom = CustomTransformEditor(store: transforms)
        var changes = 0
        custom.onChanged = { changes += 1 }
        let saved = try transforms.all()
        custom.select(saved[0])
        let transform = try #require(custom.delete())
        #expect(transform.name == "A" && custom.items.map(\.name) == ["B", "C"])
        #expect(transform.restore() == nil)
        #expect(try transforms.all() == saved && custom.items == saved && changes == 2)
    }

    @Test func aDeleteThatCannotBeSavedKeepsTheItemAndOffersNothing() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, editor) = try words(in: dir)
        let before = try Data(contentsOf: store.url)
        let word = try #require(editor.words.first)
        try refusingWrites(dir) {
            #expect(editor.delete(word)?.name == nil)
        }
        #expect(editor.error != nil && editor.words.count == 3)
        #expect(try Data(contentsOf: store.url) == before)
    }

    @Test func anUndoThatCannotBeSavedStaysUpUntilItCan() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, editor) = try words(in: dir)
        let spoken = SpokenLines()
        let undo = DeleteUndo()
        undo.announcer = spoken
        undo.lifetime = .milliseconds(20)
        undo.show(editor.delete(try #require(editor.words.first)))
        try refusingWrites(dir) { undo.undo() }
        #expect(undo.failure != nil && undo.item?.name == "Sean" && editor.words.count == 2)
        // Its time limit no longer applies.
        try await Task.sleep(for: .milliseconds(100))
        #expect(undo.item != nil)
        undo.undo()
        #expect(undo.item == nil && undo.failure == nil)
        #expect(try store.allRules().map(\.heard) == ["shawn", "mouth type", "shaun", "tahoe"])
        #expect(spoken.lines.first == "Deleted \u{201C}Sean\u{201D}. Undo is available.")
        #expect(spoken.lines.count == 2)
    }

    @Test func theSecondOfTwoDeletesIsTheOneUndoBringsBack() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (_, editor) = try words(in: dir)
        let undo = DeleteUndo()
        undo.announcer = SpokenLines()
        undo.show(editor.delete(try #require(editor.words.first { $0.written == "Sean" })))
        undo.show(editor.delete(try #require(editor.words.first { $0.written == "Tahoe" })))
        #expect(undo.message == "Deleted \u{201C}Tahoe\u{201D}")
        undo.undo()
        #expect(editor.words.map(\.written) == ["Mouthtype", "Tahoe"])
        #expect(undo.item == nil)
    }

    @Test func theOfferRunsOutOnItsOwn() async throws {
        let undo = DeleteUndo()
        undo.announcer = SpokenLines()
        undo.lifetime = .milliseconds(10)
        undo.show(DeletedItem(name: "x") { nil })
        #expect(await awaitCondition { undo.item == nil })
    }

    @Test func leavingThePageDropsTheOffer() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, editor) = try words(in: dir)
        let undo = DeleteUndo()
        undo.announcer = SpokenLines()
        undo.lifetime = .seconds(60)
        let page = SpellingEditorView(editor: editor, suggestions: SpellingSuggestionsModel(vocabulary: store, dismissedURL: dir.appendingPathComponent("dismissed.json")), undo: undo)
        let (host, window) = SettingsRender.host(page, dark: false, size: NSSize(width: 676, height: 564))
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        undo.show(editor.delete(try #require(editor.words.first)))
        #expect(undo.item != nil)
        host.rootView = AnyView(EmptyView())
        #expect(await awaitCondition { undo.item == nil })
    }

    @Test(arguments: [false, true])
    func theDeletedLineRenders(dark: Bool) throws {
        FontRegistry.registerBundledFonts()
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (store, editor) = try words(in: dir)
        let undo = DeleteUndo()
        undo.announcer = SpokenLines()
        undo.lifetime = .seconds(60)
        undo.show(editor.delete(try #require(editor.words.first { $0.written == "Tahoe" })))
        let page = SpellingEditorView(editor: editor, suggestions: SpellingSuggestionsModel(vocabulary: store, dismissedURL: dir.appendingPathComponent("dismissed.json")), undo: undo)
        let size = NSSize(width: 676, height: 564)
        let bitmap = try SettingsRender.render(page, dark: dark, size: size)
        try SettingsRender.save(bitmap, name: "choice-02-deleted-\(dark ? "dark" : "light")")
        undo.dismiss()
    }
}
