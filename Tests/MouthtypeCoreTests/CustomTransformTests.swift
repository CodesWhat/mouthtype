import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct CustomTransformTests {
    @Test func makeTrimsAndCollapsesTheName() throws {
        let made = try CustomTransform.make(name: "  Bullet   list ", instruction: "  Turn it into bullets.\n")
        #expect(made.name == "Bullet list")
        #expect(made.instruction == "Turn it into bullets.")
        #expect(!made.id.isEmpty)
    }

    @Test func makeRejectsEmptyAndOversizedFields() throws {
        #expect(throws: CustomTransform.Problem.emptyName) { try CustomTransform.make(name: " ", instruction: "x") }
        #expect(throws: CustomTransform.Problem.emptyInstruction) { try CustomTransform.make(name: "a", instruction: "\n ") }
        #expect(throws: CustomTransform.Problem.nameTooLong) {
            try CustomTransform.make(name: String(repeating: "a", count: 41), instruction: "x")
        }
        #expect(throws: CustomTransform.Problem.instructionTooLong) {
            try CustomTransform.make(name: "a", instruction: String(repeating: "a", count: 501))
        }
        _ = try CustomTransform.make(name: String(repeating: "a", count: 40), instruction: String(repeating: "a", count: 500))
    }

    @Test func builtInNamesAreReserved() {
        for name in ["Clean up", "fix grammar", "Make shorter", "More formal", "Make more casual"] {
            #expect(throws: CustomTransform.Problem.reservedName) { try CustomTransform.make(name: name, instruction: "x") }
        }
    }

    @Test func duplicateNamesAreRejectedExceptForTheOneBeingEdited() throws {
        let first = try CustomTransform.make(name: "Bullets", instruction: "a")
        #expect(throws: CustomTransform.Problem.duplicateName) {
            try CustomTransform.make(name: "bullets", instruction: "b", existing: [first])
        }
        let edited = try CustomTransform.make(name: "BULLETS", instruction: "b", existing: [first], replacing: first.id)
        #expect(edited.id == first.id)
        #expect(edited.instruction == "b")
    }

    @Test func theListIsCapped() throws {
        let full = try (0..<CustomTransform.maxCount).map { try CustomTransform.make(name: "T\($0)", instruction: "x") }
        #expect(throws: CustomTransform.Problem.tooMany) { try CustomTransform.make(name: "One more", instruction: "x", existing: full) }
        _ = try CustomTransform.make(name: "T0 renamed", instruction: "x", existing: full, replacing: full[0].id)
    }

    @Test func requestKeepsSelectionAndInstructionSeparate() {
        let transform = CustomTransform(name: "Spanish", instruction: "Translate to Spanish.")
        let request = transform.request(for: "Hello there")
        #expect(request == VoiceEditRequest(selection: "Hello there", instruction: "Translate to Spanish."))
        let prompt = VoiceEditPrompt.make(for: request, nonces: { "N1" })
        #expect(prompt.user.contains("Translate to Spanish."))
        #expect(prompt.user.contains("Hello there"))
    }
}

@Suite struct CustomTransformStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("custom-transforms-\(UUID().uuidString)/custom-transforms.json")
    }

    @Test func aMissingFileIsAnEmptyList() throws {
        #expect(try CustomTransformStore(url: tempURL()).all().isEmpty)
    }

    @Test func savedTransformsSurviveAReloadInOrder() throws {
        let url = tempURL()
        let store = CustomTransformStore(url: url)
        let a = try store.save(name: "Bullets", instruction: "Make bullets.")
        let b = try store.save(name: "Spanish", instruction: "Translate to Spanish.")
        #expect(try CustomTransformStore(url: url).all() == [a, b])
    }

    @Test func savingWithAnIdReplacesInPlace() throws {
        let store = CustomTransformStore(url: tempURL())
        let a = try store.save(name: "Bullets", instruction: "Make bullets.")
        _ = try store.save(name: "Spanish", instruction: "Translate.")
        let edited = try store.save(name: "Bulleted", instruction: "Bullets please.", replacing: a.id)
        let all = try store.all()
        #expect(all.map(\.name) == ["Bulleted", "Spanish"])
        #expect(all[0] == edited)
    }

    @Test func removeDeletesOnlyThatTransform() throws {
        let store = CustomTransformStore(url: tempURL())
        let a = try store.save(name: "Bullets", instruction: "x")
        let b = try store.save(name: "Spanish", instruction: "y")
        try store.remove(id: a.id)
        #expect(try store.all() == [b])
        try store.remove(id: "missing")
        #expect(try store.all() == [b])
    }

    @Test func aCorruptFileThrowsAndIsNeverOverwritten() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = CustomTransformStore(url: url)
        #expect(throws: CustomTransformStore.Failure.self) { try store.all() }
        #expect(throws: CustomTransformStore.Failure.self) { try store.save(name: "A", instruction: "b") }
        #expect(try String(contentsOf: url, encoding: .utf8) == "not json")
    }

    @Test func validationFailuresLeaveTheFileAlone() throws {
        let store = CustomTransformStore(url: tempURL())
        _ = try store.save(name: "Bullets", instruction: "x")
        #expect(throws: CustomTransform.Problem.duplicateName) { try store.save(name: "bullets", instruction: "y") }
        #expect(try store.all().count == 1)
    }
}
