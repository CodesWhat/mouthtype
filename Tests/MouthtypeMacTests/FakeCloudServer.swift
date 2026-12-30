import Foundation
import os
@testable import MouthtypeCore

/// iCloud's private databases, one per account: a zone each, with change tags, change tokens, paging and atomic saves.
/// Any number of `FakeCloudStore`s share it.
actor FakeCloudServer {
    enum Call: Hashable, Sendable { case account, makeZone, deleteZone, changes, save }

    enum Fault: Sendable {
        /// Fails before anything is done.
        case error(CloudError)
        /// Does it, then fails, so the caller can't tell.
        case lostReply
    }

    private struct Row {
        var item: CloudItem
        var seq: Int
    }

    private struct Zone {
        var generation: Int
        var rows: [String: Row] = [:]
        var removed: [String: Int] = [:]
        var seq = 0
    }

    private struct Token: Codable {
        var generation: Int
        var seq: Int
    }

    private var zones: [String: Zone] = [:]
    private var deletedByUser: Set<String> = []
    private var needsReset: Set<String> = []
    private var faults: [(call: Call, after: Int, fault: Fault)] = []
    private var counter = 0
    private var pageSize = 100
    private var itemLimit = 400
    private var byteLimit = 2_000_000
    /// Run as a call arrives, to hold it or to get something in between.
    private var before: (@Sendable (Call) async -> Void)?
    private(set) var log: [Call] = []
    /// The names in each save that reached the zone.
    private(set) var requests: [[String]] = []
    /// Every item any save offered.
    private(set) var offered: [CloudItem] = []
    /// The token each read of the zone started from.
    private(set) var readTokens: [Data?] = []

    nonisolated func store(_ account: String = "me") -> FakeCloudStore { FakeCloudStore(server: self, account: account) }

    func set(pageSize: Int = 100, itemLimit: Int = 400, byteLimit: Int = 2_000_000) {
        self.pageSize = pageSize
        self.itemLimit = itemLimit
        self.byteLimit = byteLimit
    }

    /// Fails the call of this kind that comes after `after` more of them.
    func fail(_ call: Call, _ fault: Fault, after: Int = 0) { faults.append((call, after, fault)) }

    func clearFaults() { faults = [] }

    func onCall(_ hook: (@Sendable (Call) async -> Void)?) { before = hook }

    func clearLog() {
        log = []
        requests = []
        readTokens = []
    }

    func count(_ call: Call) -> Int { log.count { $0 == call } }

    func hasZone(_ account: String = "me") -> Bool { zones[account] != nil }

    func items(_ account: String = "me") -> [String: CloudItem] { (zones[account]?.rows ?? [:]).mapValues(\.item) }

    /// Changes an item as another app version or a dashboard could.
    func put(_ item: CloudItem, account: String = "me") {
        guard var zone = zones[account] else { return }
        var item = item
        item.tag = newTag()
        zone.seq += 1
        zone.rows[item.name] = Row(item: item, seq: zone.seq)
        zone.removed[item.name] = nil
        zones[account] = zone
    }

    func remove(_ name: String, account: String = "me") {
        guard var zone = zones[account] else { return }
        zone.seq += 1
        zone.rows[name] = nil
        zone.removed[name] = zone.seq
        zones[account] = zone
    }

    /// Every token handed out so far stops working.
    func expireTokens(_ account: String = "me") {
        counter += 1
        zones[account]?.generation = counter
    }

    /// The user's encrypted data was reset: the zone is no use until it's deleted and made again.
    func resetEncryption(_ account: String = "me") { needsReset.insert(account) }

    /// The user deleted the app's data in iCloud settings.
    func deleteFromSettings(_ account: String = "me") {
        zones[account] = nil
        needsReset.remove(account)
        deletedByUser.insert(account)
    }

    /// Another Mac deletes the zone and makes it again, with nothing in it yet.
    func replaceZone(_ account: String = "me") {
        guard zones[account] != nil else { return }
        counter += 1
        zones[account] = Zone(generation: counter)
    }

    private func newTag() -> Data {
        counter += 1
        return Data("tag-\(counter)".utf8)
    }

    /// Logs the call and returns whether its reply is to be lost.
    private func arrive(_ call: Call) async throws -> Bool {
        log.append(call)
        await before?(call)
        var fired: Fault?
        for index in faults.indices where faults[index].call == call {
            if faults[index].after > 0 {
                faults[index].after -= 1
            } else {
                fired = faults.remove(at: index).fault
                break
            }
        }
        switch fired {
        case .error(let error): throw error
        case .lostReply: return true
        case nil: return false
        }
    }

    private func zone(_ account: String) throws -> Zone {
        if deletedByUser.contains(account) { throw CloudError.zoneDeletedByUser }
        guard let zone = zones[account] else { throw CloudError.zoneMissing }
        if needsReset.contains(account) { throw CloudError.encryptionReset }
        return zone
    }

    func account(_ account: String) async throws -> String {
        _ = try await arrive(.account)
        return account
    }

    func makeZone(_ account: String) async throws {
        let isLost = try await arrive(.makeZone)
        deletedByUser.remove(account)
        if zones[account] == nil {
            counter += 1
            zones[account] = Zone(generation: counter)
        }
        if isLost { throw CloudError.offline }
    }

    func deleteZone(of account: String, signedIn: @Sendable () -> String) async throws {
        let isLost = try await arrive(.deleteZone)
        guard account == signedIn() else { throw CloudError.other("Invalid Arguments") }
        if deletedByUser.contains(account) { throw CloudError.zoneDeletedByUser }
        guard zones.removeValue(forKey: account) != nil else { throw CloudError.zoneMissing }
        needsReset.remove(account)
        if isLost { throw CloudError.offline }
    }

    func changes(_ account: String, since data: Data?) async throws -> CloudPage {
        readTokens.append(data)
        let isLost = try await arrive(.changes)
        if isLost { throw CloudError.offline }
        let zone = try zone(account)
        var since = 0
        if let data {
            let token = try JSONDecoder().decode(Token.self, from: data)
            guard token.generation == zone.generation else { throw CloudError.expiredToken }
            since = token.seq
        }
        var found: [(seq: Int, name: String, item: CloudItem?)] = zone.rows.filter { $0.value.seq > since }
            .map { ($0.value.seq, $0.key, $0.value.item) }
        if data != nil { found += zone.removed.filter { $0.value > since }.map { ($0.value, $0.key, nil) } }
        found.sort { $0.seq < $1.seq }
        let page = found.prefix(pageSize)
        let moreComing = found.count > page.count
        let token = Token(generation: zone.generation, seq: moreComing ? page.last!.seq : zone.seq)
        return CloudPage(
            changed: page.compactMap(\.item), removed: page.filter { $0.item == nil }.map(\.name),
            token: try JSONEncoder().encode(token), moreComing: moreComing)
    }

    func save(_ account: String, _ items: [CloudItem]) async throws -> [CloudItem] {
        let isLost = try await arrive(.save)
        var zone = try zone(account)
        if items.count > itemLimit || items.reduce(0, { $0 + $1.payload.count }) > byteLimit { throw CloudError.tooManyAtOnce }
        precondition(Set(items.map(\.name)).count == items.count, "a name twice in one request")
        requests.append(items.map(\.name))
        offered += items
        // A tag only matches the row it came from, and no tag only matches no row.
        guard items.allSatisfy({ zone.rows[$0.name]?.item.tag == $0.tag }) else { throw CloudError.conflict }
        var saved: [CloudItem] = []
        for var item in items {
            item.tag = newTag()
            zone.seq += 1
            zone.rows[item.name] = Row(item: item, seq: zone.seq)
            zone.removed[item.name] = nil
            saved.append(item)
        }
        zones[account] = zone
        if isLost { throw CloudError.offline }
        return saved
    }
}

/// One Mac's way into the server, signed in to an account that can be switched.
struct FakeCloudStore: CloudStore {
    let server: FakeCloudServer
    private let signedIn: OSAllocatedUnfairLock<String>

    init(server: FakeCloudServer, account: String) {
        self.server = server
        signedIn = OSAllocatedUnfairLock(initialState: account)
    }

    func signIn(_ account: String) { signedIn.withLock { $0 = account } }

    private var id: String { signedIn.withLock { $0 } }

    func account() async throws -> String { try await server.account(id) }
    func makeZone() async throws { try await server.makeZone(id) }
    func deleteZone(of account: String) async throws { try await server.deleteZone(of: account) { id } }
    func changes(since token: Data?) async throws -> CloudPage { try await server.changes(id, since: token) }
    func save(_ items: [CloudItem]) async throws -> [CloudItem] { try await server.save(id, items) }
}
