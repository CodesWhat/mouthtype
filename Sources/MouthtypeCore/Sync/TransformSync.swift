import Foundation

/// Transforms as sync records, keyed by ID. A synced one may share a name with another or go past the cap on how many there
/// are, so both Macs' are kept. What the user adds or edits is still checked.
extension CustomTransformStore: SyncStore {
    public var syncKind: SyncKind { .transform }

    public func syncState() -> SyncFileState {
        SyncFile.read(url) { data in
            guard let transforms = try? Self.transforms(in: data) else { return nil }
            var records: [String: SyncValue] = [:]
            for transform in transforms {
                guard let value = SyncFile.encode(transform), records.updateValue(value, forKey: transform.id) == nil else { return nil }
            }
            return records
        }
    }

    public func syncApply(_ writes: [SyncWrite], restoring: Bool) throws -> Set<SyncID> {
        guard syncState() != .unreadable, var transforms = try? all() else { return [] }
        var accepted: [SyncWrite] = []
        for write in writes {
            let index = transforms.firstIndex { $0.id == write.id.key }
            if let value = write.value {
                guard let transform = Self.transform(value, id: write.id.key, restoring: restoring) else { continue }
                if let index { transforms[index] = transform } else { transforms.append(transform) }
            } else if let index {
                transforms.remove(at: index)
            }
            accepted.append(write)
        }
        guard !accepted.isEmpty, !restoring || accepted.count == writes.count,
            (try? replace(with: transforms, marks: restoring)) != nil
        else { return [] }
        return try SyncFile.confirm(accepted, at: url, state: syncState)
    }

    /// Nil when the value doesn't decode or wouldn't be kept exactly, or, unless it's being put back, breaks a field limit or a
    /// reserved name.
    private static func transform(_ value: SyncValue, id: String, restoring: Bool) -> CustomTransform? {
        guard let transform = try? JSONDecoder().decode(CustomTransform.self, from: value.bytes), transform.id == id,
            restoring || (try? CustomTransform.make(name: transform.name, instruction: transform.instruction, replacing: id)) == transform,
            SyncFile.encode(transform) == value
        else { return nil }
        return transform
    }
}
