import Darwin
import Foundation
import MouthtypeTestSupport
import Testing
import os
@testable import MouthtypeCore
@testable import MouthtypeMac

/// The lock of a folder, held as another program would hold it.
struct HeldLock {
    private let descriptor: Int32

    init(_ folder: URL) throws {
        descriptor = open(folder.appendingPathComponent(LibraryLock.fileName).path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    }

    func release() { close(descriptor) }
}

/// A change another program keeps out says so, and what was typed or picked is still there to try again.
@MainActor @Suite struct LibraryBusyTests {
    private let busy = "Another program is changing your library. Try again."

    private func folder() throws -> URL {
        let folder = TestScratch.folder("library-busy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func theEditorsKeepTheirDrafts() throws {
        let folder = try folder()
        let words = SpellingEditor(store: FileVocabulary(url: folder.appendingPathComponent("dictionary.json")))
        words.newSpelling()
        words.written = "Sean"
        words.heardInput = "shawn"
        let phrases = PhraseEditor(store: FilePhrases(url: folder.appendingPathComponent("phrases.json")))
        phrases.trigger = "sig"
        phrases.expansion = "Regards"
        let transforms = CustomTransformEditor(store: CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json")))
        transforms.name = "Bullets"
        transforms.instruction = "Make a list"
        let held = try HeldLock(folder)
        words.save()
        phrases.save()
        transforms.save()
        held.release()
        #expect(words.error == busy && words.isDirty && words.written == "Sean" && words.isEditing)
        #expect(phrases.error == busy && phrases.isDirty && phrases.expansion == "Regards")
        #expect(transforms.error == busy && transforms.isDirty && transforms.instruction == "Make a list")
        words.save()
        #expect(words.error == nil && words.items.map(\.written) == ["Sean"])
    }

    @Test func anImportCanBeTriedAgain() throws {
        let folder = try folder()
        let editor = SpellingEditor(store: FileVocabulary(url: folder.appendingPathComponent("dictionary.json")))
        editor.previewImport(data: Data("heard,written\nshawn,Sean\n".utf8), fileName: "words.csv")
        let held = try HeldLock(folder)
        editor.confirmImport()
        held.release()
        #expect(editor.importError == busy && editor.showingImport && editor.canImport)
        editor.confirmImport()
        #expect(!editor.showingImport && editor.items.map(\.written) == ["Sean"])
    }

    /// A plain `open` of a pipe waits for a writer.
    @Test func aPipeForALockIsntWaitedOn() throws {
        let folder = try folder()
        let path = folder.appendingPathComponent(LibraryLock.fileName).path
        #expect(mkfifo(path, 0o600) == 0)
        // An `open` that waits would hang here, so write to it in the end and fail.
        let isRescued = OSAllocatedUnfairLock(initialState: false)
        // Sendable, so it doesn't inherit the suite's main actor and trap on the other queue.
        let unblock: @Sendable () -> Void = {
            let writer = open(path, O_WRONLY | O_NONBLOCK)
            guard writer >= 0 else { return }
            isRescued.withLock { $0 = true }
            close(writer)
        }
        let rescue = DispatchWorkItem(block: unblock)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: rescue)
        defer { rescue.cancel() }
        #expect(LibraryLock.required(in: folder) { true } == nil)
        #expect(!isRescued.withLock { $0 })
    }

    /// A folder can be locked as a file can.
    @Test func aFolderForALockIsntTaken() throws {
        let folder = try folder()
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(LibraryLock.fileName), withIntermediateDirectories: true)
        #expect(LibraryLock.required(in: folder) { true } == nil)
        #expect(try LibraryLock.saving(in: folder) { true })
    }
}
