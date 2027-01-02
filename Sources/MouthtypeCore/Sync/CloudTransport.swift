import CryptoKit
import Foundation

/// `SyncTransport` over a `CloudStore`. One transport is shared by every runner, and it does one thing at a time.
///
/// Record names aren't encrypted, so a name is a keyed hash of the ID, with the key in an encrypted item of its own. That key
/// also tells the data this Mac joined from any that took its place. No records are kept on disk, only which account this Mac
/// syncs with and the key of the data it joined, so every launch reads everything.
public actor CloudTransport: SyncTransport {
    package static let stateFileName = "sync-cloud.json"
    /// The item that holds the name key. It's never a record.
    static let namesItem = "names"
    static let format: Int64 = 1
    static let payloadLimit = 900_000
    static let requestCount = 350
    static let requestBytes = 1_500_000

    private struct State: Codable, Equatable {
        /// A hash of the account's ID.
        var account: String
        /// This Mac has read the data's name key, so finding no zone, or an empty one, means the data was deleted. False only
        /// part way through an encryption reset.
        var joined: Bool
        /// The name key of the data it joined, so finding another means that was deleted and started again. Nil only while a
        /// Mac that never joined is resetting.
        var key: Data?
    }

    private struct Payload: Codable {
        var kind: SyncKind
        var key: String
        var value: Data?
        var editedAt: Int64
        var edit: SyncVersion
        var version: SyncVersion
    }

    private struct Cached {
        var id: SyncID
        var record: SyncRecord
        var tag: Data?
    }

    /// What iCloud held when last read, by record name.
    private struct Cache {
        var token: Data
        var key: Data
        /// The names item's, which every save has to match.
        var namesTag: Data?
        var records: [String: Cached]
    }

    private struct Outgoing {
        var id: SyncID
        var record: SyncRecord
        var item: CloudItem
    }

    private let store: any CloudStore
    private let stateURL: URL
    private var cache: Cache?
    /// The last state loaded or saved. A file that goes missing while this is held isn't a Mac that never joined, which would
    /// bring back data deleted on another.
    private var heldState: State?
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `folder` is where the sync memory is.
    public init(store: any CloudStore, folder: URL) {
        self.store = store
        stateURL = folder.appendingPathComponent(Self.stateFileName)
    }

    public func fetch() async throws -> [SyncID: SyncRecord] {
        try await alone { () async throws -> [SyncID: SyncRecord] in
            do { return try await readZone() } catch let error as CloudError where error == .deletedElsewhere || error == .accountChanged {
                // What was read is no longer anything to send over.
                cache = nil
                throw error
            }
        }
    }

    public func send(_ sends: [SyncSend]) async throws -> Set<SyncID> {
        try await alone { () async throws -> Set<SyncID> in try await save(sends) }
    }

    /// For "Delete from iCloud". It won't delete from an account other than the one this Mac syncs with, or while it can't tell
    /// which that is. Stop every runner first. Clear its memory after iCloud confirms the zone is gone and before this
    /// transport forgets the old zone's identity.
    public func deleteAll(resetMemory: @Sendable () async throws -> Void = {}) async throws {
        try await alone { () async throws -> Void in
            let signedIn = try await store.account()
            if let state = try loadState(), state.account != Self.hash(signedIn) { throw CloudError.accountChanged }
            do { try await deleteZone(of: signedIn) } catch CloudError.zoneMissing {} catch CloudError.zoneDeletedByUser {}
            cache = nil
            try await resetMemory()
            try removeState()
        }
    }

    /// Whether this Mac syncs with an account other than the one signed in. False when it has none yet.
    public func isForAnotherAccount() async throws -> Bool {
        try await alone { () async throws -> Bool in
            // Asked first, so this fails while iCloud can't be reached even with nothing saved.
            let account = try await accountHash()
            guard let state = try loadState() else { return false }
            return account != state.account
        }
    }

    /// For turning sync off, or starting with a new account. iCloud is left as it is. Turn off and reset every runner sharing
    /// this transport first, since a plan made before could otherwise be sent to what comes after.
    public func forget() async throws {
        try await alone { () async throws -> Void in try removeState() }
    }

    /// Actors let calls overlap at every await, so each one waits its turn. A cancelled one still takes its turn, to pass it on.
    private func alone<T: Sendable>(_ body: nonisolated(nonsending) () async throws -> T) async throws -> T {
        if isBusy { await withCheckedContinuation { waiting.append($0) } } else { isBusy = true }
        defer { if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() } }
        try Task.checkCancellation()
        return try await body()
    }

    private func readZone() async throws -> [SyncID: SyncRecord] {
        let account = try await accountHash()
        var state = try loadState()
        if let state, state.account != account { throw CloudError.accountChanged }
        var reset = false, reread = false, named = false, remade = false
        while true {
            do {
                var token = cache?.token
                /// Nil is a removed name.
                var changes: [String: CloudItem?] = [:]
                while true {
                    let page = try await store.changes(since: token)
                    for name in page.removed { changes.updateValue(nil, forKey: name) }
                    for item in page.changed { changes[item.name] = item }
                    token = page.token
                    if !page.moreComing { break }
                }
                // A switch part way through would mix two accounts' records, and nothing read is saved before this.
                try await confirm(account)
                guard let token else { throw CloudError.unreadable }
                let applied: Cache?
                // Another key is other data.
                do { applied = try apply(changes, token: token, known: state?.key) } catch CloudError.deletedElsewhere { try stop(account, &state) }
                guard let next = applied else {
                    // To a joined Mac this is another's new zone, still without its key, and filling it would bring everything back.
                    if state?.joined == true { throw CloudError.deletedElsewhere }
                    // The first Mac here makes the names item, with the key it already knows if there is one. One that loses the
                    // race reads the winner's. Once only, so another Mac that keeps starting the zone over can't hold this one here.
                    if named { throw CloudError.conflict }
                    let key = state?.key ?? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                    do { _ = try await store.save([Self.names(key)]) } catch CloudError.conflict {}
                    named = true
                    continue
                }
                try join(account, &state, key: next.key)
                cache = next
                return Dictionary(uniqueKeysWithValues: next.records.values.map { ($0.id, $0.record) })
            } catch let error as CloudError where error == .zoneMissing || error == .zoneDeletedByUser {
                // Deleted from another Mac or in iCloud settings, and this one mustn't bring it all back. One that hasn't joined
                // has only now had sync turned on, or is resetting. Nothing is made or saved on another account's answer.
                try await confirm(account)
                // Deleted in settings is the user's own doing, so a reset that holds a key stops too.
                if error == .zoneDeletedByUser, state?.key != nil { try stop(account, &state) }
                if state?.joined == true { throw CloudError.deletedElsewhere }
                if remade { throw error }
                remade = true
                cache = nil
                try await store.makeZone()
            } catch CloudError.encryptionReset where !reset {
                reset = true
                cache = nil
                // Not joined until the key has been read back, or a stop before then would look like another Mac's delete.
                let signedIn = try await confirm(account)
                let leaving = State(account: account, joined: false, key: state?.key)
                try saveState(leaving)
                state = leaving
                // The user can have deleted it in iCloud settings since the read.
                do { try await deleteZone(of: signedIn) } catch CloudError.zoneMissing {} catch CloudError.zoneDeletedByUser {
                    try await confirm(account)
                    if state?.key != nil { try stop(account, &state) }
                }
                try await store.makeZone()
            } catch CloudError.expiredToken where !reread {
                reread = true
                cache = nil
            }
        }
    }

    /// The cache with `changes` taken in, or nil when the zone is empty and has no name key yet. Anything that can't be read
    /// throws: a record left out would look like one iCloud doesn't have.
    private func apply(_ changes: [String: CloudItem?], token: Data, known: Data?) throws -> Cache? {
        var changes = changes
        if changes.values.contains(where: { $0.map { $0.format > Self.format } == true }) { throw CloudError.newerFormat }
        var key = cache?.key, namesTag = cache?.namesTag
        if let names = changes.removeValue(forKey: Self.namesItem) {
            if let names {
                guard names.format == Self.format, names.payload.count == 32 else { throw CloudError.unreadable }
                (key, namesTag) = (names.payload, names.tag)
            } else {
                (key, namesTag) = (nil, nil)
            }
        }
        var records = cache?.records ?? [:]
        for (name, item) in changes where item == nil { records[name] = nil }
        let items = changes.values.compactMap { $0 }
        guard let key else {
            guard records.isEmpty, items.isEmpty else { throw CloudError.unreadable }
            return nil
        }
        if let known, known != key { throw CloudError.deletedElsewhere }
        for item in items {
            guard item.format == Self.format, let payload = try? JSONDecoder().decode(Payload.self, from: item.payload) else {
                throw CloudError.unreadable
            }
            let record = SyncRecord(payload.value.map(SyncValue.init), editedAt: payload.editedAt, edit: payload.edit, version: payload.version)
            let id = SyncID(payload.kind, payload.key)
            guard Self.name(id, key: key) == item.name else { throw CloudError.unreadable }
            records[item.name] = Cached(id: id, record: record, tag: item.tag)
        }
        // What was read before has to go by the same key, or two names could hold one ID.
        if let old = cache?.key, old != key, !records.allSatisfy({ Self.name($0.value.id, key: key) == $0.key }) { throw CloudError.unreadable }
        return Cache(token: token, key: key, namesTag: namesTag, records: records)
    }

    private func save(_ sends: [SyncSend]) async throws -> Set<SyncID> {
        // With nothing read there's no telling what iCloud holds.
        guard let key = cache?.key, let state = try loadState() else { return [] }
        guard try await accountHash() == state.account else { throw CloudError.accountChanged }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var outgoing: [Outgoing] = []
        for send in sends.sorted(by: { Self.precedes($0.id, $1.id) }) {
            let name = Self.name(send.id, key: key)
            let held = cache?.records[name]
            guard held?.record == send.expected else { continue }
            let record = send.record
            let payload = try encoder.encode(
                Payload(
                    kind: send.id.kind, key: send.id.key, value: record.value?.bytes, editedAt: record.editedAt, edit: record.edit,
                    version: record.version))
            guard payload.count <= Self.payloadLimit else { continue }
            let item = CloudItem(name: name, format: Self.format, payload: payload, tag: held?.tag)
            outgoing.append(Outgoing(id: send.id, record: record, item: item))
        }
        var requests = Self.requests(outgoing, beside: Self.names(key))
        var taken: Set<SyncID> = []
        var isFirst = true
        while !requests.isEmpty {
            if !isFirst, Task.isCancelled {
                if taken.isEmpty { throw CancellationError() }
                break
            }
            isFirst = false
            let request = requests.removeFirst()
            do {
                // The names item goes with every request. In a zone made again since the read it doesn't match, so nothing goes
                // in under a key that zone doesn't have.
                let saved = try await store.save([Self.names(key, tag: cache?.namesTag)] + request.map(\.item))
                let tags = Dictionary(saved.map { ($0.name, $0.tag) }) { $1 }
                cache?.namesTag = tags[Self.namesItem] ?? nil
                for sent in request {
                    cache?.records[sent.item.name] = Cached(id: sent.id, record: sent.record, tag: tags[sent.item.name] ?? nil)
                    taken.insert(sent.id)
                }
            } catch CloudError.tooManyAtOnce {
                // One record too large by itself is left unsent, and the rest still go.
                if request.count > 1 {
                    let half = request.count / 2
                    requests.insert(contentsOf: [Array(request[..<half]), Array(request[half...])], at: 0)
                }
            } catch CloudError.conflict {
                // Nothing of this request went in. The next run reads again and merges.
                break
            } catch {
                // What earlier requests took is in iCloud, so it has to be remembered.
                if taken.isEmpty { throw error }
                break
            }
        }
        return taken
    }

    /// `SyncID` order, but with removed marks after every member. A split send then never takes an app or website out of one
    /// list before it's in the other.
    private static func precedes(_ a: SyncID, _ b: SyncID) -> Bool {
        func isMark(_ id: SyncID) -> Bool { id.kind == .contextMember && id.key.hasPrefix("removed:") }
        if a.kind == b.kind, isMark(a) != isMark(b) { return isMark(b) }
        return a < b
    }

    private static func names(_ key: Data, tag: Data? = nil) -> CloudItem {
        CloudItem(name: namesItem, format: format, payload: key, tag: tag)
    }

    /// Everything in one request where it fits, so the records of one edit go together. Where it doesn't, the context members
    /// still do if they can. `beside` goes in every request, so it counts toward each one's limits.
    private static func requests(_ outgoing: [Outgoing], beside: CloudItem) -> [[Outgoing]] {
        func fits(_ request: [Outgoing]) -> Bool {
            request.count < requestCount && request.reduce(beside.payload.count) { $0 + $1.item.payload.count } <= requestBytes
        }
        if outgoing.isEmpty { return [] }
        if fits(outgoing) { return [outgoing] }
        let members = outgoing.filter { $0.id.kind == .contextMember }
        let together = fits(members)
        var requests: [[Outgoing]] = [[]]
        var index = 0
        while index < outgoing.count {
            let count = together && outgoing[index].id.kind == .contextMember ? members.count : 1
            let unit = Array(outgoing[index..<index + count])
            index += count
            if fits(requests[requests.count - 1] + unit) { requests[requests.count - 1] += unit } else { requests.append(unit) }
        }
        return requests.filter { !$0.isEmpty }
    }

    /// Canonically equal IDs are one ID to Swift, so the text is composed before it's hashed.
    static func name(_ id: SyncID, key: Data) -> String {
        let text = "\(id.kind.rawValue)\0\(id.key)".precomposedStringWithCanonicalMapping
        return hex(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private func accountHash() async throws -> String { Self.hash(try await store.account()) }

    private static func hash(_ account: String) -> String { hex(SHA256.hash(data: Data("mouthtype-cloud:\(account)".utf8))) }

    private func deleteZone(of signedIn: String) async throws {
        do { try await store.deleteZone(of: signedIn) } catch let error as CloudError where error == .zoneMissing || error == .zoneDeletedByUser {
            throw error
        } catch {
            // iCloud refuses a delete for an account that has since signed out, and the switch is what went wrong.
            if let now = try? await store.account(), now != signedIn { throw CloudError.accountChanged }
            throw error
        }
    }

    /// Nil when there's no file. One that can't be read is never taken for none.
    private func loadState() throws -> State? {
        let data: Data
        do { data = try Data(contentsOf: stateURL) } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if heldState != nil { throw CloudError.unreadable }
            return nil
        } catch { throw CloudError.unreadable }
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { throw CloudError.unreadable }
        heldState = state
        return state
    }

    @discardableResult
    private func confirm(_ account: String) async throws -> String {
        let signedIn = try await store.account()
        guard Self.hash(signedIn) == account else { throw CloudError.accountChanged }
        return signedIn
    }

    /// For a Mac holding a key when the data under it has gone, part way through a reset or not. It's saved as joined, so it
    /// stays stopped whatever it finds next. Call once the account is confirmed.
    private func stop(_ account: String, _ state: inout State?) throws -> Never {
        try join(account, &state)
        throw CloudError.deletedElsewhere
    }

    private func join(_ account: String, _ state: inout State?, key: Data? = nil) throws {
        let joined = State(account: account, joined: true, key: key ?? state?.key)
        guard state != joined else { return }
        try saveState(joined)
        state = joined
    }

    private func saveState(_ state: State) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(state).write(to: stateURL, options: .atomic)
        heldState = state
    }

    private func removeState() throws {
        cache = nil
        do { try FileManager.default.removeItem(at: stateURL) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
        heldState = nil
    }
}
