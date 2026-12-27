import Foundation
import MouthtypeTestSupport
import Testing
@testable import MouthtypeCore

private func transformValue(_ transform: CustomTransform) -> SyncValue { SyncFile.encode(transform)! }

private func write(_ key: String, _ value: SyncValue?) -> SyncWrite { SyncWrite(id: SyncID(.transform, key), value: value) }

@Suite struct SyncTransformTests {
    private func store() -> CustomTransformStore {
        CustomTransformStore(url: TestScratch.folder("sync-transforms").appendingPathComponent("custom-transforms.json"))
    }

    @Test func aTransformReadsBackAsTheSameBytes() throws {
        let store = store()
        let transform = CustomTransform(id: "a/b", name: "Cafe\u{301} \u{1F600}", instruction: "Say caf\u{E9} / \"once\"\n1.50")
        let value = transformValue(transform)
        #expect(store.syncApply([write("a/b", value)]) == [SyncID(.transform, "a/b")])
        #expect(store.syncState() == .records(["a/b": value]))
        try store.save(name: "Other", instruction: "x")
        guard case .records(let records) = store.syncState() else { Issue.record("unreadable"); return }
        #expect(records["a/b"] == value)
        #expect(!String(decoding: value.bytes, as: UTF8.self).contains(#"\/"#))
    }

    @Test func anUpdateKeepsItsPlaceAndANewOneGoesLast() throws {
        let store = store()
        let first = try store.save(name: "First", instruction: "1")
        let second = try store.save(name: "Second", instruction: "2")
        let changed = CustomTransform(id: first.id, name: "First", instruction: "one")
        let new = CustomTransform(id: "new", name: "Third", instruction: "3")
        #expect(store.syncApply([write("new", transformValue(new)), write(first.id, transformValue(changed))]).count == 2)
        #expect(try store.all() == [changed, second, new])
        #expect(store.syncApply([write(second.id, nil)]) == [SyncID(.transform, second.id)])
        #expect(try store.all() == [changed, new])
    }

    @Test func aBadValueIsRefusedOnItsOwn() throws {
        let store = store()
        let good = CustomTransform(id: "good", name: "Good", instruction: "do it")
        let bad: [String: SyncValue] = [
            "reserved": transformValue(.init(id: "reserved", name: "Clean up", instruction: "x")),
            "long": transformValue(.init(id: "long", name: String(repeating: "n", count: 41), instruction: "x")),
            "wordy": transformValue(.init(id: "wordy", name: "W", instruction: String(repeating: "i", count: 501))),
            "blank": transformValue(.init(id: "blank", name: " ", instruction: "x")),
            "spaced": transformValue(.init(id: "spaced", name: "two  spaces", instruction: "x")),
            "elsewhere": transformValue(.init(id: "other", name: "Other", instruction: "x")),
            "extra": SyncValue(Data(#"{"id":"extra","instruction":"x","name":"E","newer":1}"#.utf8)),
            "junk": SyncValue(Data("junk".utf8)),
        ]
        let writes = bad.map { write($0.key, $0.value) } + [write("good", transformValue(good))]
        #expect(store.syncApply(writes) == [SyncID(.transform, "good")])
        #expect(try store.all() == [good])
    }

    @Test func syncedOnesMayShareANameAndPassTheCap() throws {
        let store = store()
        let many = (0..<25).map { CustomTransform(id: "\($0)", name: "Same", instruction: "i\($0)") }
        #expect(store.syncApply(many.map { write($0.id, transformValue($0)) }).count == 25)
        #expect(try store.all().count == 25)
        // What the user adds or edits is still checked.
        #expect(throws: CustomTransform.Problem.tooMany) { try store.save(name: "One more", instruction: "x") }
        #expect(throws: CustomTransform.Problem.duplicateName) { try store.save(name: "Same", instruction: "x", replacing: "0") }
        try store.save(name: "Renamed", instruction: "x", replacing: "0")
        #expect(try store.all().count == 25)
    }

    @Test func missingEmptyAndBrokenFilesAreToldApart() throws {
        let store = store()
        #expect(store.syncState() == .missing)
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"transforms":[]}"#.utf8).write(to: store.url)
        #expect(store.syncState() == .records([:]))
        for broken in [
            "not json", "[]",
            #"{"version":1,"transforms":[{"id":"a","name":"A","instruction":"x"},{"id":"a","name":"B","instruction":"y"}]}"#,
        ] {
            try Data(broken.utf8).write(to: store.url)
            #expect(store.syncState() == .unreadable, "\(broken)")
            #expect(store.syncApply([write("new", transformValue(.init(id: "new", name: "N", instruction: "x")))]) == [])
            #expect(try Data(contentsOf: store.url) == Data(broken.utf8))
        }
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
        #expect(store.syncState() == .unreadable)
    }

    @Test func aForgottenKindKeepsTheCounterAndTheOtherKinds() {
        var mac = SimulatedMac("me", records: [.phrase: [:], .spelling: [:]])
        mac.type(SyncID(.phrase, "p"), "a", at: 1)
        mac.memory.joinedKinds = [.phrase, .spelling]
        mac.type(SyncID(.phrase, "p"), "b", at: 2)
        mac.type(SyncID(.spelling, "s"), "c", at: 3)
        let counter = mac.memory.lastCounter
        mac.memory.writing[SyncID(.phrase, "w")] = SyncIncoming(entry: mac.memory.entries[SyncID(.phrase, "p")]!, replacing: nil)
        mac.memory.refused = mac.memory.writing
        mac.memory.forget(.phrase)
        #expect(Set(mac.memory.entries.keys) == [SyncID(.spelling, "s")])
        #expect(mac.memory.joinedKinds == [.spelling])
        #expect(mac.memory.writing.isEmpty && mac.memory.refused.isEmpty)
        #expect(mac.memory.lastCounter == counter)
    }
}
