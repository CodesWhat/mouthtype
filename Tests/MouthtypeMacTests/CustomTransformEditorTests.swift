import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
@Suite struct CustomTransformEditorTests {
    private func store() throws -> (CustomTransformStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (CustomTransformStore(url: dir.appendingPathComponent("custom-transforms.json")), dir)
    }

    @Test func aRowDeleteSelectsNothingWhetherItWorksOrNot() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.save(name: "Spanish", instruction: "Translate.")
        try store.save(name: "Bullets", instruction: "Make a list.")
        let editor = CustomTransformEditor(store: store)
        var changes = 0
        editor.onChanged = { changes += 1 }
        editor.delete(try #require(editor.items.first))
        #expect(editor.items.map(\.name) == ["Bullets"] && editor.error == nil && changes == 1)
        #expect(editor.original == nil && !editor.isDirty)

        let left = try #require(editor.items.first)
        try Data("not json".utf8).write(to: store.url)
        editor.delete(left)
        #expect(editor.error != nil && editor.original == nil && !editor.isDirty && changes == 1)
    }

    @Test func draftsSaveCancelEditAndDelete() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let editor = CustomTransformEditor(store: store)
        var changes = 0
        editor.onChanged = { changes += 1 }
        #expect(editor.items.isEmpty && !editor.canSave && !editor.isDirty)
        editor.name = "  Bullet   list "
        editor.instruction = "Turn this into a bullet list."
        #expect(editor.isDirty && editor.canSave)
        editor.save()
        #expect(editor.items.map(\.name) == ["Bullet list"])
        #expect(!editor.isDirty && editor.original == editor.items.first && changes == 1)
        editor.instruction = "something else"
        editor.cancel()
        #expect(editor.instruction == "Turn this into a bullet list." && !editor.isDirty)
        editor.name = "Bullets"
        editor.save()
        #expect(try store.all().map(\.name) == ["Bullets"])
        editor.delete()
        #expect(try store.all().isEmpty && editor.original == nil && changes == 3)
    }

    @Test func aValidationFailureStaysInTheDraftAndSavesNothing() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try store.save(name: "Spanish", instruction: "Translate.")
        let editor = CustomTransformEditor(store: store)
        editor.newTransform()
        editor.name = "spanish"
        editor.instruction = "Another."
        editor.save()
        #expect(editor.error == CustomTransform.Problem.duplicateName.errorDescription)
        #expect(editor.isDirty && editor.items.count == 1)
        editor.name = "Clean up"
        editor.save()
        #expect(editor.error == CustomTransform.Problem.reservedName.errorDescription)
        #expect(try store.all().count == 1)
    }

    @Test func aDirtyDraftCannotBeDiscardedBySelectingOrStartingAnother() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = try store.save(name: "Spanish", instruction: "Translate.")
        let editor = CustomTransformEditor(store: store)
        editor.name = "typed"
        editor.select(saved)
        #expect(editor.name == "typed" && editor.original == nil)
        editor.newTransform()
        #expect(editor.name == "typed")
    }

    @Test func aCorruptFileDisablesSavingAndKeepsTheFile() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{".utf8).write(to: store.url)
        let editor = CustomTransformEditor(store: store)
        #expect(editor.loadFailed && editor.error != nil)
        editor.name = "A"
        editor.instruction = "b"
        #expect(!editor.canSave)
        editor.save()
        #expect(try String(contentsOf: store.url, encoding: .utf8) == "{")
    }
}
