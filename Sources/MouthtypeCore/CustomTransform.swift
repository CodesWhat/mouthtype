import Foundation

/// A transform the user wrote: a name for the menu and one free-form instruction. It runs through the voice-edit prompt
/// path, which keeps the selection and the instruction in separate delimited sections. The four built-in `TextTransform`
/// cases are unchanged and keep their own fixed prompts.
public struct CustomTransform: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var instruction: String

    public static let maxCount = 20
    public static let maxNameLength = 40
    public static let maxInstructionLength = 500

    public init(id: String = UUID().uuidString, name: String, instruction: String) {
        self.id = id
        self.name = name
        self.instruction = instruction
    }

    public enum Problem: Error, Equatable, LocalizedError {
        case emptyName
        case nameTooLong
        case emptyInstruction
        case instructionTooLong
        case reservedName
        case duplicateName
        case tooMany

        public var errorDescription: String? {
            switch self {
            case .emptyName: "Give the transform a name."
            case .nameTooLong: "Keep the name to \(CustomTransform.maxNameLength) characters or fewer."
            case .emptyInstruction: "Say what the transform should do to the text."
            case .instructionTooLong: "Keep the instruction to \(CustomTransform.maxInstructionLength) characters or fewer."
            case .reservedName: "That name is already one of the built-in transforms."
            case .duplicateName: "You already have a transform with that name."
            case .tooMany: "You can save up to \(CustomTransform.maxCount) transforms. Delete one first."
            }
        }
    }

    /// The names the built-in menu items use, which a saved transform can't take.
    static var reservedNames: Set<String> {
        Set((TextTransform.allCases.map(\.title) + ["Clean up", "More formal", "More casual"]).map(nameKey))
    }

    /// How two names are compared: whitespace runs collapsed, case and diacritics ignored.
    public static func nameKey(_ name: String) -> String {
        normalizedName(name).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    public static func normalizedName(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A valid transform from the typed fields, or the first problem found. `existing` is the saved list; `replacing` is the
    /// id being edited, so a transform doesn't collide with itself.
    public static func make(
        name: String, instruction: String, existing: [CustomTransform] = [], replacing id: String? = nil
    ) throws -> CustomTransform {
        let name = normalizedName(name)
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Problem.emptyName }
        guard name.count <= maxNameLength else { throw Problem.nameTooLong }
        guard !instruction.isEmpty else { throw Problem.emptyInstruction }
        guard instruction.count <= maxInstructionLength else { throw Problem.instructionTooLong }
        let key = nameKey(name)
        guard !reservedNames.contains(key) else { throw Problem.reservedName }
        guard !existing.contains(where: { $0.id != id && nameKey($0.name) == key }) else { throw Problem.duplicateName }
        let isNew = id == nil || !existing.contains(where: { $0.id == id })
        if isNew, existing.count >= maxCount { throw Problem.tooMany }
        return CustomTransform(id: id ?? UUID().uuidString, name: name, instruction: instruction)
    }

    /// The request the voice-edit engine runs for this transform on `selection`.
    public func request(for selection: String) -> VoiceEditRequest {
        VoiceEditRequest(selection: selection, instruction: instruction)
    }
}

/// The saved custom transforms, in one JSON file next to the phrase library. A missing file is an empty list. A file that
/// doesn't parse throws and is never overwritten, so a bad edit can't wipe the user's saved instructions.
public final class CustomTransformStore: @unchecked Sendable {
    public enum Failure: Error, Equatable, LocalizedError {
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case let .unreadable(detail): "The custom transforms file couldn't be read: \(detail)"
            }
        }
    }

    private struct FileFormat: Codable {
        var version = 1
        var transforms: [CustomTransform]
    }

    public let url: URL
    private let lock = NSLock()

    public init(url: URL = CustomTransformStore.defaultURL()) { self.url = url }

    public static func defaultURL() -> URL {
        TranscriptStore.defaultURL().deletingLastPathComponent().appendingPathComponent("custom-transforms.json")
    }

    public func all() throws -> [CustomTransform] {
        try lock.withLock { try read() }
    }

    /// Adds a transform, or replaces the saved one whose id is `replacing`. Validates against the saved list first.
    @discardableResult
    public func save(name: String, instruction: String, replacing id: String? = nil) throws -> CustomTransform {
        try LibraryLock.saving(in: url.deletingLastPathComponent()) {
            try lock.withLock {
                let current = try read()
                let made = try CustomTransform.make(name: name, instruction: instruction, existing: current, replacing: id)
                var next = current
                if let index = next.firstIndex(where: { $0.id == made.id }) { next[index] = made } else { next.append(made) }
                try write(next)
                return made
            }
        }
    }

    /// What `remove` took out, so `restore` can put it back.
    public struct Removed: Sendable, Equatable {
        public let transform: CustomTransform
        public let index: Int
        /// What the list held before. Sync can keep two with one name and more than the cap, and putting one back may do the same.
        let sharedName: Bool
        let count: Int
    }

    /// Nil when there is none with this id.
    @discardableResult
    public func remove(id: String) throws -> Removed? {
        try LibraryLock.saving(in: url.deletingLastPathComponent()) {
            try lock.withLock { () -> Removed? in
                let current = try read()
                guard let index = current.firstIndex(where: { $0.id == id }) else { return nil }
                let found = current[index]
                let key = CustomTransform.nameKey(found.name)
                try write(current.filter { $0.id != id })
                return Removed(
                    transform: found, index: index, sharedName: current.filter { CustomTransform.nameKey($0.name) == key }.count > 1,
                    count: current.count)
            }
        }
    }

    /// Puts a removed transform back where it was, or at the end when the list is now shorter. Its name must still be free and
    /// there must still be room.
    public func restore(_ removed: Removed) throws {
        try LibraryLock.saving(in: url.deletingLastPathComponent()) {
            try lock.withLock {
                var next = try read()
                let back = removed.transform
                guard !next.contains(where: { $0.id == back.id }) else { return }
                let key = CustomTransform.nameKey(back.name)
                if !removed.sharedName, next.contains(where: { CustomTransform.nameKey($0.name) == key }) {
                    throw CustomTransform.Problem.duplicateName
                }
                guard next.count < max(CustomTransform.maxCount, removed.count) else { throw CustomTransform.Problem.tooMany }
                next.insert(back, at: min(removed.index, next.count))
                try write(next)
            }
        }
    }

    /// Writes the whole list, for sync, which already holds the library lock.
    func replace(with transforms: [CustomTransform], marks: Bool) throws {
        try lock.withLock { try write(transforms, marks: marks) }
    }

    private func read() throws -> [CustomTransform] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try Self.transforms(in: Data(contentsOf: url))
        } catch {
            throw Failure.unreadable(error.localizedDescription)
        }
    }

    static func transforms(in data: Data) throws -> [CustomTransform] {
        try JSONDecoder().decode(FileFormat.self, from: data).transforms
    }

    private func write(_ transforms: [CustomTransform], marks: Bool = true) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if marks { try SyncMarker.noteStart(of: url, kind: .transform) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(FileFormat(transforms: transforms)).write(to: url, options: .atomic)
    }
}
