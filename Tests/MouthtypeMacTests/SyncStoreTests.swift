import Darwin
import Foundation
import MouthtypeTestSupport
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

private func scratch() throws -> URL {
    let url = TestScratch.folder("sync-stores")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func value(_ json: String) -> SyncValue { SyncValue(Data(json.utf8)) }

private func spelling(_ key: String, _ json: String?) -> SyncWrite { SyncWrite(id: SyncID(.spelling, key), value: json.map(value)) }

private func phrase(_ trigger: String, _ expansion: String) -> SyncWrite {
    SyncWrite(
        id: SyncID(.phrase, FilePhrases.triggerKey(trigger)),
        value: SyncFile.encode(Snippet(trigger: trigger, expansion: expansion)))
}

private func records(_ store: any SyncStore) -> [String: String] {
    guard case .records(let records) = store.syncState() else { return [:] }
    return records.mapValues { String(decoding: $0.bytes, as: UTF8.self) }
}

@Suite struct SyncSpellingStoreTests {
    private func store(_ text: String? = nil) throws -> FileVocabulary {
        let url = try scratch().appendingPathComponent("dictionary.json")
        if let text { try Data(text.utf8).write(to: url) }
        return FileVocabulary(url: url)
    }

    @Test(arguments: [
        #"{"heard":"a","starred":false,"written":"A"}"#,
        #"{"heard":"a","starred":true,"written":"x/y \"z\" \\ \n"}"#,
        "{\"heard\":\"a\",\"starred\":false,\"written\":\"\u{1F600} \u{1F468}\u{200D}\u{1F469}\"}",
        "{\"heard\":\"a\",\"starred\":false,\"written\":\"caf\u{E9}\"}",
        "{\"heard\":\"a\",\"starred\":false,\"written\":\"cafe\u{301}\"}",
        #"{"big":9223372036854775807,"heard":"a","n":[0,1,-7,1.5,0.10000000000000001,1.0000000000000001e+300],"starred":false,"written":"A"}"#,
        #"{"heard":"a","more":{"b":null,"c":true,"d":"/"},"starred":false,"written":"A"}"#,
    ])
    func aValueReadsBackAsTheSameBytes(_ json: String) throws {
        let store = try store()
        #expect(store.syncApply([spelling("a", json)]) == [SyncID(.spelling, "a")])
        #expect(store.syncState() == .records(["a": value(json)]))
        // The app's own rewrite of the file leaves it alone too.
        try store.save(original: nil, rule: DictionaryRule(heard: "other", written: "Other"))
        #expect(records(store)["a"].map { Data($0.utf8) } == Data(json.utf8))
        #expect(FileVocabulary(url: store.url).status == .loaded(count: 2))
    }

    /// Whatever a hand-written file holds, what's read from it can be written elsewhere and read as the same bytes.
    @Test(arguments: ["1.0", "1e2", "-0.0", "-0", "0.1", "1E400", "123456789012345678901234567890", "0.12345678901234567890123", "18446744073709551615", "2.5e-400"])
    func aHandWrittenNumberSettles(_ number: String) throws {
        let source = try store("[{\"heard\": \"a\", \"written\": \"A\", \"n\": \(number)}]")
        guard case .records(let read) = source.syncState() else { return }
        let other = try store()
        #expect(other.syncApply([SyncWrite(id: SyncID(.spelling, "a"), value: read["a"])]) == [SyncID(.spelling, "a")])
        #expect(other.syncState() == .records(read))
    }

    @Test func aMissingStarredIsFilledIn() throws {
        let store = try store(#"[{"written": "A", "heard": "a"}, {"heard": "b", "written": "B", "starred": null}]"#)
        #expect(
            records(store) == [
                "a": #"{"heard":"a","starred":false,"written":"A"}"#, "b": #"{"heard":"b","starred":false,"written":"B"}"#,
            ])
    }

    @Test func addingLeavesTheTextAlreadyThere() throws {
        let text = "[\n    { \"written\" : \"A\",  \"heard\" : \"a\" }\n]\n"
        let store = try store(text)
        let writes = [
            spelling("b", #"{"heard":"b","starred":false,"written":"B"}"#), spelling("c", #"{"heard":"c","starred":true,"written":"C"}"#),
        ]
        #expect(store.syncApply(writes).count == 2)
        let after = try String(contentsOf: store.url, encoding: .utf8)
        #expect(after.hasPrefix("[\n    { \"written\" : \"A\",  \"heard\" : \"a\" },\n  { \"heard\": \"b\""))
        #expect(try store.allRules().map(\.heard) == ["a", "b", "c"])
        #expect(store.status == .loaded(count: 3))
    }

    @Test func anUpdateKeepsItsPlaceAndADeleteTakesOnlyItsOwn() throws {
        let store = try store(#"[{"heard":"a","written":"A"},{"heard":"B  c","written":"B","x":1},{"heard":"d","written":"D"}]"#)
        let writes = [
            spelling("a", nil), spelling("b c", #"{"heard":"b c","starred":true,"written":"BC"}"#),
            spelling("e", #"{"heard":"e","starred":false,"written":"E"}"#),
        ]
        #expect(store.syncApply(writes).count == 3)
        #expect(try store.allRules().map(\.written) == ["BC", "D", "E"])
    }

    @Test func aBadValueIsRefusedOnItsOwn() throws {
        let store = try store("[]\n")
        let long = String(repeating: "x", count: 129)
        let writes = [
            spelling("junk", "junk"),
            spelling("nostar", #"{"heard":"nostar","written":"A"}"#),
            spelling("numberstar", #"{"heard":"numberstar","starred":1,"written":"A"}"#),
            spelling("wrong", #"{"heard":"other","starred":false,"written":"A"}"#),
            spelling("blank", #"{"heard":"blank","starred":false,"written":" "}"#),
            spelling("long", "{\"heard\":\"long\",\"starred\":false,\"written\":\"\(long)\"}"),
            spelling("unsorted", #"{"written":"A","heard":"unsorted","starred":false}"#),
            spelling("good", #"{"heard":"good","starred":false,"written":"A"}"#),
        ]
        #expect(store.syncApply(writes) == [SyncID(.spelling, "good")])
        #expect(try store.allRules().map(\.heard) == ["good"])
    }

    @Test func nothingToTakeLeavesTheFileAlone() throws {
        let store = try store()
        #expect(store.syncApply([spelling("junk", "junk")]) == [])
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test(arguments: [
        "not json", "{}", "[1]", #"[{"heard":"a"}]"#, #"[{"heard":"a","written":"A"},{"heard":"A","written":"B"}]"#,
        #"[{"heard":" ","written":"A"}]"#, #"[{"heard":"a","written":"A","starred":1}]"#,
    ])
    func aFileThatBreaksARuleIsUnreadableAndKept(_ text: String) throws {
        let store = try store(text)
        #expect(store.syncState() == .unreadable)
        #expect(store.syncApply([spelling("z", #"{"heard":"z","starred":false,"written":"Z"}"#)]) == [])
        #expect(try String(contentsOf: store.url, encoding: .utf8) == text)
    }

    @Test func missingEmptyAndUnopenableAreToldApart() throws {
        let store = try store()
        #expect(store.syncState() == .missing)
        try Data("[]\n".utf8).write(to: store.url)
        #expect(store.syncState() == .records([:]))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: store.url.path)
        #expect(store.syncState() == .unreadable)
    }

    /// Text added to a file that isn't UTF-8 would garble it.
    @Test func aUTF16FileLosesNothing() throws {
        let url = try scratch().appendingPathComponent("dictionary.json")
        try #"[{"heard":"a","written":"A"}]"#.data(using: .utf16)!.write(to: url)
        let store = FileVocabulary(url: url)
        #expect(store.syncApply([spelling("b", #"{"heard":"b","starred":false,"written":"B"}"#)]).count == 1)
        #expect(try store.allRules().map(\.heard) == ["a", "b"])
    }

    @Test func aWriteThatFailsIsntTaken() throws {
        let store = try store("[]\n")
        let folder = store.url.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        #expect(store.syncApply([spelling("b", #"{"heard":"b","starred":false,"written":"B"}"#)]) == [])
        #expect(try String(contentsOf: store.url, encoding: .utf8) == "[]\n")
    }
}

@Suite struct SyncPhraseStoreTests {
    private func store(_ text: String? = nil) throws -> FilePhrases {
        let url = try scratch().appendingPathComponent("phrases.json")
        if let text { try Data(text.utf8).write(to: url) }
        return FilePhrases(url: url)
    }

    @Test(arguments: ["a/b \"c\" \\ \n\t", "\u{1F600} \u{1F468}\u{200D}\u{1F469}", "caf\u{E9}", "cafe\u{301}", "1.50 1e400 -0.0", "\u{0}"])
    func aPhraseReadsBackAsTheSameBytes(_ expansion: String) throws {
        let store = try store()
        let write = phrase("my phrase", expansion)
        #expect(store.syncApply([write]) == [write.id])
        #expect(store.syncState() == .records(["my phrase": write.value!]))
        #expect(try store.all() == [Snippet(trigger: "my phrase", expansion: expansion)])
        try store.save(original: nil, phrase: Snippet(trigger: "other", expansion: "o"))
        #expect(records(store)["my phrase"].map { Data($0.utf8) } == write.value?.bytes)
        #expect(!String(decoding: write.value!.bytes, as: UTF8.self).contains(#"\/"#))
    }

    @Test func anUpdateKeepsItsPlaceAndANewOneGoesLast() throws {
        let store = try store()
        try store.save(original: nil, phrase: Snippet(trigger: "one", expansion: "1"))
        try store.save(original: nil, phrase: Snippet(trigger: "Two", expansion: "2"))
        try store.save(original: nil, phrase: Snippet(trigger: "three", expansion: "3"))
        let gone = SyncWrite(id: SyncID(.phrase, "one"), value: nil)
        #expect(store.syncApply([phrase("four", "4"), gone, phrase("two", "II")]).count == 3)
        #expect(try store.all().map(\.expansion) == ["II", "3", "4"])
        #expect(store.snippets().map(\.expansion) == ["II", "3", "4"])
    }

    @Test func aBadValueIsRefusedOnItsOwn() throws {
        let store = try store()
        let writes = [
            SyncWrite(id: SyncID(.phrase, "junk"), value: value("junk")),
            SyncWrite(id: SyncID(.phrase, "extra"), value: value(#"{"expansion":"x","newer":1,"trigger":"extra"}"#)),
            SyncWrite(id: SyncID(.phrase, "elsewhere"), value: phrase("other", "x").value),
            phrase("two  spaces", "x"),
            phrase("blank", " "),
            phrase(String(repeating: "t", count: 129), "x"),
            phrase("wordy", String(repeating: "w", count: 16_001)),
            phrase("good", "x"),
        ]
        #expect(store.syncApply(writes) == [SyncID(.phrase, "good")])
        #expect(try store.all() == [Snippet(trigger: "good", expansion: "x")])
    }

    @Test func whatWouldPassOneMegabyteIsRefusedAndTheRestGoThrough() throws {
        let store = try store()
        let big = String(repeating: "b", count: 16_000)
        #expect(store.syncApply((0..<64).map { phrase("big \($0)", big) }).count == 64)
        // About 21 KB is left.
        let writes = [phrase("fits", big), phrase("too big", big), phrase("small", "s")]
        let taken = store.syncApply(writes)
        #expect(taken == [writes[0].id, writes[2].id])
        #expect(try store.all().count == 66)
        #expect(try Data(contentsOf: store.url).count <= 1_048_576)
        // A delete makes room for what's written with it.
        let swap = [phrase("swapped in", big), SyncWrite(id: SyncID(.phrase, "big 0"), value: nil)]
        #expect(store.syncApply(swap).count == 2)
    }

    @Test(arguments: [
        "not json", "{}", #"[{"trigger":"a","expansion":"x"},{"trigger":"A","expansion":"y"}]"#, #"[{"trigger":" ","expansion":"x"}]"#,
    ])
    func aFileThatBreaksARuleIsUnreadableAndKept(_ text: String) throws {
        let store = try store(text)
        #expect(store.syncState() == .unreadable)
        #expect(store.syncApply([phrase("z", "z")]) == [])
        #expect(try String(contentsOf: store.url, encoding: .utf8) == text)
    }

    @Test func missingEmptyAndTooLargeAreToldApart() throws {
        let store = try store()
        #expect(store.syncState() == .missing)
        try Data("[]\n".utf8).write(to: store.url)
        #expect(store.syncState() == .records([:]))
        try Data(("[]" + String(repeating: " ", count: 1_048_576)).utf8).write(to: store.url)
        #expect(store.syncState() == .unreadable)
    }
}

/// A file started from nothing while sync has memory is marked, so what isn't in it isn't taken for deleted.
@Suite struct SyncMarkerTests {
    /// A folder with sync memory in it, or without.
    private func folder(synced: Bool = true) throws -> URL {
        let folder = try scratch()
        if synced { try Data("{}".utf8).write(to: folder.appendingPathComponent("sync-memory.json")) }
        return folder
    }

    private func markers(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("sync-started-") }.sorted()
    }

    /// Starts `file` with `create`, from nothing each time.
    private func expectMarked(_ folder: URL, _ file: String, _ kind: SyncKind, _ name: String, _ create: () throws -> Void) throws {
        let url = folder.appendingPathComponent(file)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: SyncMarker.url(kind, in: folder))
        try create()
        #expect(FileManager.default.fileExists(atPath: url.path), "\(name)")
        #expect(try markers(folder) == ["sync-started-\(kind.rawValue)"], "\(name)")
    }

    @Test func everyWayOfStartingAFileMarksIt() throws {
        let folder = try folder()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let a = DictionaryRule(heard: "a", written: "A")
        func spelling(_ name: String, _ create: () throws -> Void) throws { try expectMarked(folder, "dictionary.json", .spelling, name, create) }
        try spelling("createIfMissing") { try words.createIfMissing() }
        try spelling("save heard") { try words.save(heard: "x", written: "X") }
        try spelling("save rule") { try words.save(original: nil, rule: a) }
        try spelling("saveWord") { try words.saveWord(original: [], rules: [a]) }
        let json = Data(#"{"heard":"a","written":"A"}"#.utf8)
        try spelling("restore removed") { try words.restore([FileVocabulary.RemovedEntry(rule: a, index: 0, json: json)]) }
        let preview = try FileVocabulary(url: folder.appendingPathComponent("none.json")).previewImport(Data("heard,written\nc,C\n".utf8))
        try spelling("import") { try words.importSpellings(preview) }
        try spelling("restore contents") { try words.restore(contents: Data("[]\n".utf8)) }

        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let phrase = Snippet(trigger: "a", expansion: "A")
        try expectMarked(folder, "dictionary.json", .spelling, "again") { try words.save(heard: "a", written: "A") }
        try FileManager.default.removeItem(at: SyncMarker.url(.spelling, in: folder))
        try expectMarked(folder, "phrases.json", .phrase, "save") { try phrases.save(original: nil, phrase: phrase) }
        try expectMarked(folder, "phrases.json", .phrase, "import") { try phrases.importPhrases([phrase], expecting: []) }
        try FileManager.default.removeItem(at: SyncMarker.url(.phrase, in: folder))
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        try expectMarked(folder, "custom-transforms.json", .transform, "save") { try transforms.save(name: "T", instruction: "x") }
    }

    private func changeEach(_ folder: URL) throws {
        try FileVocabulary(url: folder.appendingPathComponent("dictionary.json")).save(heard: "a", written: "A")
        try FilePhrases(url: folder.appendingPathComponent("phrases.json")).save(original: nil, phrase: Snippet(trigger: "b\(UUID())", expansion: "B"))
        try CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json")).save(name: "\(UUID())".prefix(30).description, instruction: "x")
    }

    @Test func noMarkerWithoutSyncMemory() throws {
        let folder = try folder(synced: false)
        try changeEach(folder)
        #expect(try markers(folder).isEmpty)
    }

    @Test func noMarkerForAFileThatsThere() throws {
        let folder = try folder(synced: false)
        try changeEach(folder)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("sync-memory.json"))
        try changeEach(folder)
        #expect(try markers(folder).isEmpty)
    }

    /// Sync has already dealt with a lost file before it writes one.
    @Test func syncsOwnWritesArentMarked() throws {
        let folder = try folder()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        #expect(words.syncApply([spelling("a", #"{"heard":"a","starred":false,"written":"A"}"#)]).count == 1)
        #expect(phrases.syncApply([phrase("b", "B")]).count == 1)
        let transform = CustomTransform(id: "t", name: "T", instruction: "x")
        #expect(transforms.syncApply([SyncWrite(id: SyncID(.transform, "t"), value: SyncFile.encode(transform))]).count == 1)
        #expect(try markers(folder).isEmpty)
    }

    @Test func aSaveStillWorksWhenTheMarkerCantBeWritten() throws {
        let folder = try folder()
        try FileManager.default.createDirectory(at: SyncMarker.url(.spelling, in: folder), withIntermediateDirectories: false)
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try words.save(heard: "a", written: "A")
        #expect(try words.allRules().count == 1)
    }
}

/// Every change the app makes to a library waits for the lock that sync holds.
@Suite struct SyncStoreLockTests {
    /// Holds the lock of `folder` on another thread while `change` starts, and checks that it doesn't finish until then.
    private func expectWaits(_ folder: URL, _ name: String, _ change: @escaping @Sendable () throws -> Void) {
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = LibraryLock.required(in: folder) {
                held.signal()
                release.wait()
            }
        }
        held.wait()
        Thread.detachNewThread {
            do { try change() } catch { Issue.record("\(name): \(error)") }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 0.2) == .success
        #expect(!finished, "\(name) didn't wait for the lock")
        release.signal()
        if !finished { done.wait() }
    }

    @Test func everySpellingChangeWaits() throws {
        let folder = try scratch()
        let store = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let a = DictionaryRule(heard: "a", written: "A")
        let b = DictionaryRule(heard: "b", written: "B")
        expectWaits(folder, "createIfMissing") { try store.createIfMissing() }
        expectWaits(folder, "save heard") { try store.save(heard: "x", written: "X") }
        expectWaits(folder, "remove heard") { try store.remove(heard: "x") }
        expectWaits(folder, "save rule") { try store.save(original: nil, rule: a) }
        expectWaits(folder, "saveWord") { try store.saveWord(original: [], rules: [b]) }
        let removed = try store.remove(a)
        expectWaits(folder, "removeAll") { try store.removeAll([b]) }
        expectWaits(folder, "restore") { try store.restore([FileVocabulary.RemovedEntry(rule: a, index: 0, json: removed.json)]) }
        let preview = try store.previewImport(Data("heard,written\nc,C\n".utf8))
        expectWaits(folder, "import") { try store.importSpellings(preview) }
        let contents = try store.contents()
        expectWaits(folder, "restore contents") { try store.restore(contents: contents) }
    }

    @Test func everyPhraseAndTransformChangeWaits() throws {
        let folder = try scratch()
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let a = Snippet(trigger: "a", expansion: "A")
        expectWaits(folder, "save") { try phrases.save(original: nil, phrase: a) }
        expectWaits(folder, "remove") { try phrases.remove(a) }
        expectWaits(folder, "import") { try phrases.importPhrases([a], expecting: []) }
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        expectWaits(folder, "save transform") { try transforms.save(name: "T", instruction: "x") }
        let id = try transforms.all()[0].id
        expectWaits(folder, "remove transform") { try transforms.remove(id: id) }
    }

    /// A descriptor on the lock of `folder` that holds it until closed, as a stuck process would.
    private func stuck(_ folder: URL) -> Int32 {
        let descriptor = open(folder.appendingPathComponent(LibraryLock.fileName).path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        return descriptor
    }

    private func isHeld(_ folder: URL) -> Bool {
        let descriptor = open(folder.appendingPathComponent(LibraryLock.fileName).path, O_RDWR)
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    /// Runs `body` on another thread, so one that never returns fails the test and doesn't hang it.
    private func expectReturns(_ name: String, unblock: () -> Void, _ body: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            body()
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 10) == .success
        #expect(finished, "\(name) never returned")
        unblock()
        if !finished { done.wait() }
    }

    @Test func aLockThatIsNeverLetGoIsGivenUpOn() throws {
        let folder = try scratch()
        let descriptor = stuck(folder)
        expectReturns("both", unblock: { close(descriptor) }) {
            let clock = ContinuousClock()
            var didSave = false
            let waited = clock.measure { LibraryLock.saving(in: folder, waiting: .milliseconds(50)) { didSave = true } }
            #expect(didSave && waited >= .milliseconds(50))
            var didSync = false
            let result: Void? = LibraryLock.required(in: folder, waiting: .milliseconds(50)) { didSync = true }
            #expect(result == nil && !didSync)
        }
    }

    @Test func aSaveGoesAheadPastAStuckLock() throws {
        let folder = try scratch()
        let descriptor = stuck(folder)
        let store = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        expectReturns("save", unblock: { close(descriptor) }) {
            let waited = ContinuousClock().measure { #expect(throws: Never.self) { try store.save(heard: "a", written: "A") } }
            #expect(waited >= LibraryLock.patience)
        }
        #expect(try store.allRules().count == 1)
        #expect(LibraryLock.patience == .seconds(2))
    }

    @Test(arguments: [false, true])
    func aShortWaitStillGetsTheLock(isRequired: Bool) throws {
        let folder = try scratch()
        let descriptor = stuck(folder)
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            close(descriptor)
        }
        let body = { #expect(isHeld(folder)) }
        if isRequired {
            #expect(LibraryLock.required(in: folder, waiting: .seconds(10), body) != nil)
        } else {
            LibraryLock.saving(in: folder, waiting: .seconds(10), body)
        }
    }

    /// Dictation reads while sync writes.
    @Test func plainReadsDontWait() throws {
        let folder = try scratch()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try words.save(heard: "a", written: "A")
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        _ = LibraryLock.required(in: folder) {
            #expect(words.dictionary().count == 1)
            #expect(phrases.snippets().isEmpty)
        }
    }

    /// Each writer has its own store and so its own descriptor, as the `mcp` process does.
    @Test func writersAtTheSameTimeLoseNothing() throws {
        let url = try scratch().appendingPathComponent("dictionary.json")
        DispatchQueue.concurrentPerform(iterations: 8) { writer in
            let store = FileVocabulary(url: url)
            for word in 0..<25 {
                do { try store.save(original: nil, rule: DictionaryRule(heard: "w\(writer) \(word)", written: "W")) } catch { Issue.record("\(error)") }
            }
        }
        #expect(try FileVocabulary(url: url).allRules().count == 200)
    }

    @Test func savingStillWorksWhenTheLockCantBeMade() throws {
        let folder = try scratch()
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(LibraryLock.fileName), withIntermediateDirectories: false)
        let store = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try store.save(heard: "a", written: "A")
        #expect(try store.allRules().count == 1)
        #expect(LibraryLock.required(in: folder) { true } == nil)
    }
}
