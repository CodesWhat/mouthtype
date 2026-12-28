import Darwin
import Foundation
import MouthtypeTestSupport
import Testing
import os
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
        #expect(try store.syncApply([spelling("a", json)]) == [SyncID(.spelling, "a")])
        #expect(store.syncState() == .records(["a": value(json)]))
        // The app's own rewrite of the file leaves it alone too.
        try store.save(original: nil, rule: DictionaryRule(heard: "other", written: "Other"))
        #expect(records(store)["a"].map { Data($0.utf8) } == Data(json.utf8))
        #expect(FileVocabulary(url: store.url).status == .loaded(count: 2))
    }

    /// Whatever a hand-written file holds, what's read from it can be written elsewhere and read as the same bytes.
    @Test(arguments: ["1.0", "1e2", "-0.0", "-0", "0.1", "123456789012345678901234567890", "0.12345678901234567890123", "18446744073709551615", "2.5e-400"])
    func aHandWrittenNumberSettles(_ number: String) throws {
        let source = try store("[{\"heard\": \"a\", \"written\": \"A\", \"n\": \(number)}]")
        guard case .records(let read) = source.syncState() else {
            Issue.record("unreadable")
            return
        }
        let other = try store()
        #expect(try other.syncApply([SyncWrite(id: SyncID(.spelling, "a"), value: read["a"])]) == [SyncID(.spelling, "a")])
        #expect(other.syncState() == .records(read))
    }

    @Test func aNumberTooBigToReadMakesTheFileUnreadable() throws {
        #expect(try store(#"[{"heard":"a","written":"A","n":1E400}]"#).syncState() == .unreadable)
    }

    /// The exact bytes, so a change in how the system orders or escapes JSON is noticed. Macs that differ there would see each
    /// other's values as edits.
    @Test func aValueHasTheseBytes() throws {
        let store = try store(
            #"[{"written":"a\/b \"c\" \\ \n\t\u0001\u2028 caf\u00e9 cafe\u0301 \ud83d\ude00","heard":"a","Zed":1.5,"b":null,"a10":1,"a2":0.1,"\u00e9":[1,{"y":true,"x":2}]}]"#
        )
        #expect(
            records(store)["a"]
                == #"{"a2":0.10000000000000001,"a10":1,"b":null,"é":[1,{"x":2,"y":true}],"heard":"a","starred":false,"written":"a/b \"c\" \\ \n\t\u0001"#
                + "\u{2028} caf\u{E9} cafe\u{301} \u{1F600}\",\"Zed\":1.5}")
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
        #expect(try store.syncApply(writes).count == 2)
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
        #expect(try store.syncApply(writes).count == 3)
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
        #expect(try store.syncApply(writes) == [SyncID(.spelling, "good")])
        #expect(try store.allRules().map(\.heard) == ["good"])
    }

    @Test func nothingToTakeLeavesTheFileAlone() throws {
        let store = try store()
        #expect(try store.syncApply([spelling("junk", "junk")]) == [])
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test(arguments: [
        "not json", "{}", "[1]", #"[{"heard":"a"}]"#, #"[{"heard":"a","written":"A"},{"heard":"A","written":"B"}]"#,
        #"[{"heard":" ","written":"A"}]"#, #"[{"heard":"a","written":"A","starred":1}]"#,
    ])
    func aFileThatBreaksARuleIsUnreadableAndKept(_ text: String) throws {
        let store = try store(text)
        #expect(store.syncState() == .unreadable)
        #expect(try store.syncApply([spelling("z", #"{"heard":"z","starred":false,"written":"Z"}"#)]) == [])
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
        #expect(try store.syncApply([spelling("b", #"{"heard":"b","starred":false,"written":"B"}"#)]).count == 1)
        #expect(try store.allRules().map(\.heard) == ["a", "b"])
    }

    @Test func aWriteThatFailsIsntTaken() throws {
        let store = try store("[]\n")
        let folder = store.url.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        #expect(try store.syncApply([spelling("b", #"{"heard":"b","starred":false,"written":"B"}"#)]) == [])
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
        #expect(try store.syncApply([write]) == [write.id])
        #expect(store.syncState() == .records(["my phrase": write.value!]))
        #expect(try store.all() == [Snippet(trigger: "my phrase", expansion: expansion)])
        try store.save(original: nil, phrase: Snippet(trigger: "other", expansion: "o"))
        #expect(records(store)["my phrase"].map { Data($0.utf8) } == write.value?.bytes)
        #expect(!String(decoding: write.value!.bytes, as: UTF8.self).contains(#"\/"#))
    }

    @Test func aValueHasTheseBytes() {
        let phrase = Snippet(trigger: "t", expansion: "a/b \"c\" \\ \n\t\u{1}\u{2028} caf\u{E9} \u{1F600}")
        #expect(
            SyncFile.encode(phrase)?.bytes
                == Data((#"{"expansion":"a/b \"c\" \\ \n\t\u0001"# + "\u{2028} caf\u{E9} \u{1F600}\",\"trigger\":\"t\"}").utf8))
    }

    @Test func anUpdateKeepsItsPlaceAndANewOneGoesLast() throws {
        let store = try store()
        try store.save(original: nil, phrase: Snippet(trigger: "one", expansion: "1"))
        try store.save(original: nil, phrase: Snippet(trigger: "Two", expansion: "2"))
        try store.save(original: nil, phrase: Snippet(trigger: "three", expansion: "3"))
        let gone = SyncWrite(id: SyncID(.phrase, "one"), value: nil)
        #expect(try store.syncApply([phrase("four", "4"), gone, phrase("two", "II")]).count == 3)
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
        #expect(try store.syncApply(writes) == [SyncID(.phrase, "good")])
        #expect(try store.all() == [Snippet(trigger: "good", expansion: "x")])
    }

    @Test func whatWouldPassOneMegabyteIsRefusedAndTheRestGoThrough() throws {
        let store = try store()
        let big = String(repeating: "b", count: 16_000)
        #expect(try store.syncApply((0..<64).map { phrase("big \($0)", big) }).count == 64)
        // About 21 KB is left.
        let writes = [phrase("fits", big), phrase("too big", big), phrase("small", "s")]
        let taken = try store.syncApply(writes)
        #expect(taken == [writes[0].id, writes[2].id])
        #expect(try store.all().count == 66)
        #expect(try Data(contentsOf: store.url).count <= 1_048_576)
        // A delete makes room for what's written with it.
        let swap = [phrase("swapped in", big), SyncWrite(id: SyncID(.phrase, "big 0"), value: nil)]
        #expect(try store.syncApply(swap).count == 2)
    }

    @Test(arguments: [
        "not json", "{}", #"[{"trigger":"a","expansion":"x"},{"trigger":"A","expansion":"y"}]"#, #"[{"trigger":" ","expansion":"x"}]"#,
    ])
    func aFileThatBreaksARuleIsUnreadableAndKept(_ text: String) throws {
        let store = try store(text)
        #expect(store.syncState() == .unreadable)
        #expect(try store.syncApply([phrase("z", "z")]) == [])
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

/// Putting a lost library back, and a file that can't be checked once it's replaced.
extension SyncStore {
    /// Writes over whatever the file holds now, for tests with no plan to hold it to.
    fileprivate func syncApply(_ writes: [SyncWrite], restoring: Bool = false) throws -> Set<SyncID> {
        var found: [String: SyncValue] = [:]
        if case .records(let records) = syncState() { found = records }
        return try syncApply(writes, over: found, restoring: restoring)
    }
}

@Suite struct SyncStoreWriteTests {
    private struct Case {
        var store: any SyncStore
        var url: URL
        var write: SyncWrite
        var bad: SyncWrite
    }

    private func cases() throws -> [Case] {
        let folder = try scratch()
        try Data("{}".utf8).write(to: folder.appendingPathComponent("sync-memory.json"))
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        let transform = CustomTransform(id: "t", name: "T", instruction: "x")
        return [
            Case(
                store: words, url: words.url, write: spelling("a", #"{"heard":"a","starred":false,"written":"A"}"#), bad: spelling("z", "junk")),
            Case(store: phrases, url: phrases.url, write: phrase("b", "B"), bad: SyncWrite(id: SyncID(.phrase, "z"), value: value("junk"))),
            Case(
                store: transforms, url: transforms.url, write: SyncWrite(id: SyncID(.transform, "t"), value: SyncFile.encode(transform)),
                bad: SyncWrite(id: SyncID(.transform, "z"), value: value("junk"))),
        ]
    }

    @Test func puttingBackIsAllOrNothingAndMarksAFileItStarts() throws {
        for item in try cases() {
            let kind = item.store.syncKind
            #expect(try item.store.syncApply([item.write, item.bad], restoring: true) == [], "\(kind)")
            #expect(!FileManager.default.fileExists(atPath: item.url.path), "\(kind)")
            #expect(try item.store.syncApply([item.write], restoring: true) == [item.write.id], "\(kind)")
            #expect(SyncMarker.exists(kind, in: item.url.deletingLastPathComponent()), "\(kind)")
        }
    }

    enum Damage: CaseIterable {
        case flushFails, unreadable, holdsSomethingElse
    }

    @Test(arguments: Damage.allCases)
    func aReplacedFileThatCantBeCheckedIsntARefusal(_ damage: Damage) throws {
        for item in try cases() {
            let kind = item.store.syncKind
            #expect(throws: SyncStop.unconfirmed, "\(kind)") {
                try SyncFile.$onLibraryFlush.withValue({ url in
                    switch damage {
                    case .flushFails: return false
                    case .unreadable: try? Data("junk".utf8).write(to: url)
                    case .holdsSomethingElse: try? Data((kind == .transform ? #"{"version":1,"transforms":[]}"# : "[]").utf8).write(to: url)
                    }
                    return true
                }) { _ = try item.store.syncApply([item.write]) }
            }
        }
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

    /// Each marker's path is a link into a folder that isn't there, so none can be written.
    private func blockMarkers(_ folder: URL) throws {
        for kind in [SyncKind.spelling, .phrase, .transform] {
            try FileManager.default.createSymbolicLink(
                at: SyncMarker.url(kind, in: folder), withDestinationURL: folder.appendingPathComponent("nowhere/marker"))
        }
    }

    @Test func noFileIsStartedWithoutItsMarker() throws {
        let folder = try folder()
        try blockMarkers(folder)
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        let a = DictionaryRule(heard: "a", written: "A")
        let phrase = Snippet(trigger: "a", expansion: "A")
        let preview = try words.previewImport(Data("heard,written\nc,C\n".utf8))
        let removed = FileVocabulary.RemovedEntry(rule: a, index: 0, json: Data(#"{"heard":"a","written":"A"}"#.utf8))
        let changes: [(String, () throws -> Void)] = [
            ("createIfMissing", { try words.createIfMissing() }),
            ("save heard", { try words.save(heard: "x", written: "X") }),
            ("save rule", { try words.save(original: nil, rule: a) }),
            ("saveWord", { try words.saveWord(original: [], rules: [a]) }),
            ("restore removed", { try words.restore([removed]) }),
            ("import", { try words.importSpellings(preview) }),
            ("restore contents", { try words.restore(contents: Data("[]\n".utf8)) }),
            ("save phrase", { try phrases.save(original: nil, phrase: phrase) }),
            ("import phrases", { try phrases.importPhrases([phrase], expecting: []) }),
            ("save transform", { try transforms.save(name: "T", instruction: "x") }),
        ]
        for (name, change) in changes {
            #expect(throws: (any Error).self, "\(name)") { try change() }
        }
        for url in [words.url, phrases.url, transforms.url] { #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent)") }
    }

    @Test func withoutSyncMemoryNoMarkerIsNeeded() throws {
        let folder = try folder(synced: false)
        try blockMarkers(folder)
        #expect(throws: Never.self) { try changeEach(folder) }
    }

    /// Sync has already dealt with a lost file before it writes one.
    @Test func syncsOwnWritesArentMarked() throws {
        let folder = try folder()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        #expect(try words.syncApply([spelling("a", #"{"heard":"a","starred":false,"written":"A"}"#)]).count == 1)
        #expect(try phrases.syncApply([phrase("b", "B")]).count == 1)
        let transform = CustomTransform(id: "t", name: "T", instruction: "x")
        #expect(try transforms.syncApply([SyncWrite(id: SyncID(.transform, "t"), value: SyncFile.encode(transform))]).count == 1)
        #expect(try markers(folder).isEmpty)
    }
}

/// Every change the app makes to a library waits for the lock that sync holds.
@Suite struct SyncStoreLockTests {
    /// Holds the lock of `folder` while `change` starts, and lets go only once `change` has found it held.
    private func expectWaits(_ folder: URL, _ name: String, _ change: @escaping @Sendable () throws -> Void) {
        let descriptor = stuck(folder)
        let contended = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            LibraryLock.$onContention.withValue({ contended.signal() }) {
                do { try change() } catch { Issue.record("\(name): \(error)") }
            }
            done.signal()
        }
        #expect(contended.wait(timeout: .now() + 10) == .success, "\(name) didn't wait for the lock")
        close(descriptor)
        #expect(done.wait(timeout: .now() + 10) == .success, "\(name) never returned")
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
        if !finished { _ = done.wait(timeout: .now() + 10) }
    }

    @Test func aLockThatIsNeverLetGoIsGivenUpOn() throws {
        let folder = try scratch()
        let descriptor = stuck(folder)
        expectReturns("both", unblock: { close(descriptor) }) {
            let clock = ContinuousClock()
            var didRun = false
            let waited = clock.measure {
                #expect(throws: LibraryLock.Busy.self) { try LibraryLock.saving(in: folder, waiting: .milliseconds(50)) { didRun = true } }
            }
            #expect(!didRun && waited >= .milliseconds(50))
            let result: Void? = LibraryLock.required(in: folder, waiting: .milliseconds(50)) { didRun = true }
            #expect(result == nil && !didRun)
        }
    }

    /// The changes run side by side, so the whole test waits the limit once.
    @Test func everyChangeIsRefusedPastAStuckLock() throws {
        let folder = try scratch()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let transforms = CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json"))
        let a = DictionaryRule(heard: "a", written: "A")
        let phrase = Snippet(trigger: "a", expansion: "A")
        try words.save(original: nil, rule: a)
        try phrases.save(original: nil, phrase: phrase)
        let saved = try transforms.save(name: "T", instruction: "x")
        let preview = try words.previewImport(Data("heard,written\nc,C\n".utf8))
        let removed = FileVocabulary.RemovedEntry(rule: a, index: 0, json: Data(#"{"heard":"z","written":"Z"}"#.utf8))
        let changes: [(String, @Sendable () throws -> Void)] = [
            ("save heard", { try words.save(heard: "x", written: "X") }),
            ("remove heard", { try words.remove(heard: "a") }),
            ("save rule", { try words.save(original: a, rule: DictionaryRule(heard: "a", written: "B")) }),
            ("saveWord", { try words.saveWord(original: [a], rules: []) }),
            ("removeAll", { try words.removeAll([a]) }),
            ("restore", { try words.restore([removed]) }),
            ("import", { try words.importSpellings(preview) }),
            ("restore contents", { try words.restore(contents: nil) }),
            ("save phrase", { try phrases.save(original: phrase, phrase: Snippet(trigger: "a", expansion: "B")) }),
            ("remove phrase", { try phrases.remove(phrase) }),
            ("import phrases", { try phrases.importPhrases([Snippet(trigger: "c", expansion: "C")], expecting: [phrase]) }),
            ("save transform", { try transforms.save(name: "U", instruction: "x") }),
            ("remove transform", { try transforms.remove(id: saved.id) }),
        ]
        let files = [words.url, phrases.url, transforms.url]
        let before = try files.map { try Data(contentsOf: $0) }
        let descriptor = stuck(folder)
        let done = DispatchSemaphore(value: 0)
        let refused = OSAllocatedUnfairLock(initialState: Set<String>())
        let waited = ContinuousClock().measure {
            // A thread each, so they all wait at once however few cores there are.
            for (name, change) in changes {
                Thread.detachNewThread {
                    do { try change() } catch is LibraryLock.Busy { _ = refused.withLock { $0.insert(name) } } catch {}
                    done.signal()
                }
            }
            let deadline = DispatchTime.now() + 20
            for (name, _) in changes { #expect(done.wait(timeout: deadline) == .success, "\(name) never returned") }
        }
        close(descriptor)
        #expect(refused.withLock { $0 } == Set(changes.map(\.0)))
        #expect(waited >= LibraryLock.patience)
        #expect(try files.map { try Data(contentsOf: $0) } == before)
        #expect(LibraryLock.patience == .seconds(2))
        #expect(LibraryLock.Busy().errorDescription == "Another program is changing your library. Try again.")
    }

    /// Opening a file that's there changes nothing, so it doesn't wait.
    @Test func openingADictionaryThatsThereDoesntWait() throws {
        let folder = try scratch()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try words.save(heard: "a", written: "A")
        let descriptor = stuck(folder)
        expectReturns("open", unblock: { close(descriptor) }) {
            let waited = ContinuousClock().measure { #expect(throws: Never.self) { try words.createIfMissing() } }
            #expect(waited < .seconds(1))
        }
    }

    /// Another writer has read the file and not yet replaced it. A save that went ahead now would be undone.
    @Test func aWriterPausedBetweenItsReadAndItsReplaceLosesNothing() throws {
        let folder = try scratch()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try words.save(heard: "a", written: "A")
        let read = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = LibraryLock.required(in: folder) {
                let text = String(decoding: (try? Data(contentsOf: words.url)) ?? Data(), as: UTF8.self)
                read.signal()
                _ = resume.wait(timeout: .now() + 10)
                let added = text.replacingOccurrences(of: "\n]", with: ",\n  { \"heard\": \"b\", \"written\": \"B\" }\n]")
                try? Data(added.utf8).write(to: words.url, options: .atomic)
            }
            done.signal()
        }
        #expect(read.wait(timeout: .now() + 10) == .success)
        #expect(throws: LibraryLock.Busy.self) { try words.save(heard: "c", written: "C") }
        resume.signal()
        #expect(done.wait(timeout: .now() + 10) == .success)
        #expect(try words.allRules().map(\.heard) == ["a", "b"])
        try words.save(heard: "c", written: "C")
        #expect(try words.allRules().map(\.heard) == ["a", "b", "c"])
    }

    @Test(arguments: [false, true])
    func aShortWaitStillGetsTheLock(isRequired: Bool) throws {
        let folder = try scratch()
        let descriptor = stuck(folder)
        let isLetGo = OSAllocatedUnfairLock(initialState: false)
        let letGo: @Sendable () -> Void = {
            isLetGo.withLock {
                guard !$0 else { return }
                close(descriptor)
                $0 = true
            }
        }
        defer { letGo() }
        let body = { #expect(isLetGo.withLock { $0 } && isHeld(folder)) }
        // The holder lets go when the wait finds it, so it was held and then had.
        try LibraryLock.$onContention.withValue(letGo) {
            if isRequired {
                #expect(LibraryLock.required(in: folder, waiting: .seconds(10), body) != nil)
            } else {
                try LibraryLock.saving(in: folder, waiting: .seconds(10), body)
            }
        }
    }

    /// `flock` doesn't need to write, so a lock file that lost its write permission still keeps others out.
    @Test func aLockFileThatCantBeWrittenStillLocks() throws {
        let folder = try scratch()
        let descriptor = stuck(folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: folder.appendingPathComponent(LibraryLock.fileName).path)
        #expect(throws: LibraryLock.Busy.self) { try LibraryLock.saving(in: folder, waiting: .milliseconds(50)) {} }
        close(descriptor)
        #expect(LibraryLock.required(in: folder) { true } == true)
    }

    /// Dictation reads while sync writes.
    @Test func plainReadsDontWait() throws {
        let folder = try scratch()
        let words = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try words.save(heard: "a", written: "A")
        let phrases = FilePhrases(url: folder.appendingPathComponent("phrases.json"))
        let descriptor = stuck(folder)
        expectReturns("reads", unblock: { close(descriptor) }) {
            let waited = ContinuousClock().measure {
                #expect(words.dictionary().count == 1)
                #expect(phrases.snippets().isEmpty)
                #expect((try? words.allRules().count) == 1)
            }
            #expect(waited < .seconds(1))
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
        // A link into a folder that isn't there: the lock can't be opened.
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent(LibraryLock.fileName), withDestinationURL: folder.appendingPathComponent("nowhere/lock"))
        let store = FileVocabulary(url: folder.appendingPathComponent("dictionary.json"))
        try store.save(heard: "a", written: "A")
        #expect(try store.allRules().count == 1)
        #expect(LibraryLock.required(in: folder) { true } == nil)
    }
}

/// What a store is told the file held has to be what it builds the new one from.
@Suite struct SyncStoreExpectationTests {
    private func stores(_ folder: URL) throws -> [any SyncStore] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return [
            FileVocabulary(url: folder.appendingPathComponent("dictionary.json")),
            FilePhrases(url: folder.appendingPathComponent("phrases.json")),
            CustomTransformStore(url: folder.appendingPathComponent("custom-transforms.json")),
        ]
    }

    @Test func aFileThatHoldsSomethingElseIsLeftAsItIs() throws {
        let folder = TestScratch.folder("sync-expected")
        for store in try stores(folder) {
            let delete = [SyncWrite(id: SyncID(store.syncKind, "gone"), value: nil)]
            let expected = ["gone": SyncValue(Data("{}".utf8))]
            #expect(throws: SyncStop.changed) { try store.syncApply(delete, over: expected, restoring: false) }
            #expect(!FileManager.default.fileExists(atPath: store.url.path), "\(store.syncKind.rawValue)")
        }
    }
}
