import Foundation
import MouthtypeCore

/// Saved spellings as sync records: one per entry, keyed by its heard phrase, the value being the whole JSON object with
/// unknown keys kept.
extension FileVocabulary: SyncStore {
    var syncKind: SyncKind { .spelling }

    func syncState() -> SyncFileState { SyncFile.read(url) { syncRecords(in: $0) } }

    /// Additions alone leave the text already in the file as it was. Anything else rewrites the list, as saving does.
    func syncApply(_ writes: [SyncWrite], over expected: [String: SyncValue], restoring: Bool) throws -> Set<SyncID> {
        let original: Data?
        do { original = try Data(contentsOf: url) } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            original = nil
        } catch { return [] }
        guard let entries = try? managedEntries(contents: original), let before = original.map({ syncRecords(in: $0) }) ?? [:] else { return [] }
        guard before == expected else { throw SyncStop.changed }

        var slots: [[String: Any]?] = entries
        let positions = Dictionary(uniqueKeysWithValues: entries.enumerated().map { (Self.heardKey(Self.rule($1).heard), $0) })
        var added: [[String: Any]] = []
        var wanted = before
        var accepted: [SyncWrite] = []
        var isAppendOnly = true
        for write in writes {
            let position = positions[write.id.key]
            if let value = write.value {
                guard let entry = syncEntry(value, key: write.id.key, restoring: restoring) else { continue }
                if let position {
                    slots[position] = entry
                    isAppendOnly = false
                } else {
                    added.append(entry)
                }
            } else if let position {
                slots[position] = nil
                isAppendOnly = false
            }
            wanted[write.id.key] = write.value
            accepted.append(write)
        }
        guard !accepted.isEmpty, !restoring || accepted.count == writes.count else { return [] }

        var text = Self.render(slots.compactMap { $0 } + added)
        if isAppendOnly, let original {
            let appended = Self.appending(added.map(Self.line).joined(separator: ",\n  "), to: String(decoding: original, as: UTF8.self))
            // A file that isn't UTF-8 can't be added to as text.
            if syncRecords(in: Data(appended.utf8)) == wanted { text = appended }
        }
        // Nothing is written unless it holds exactly the entries it should.
        guard syncRecords(in: Data(text.utf8)) == wanted, (try? write(text, marks: restoring)) != nil else { return [] }
        return try SyncFile.confirm(accepted, at: url, state: syncState)
    }

    /// Nil when the file breaks a rule of the library.
    private func syncRecords(in data: Data) -> [String: SyncValue]? {
        guard let entries = try? managedEntries(contents: data) else { return nil }
        var records: [String: SyncValue] = [:]
        for entry in entries {
            guard let value = Self.syncValue(entry) else { return nil }
            records[Self.heardKey(Self.rule(entry).heard)] = value
        }
        return records
    }

    /// The entry a value holds. Nil when it doesn't decode or wouldn't read back from the file as the same bytes, or, unless it's
    /// being put back, breaks a field limit.
    private func syncEntry(_ value: SyncValue, key: String, restoring: Bool) -> [String: Any]? {
        guard let entry = (try? JSONSerialization.jsonObject(with: value.bytes)) as? [String: Any],
            let heard = entry["heard"] as? String, let written = entry["written"] as? String, Self.heardKey(heard) == key,
            restoring || Self.validationMessage(heard: heard, written: written) == nil,
            syncRecords(in: Data(Self.render([entry]).utf8)) == [key: value]
        else { return nil }
        return entry
    }

    /// The whole object, with `starred` filled in. Serialized twice, since a number can change the first time (-0.0 becomes
    /// -0, which then reads as 0).
    private static func syncValue(_ entry: [String: Any]) -> SyncValue? {
        var entry = entry
        entry["starred"] = entry["starred"] as? Bool ?? false
        func serialized(_ object: Any) -> Data? {
            guard JSONSerialization.isValidJSONObject(object) else { return nil }
            return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        guard let first = serialized(entry), let again = try? JSONSerialization.jsonObject(with: first) else { return nil }
        return serialized(again).map(SyncValue.init)
    }
}
