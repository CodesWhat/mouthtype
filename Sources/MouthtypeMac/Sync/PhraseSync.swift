import Foundation
import MouthtypeCore

/// Saved phrases as sync records, keyed by their trigger.
extension FilePhrases: SyncStore {
    var syncKind: SyncKind { .phrase }

    func syncState() -> SyncFileState {
        SyncFile.read(url) { data in
            (try? Self.entries(in: data)).flatMap(Self.records)
        }
    }

    private static func records(_ entries: [Snippet]) -> [String: SyncValue]? {
        var records: [String: SyncValue] = [:]
        for entry in entries {
            guard let value = SyncFile.encode(entry) else { return nil }
            records[triggerKey(entry.trigger)] = value
        }
        return records
    }

    /// A phrase that would take the library past its size limit is left out, and deletes go first to make room.
    func syncApply(_ writes: [SyncWrite], over expected: [String: SyncValue], restoring: Bool) throws -> Set<SyncID> {
        guard let entries = try? read(), let found = Self.records(entries) else { return [] }
        guard found == expected else { throw SyncStop.changed }
        var slots: [Snippet?] = entries
        var positions = Dictionary(uniqueKeysWithValues: entries.enumerated().map { (Self.triggerKey($1.trigger), $0) })
        // What each takes in the file, which also has 3 bytes of its own.
        var costs = entries.map(Self.cost)
        var size = costs.reduce(3, +)
        var accepted: [SyncWrite] = []
        for write in writes where write.value == nil {
            if let position = positions[write.id.key] {
                slots[position] = nil
                size -= costs[position]
            }
            accepted.append(write)
        }
        for write in writes {
            guard let value = write.value, let phrase = Self.phrase(value, key: write.id.key) else { continue }
            let position = positions[write.id.key]
            let cost = Self.cost(phrase)
            let next = size + cost - (position.map { costs[$0] } ?? 0)
            guard next <= Self.sizeLimit else { continue }
            size = next
            if let position {
                slots[position] = phrase
                costs[position] = cost
            } else {
                positions[write.id.key] = slots.count
                slots.append(phrase)
                costs.append(cost)
            }
            accepted.append(write)
        }
        guard !accepted.isEmpty, !restoring || accepted.count == writes.count,
            (try? replace(with: slots.compactMap { $0 }, marks: restoring)) != nil
        else { return [] }
        return try SyncFile.confirm(accepted, at: url, state: syncState)
    }

    /// Nil when the value doesn't decode, breaks a field limit, or wouldn't be kept exactly.
    private static func phrase(_ value: SyncValue, key: String) -> Snippet? {
        guard let phrase = try? JSONDecoder().decode(Snippet.self, from: value.bytes), triggerKey(phrase.trigger) == key,
            (try? validate([phrase])) == [phrase], SyncFile.encode(phrase) == value
        else { return nil }
        return phrase
    }

    /// One entry's bytes in the file, its comma and newline included.
    private static func cost(_ phrase: Snippet) -> Int { ((try? encoded([phrase]))?.count ?? sizeLimit) - 3 }
}
