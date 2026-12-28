import Darwin
import Foundation

/// FluidAudio deletes a model bundle that fails to load and downloads it again, so offline one passing failure leaves no
/// model. This sets an APFS clone of the folder aside while loading, which takes no space and next to no time, and puts
/// back from it what a failed load took.
///
/// A file only goes back when it matches its digest in `ModelManifest.json`. A model with no digests there gets back only
/// what's missing, and nothing over a file that differs. A clone left by a killed load is used the same way by `recover`.
enum ModelKeeper {
    typealias File = ModelCacheAdoption.Manifest.File

    /// Runs `load`, which can delete files in `folder`. Its result or error comes back unchanged.
    ///
    /// `required` are the files that make the model worth copying, by default the pinned ones inside its bundles. Loads of
    /// one folder take turns, for up to `wait`. Where no clone can be made, `load` runs without one.
    static func keeping<T: Sendable>(
        _ folder: URL, pin: ModelPins.Pin, required: [String]? = nil,
        manifest: ModelCacheAdoption.Manifest? = ModelCacheAdoption.bundledManifest,
        clone: @Sendable (URL, URL) -> Bool = ModelKeeper.apfsClone,
        wait: Duration = .seconds(30),
        load: @Sendable () async throws -> T
    ) async throws -> T {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let lock = Lock(folder) else { return try await load() }
        defer { lock.close() }
        let deadline = ContinuousClock.now + wait
        while !lock.take() {
            // A stopped or hung holder, or a volume with no locks, mustn't keep the model from loading. Without the lock
            // there's no clone, and one already there is left to its holder.
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { return try await load() }
            try await Task.sleep(for: .milliseconds(50))
        }

        let pinned = files(of: pin, in: manifest)
        let copy = cloneURL(of: folder)
        putBack(from: copy, to: folder, pinned: pinned)

        let needed = required ?? pinned.map(\.path).filter { $0.contains(".mlmodelc/") }
        let allThere = !needed.isEmpty && needed.allSatisfy { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        var kept = false
        // A copy still here couldn't be put back, so it isn't replaced.
        if allThere, !fm.fileExists(atPath: copy.path) {
            kept = clone(folder, copy)
            if !kept { try? fm.removeItem(at: copy) }
        }
        do {
            let loaded = try await load()
            if kept { try? fm.removeItem(at: copy) }
            return loaded
        } catch {
            if kept { putBack(from: copy, to: folder, pinned: pinned) }
            throw error
        }
    }

    /// Uses a clone a killed load left behind. Call before anything decides whether the model is there. Does nothing
    /// while a load of this folder is running, which deals with its own.
    static func recover(_ folder: URL, pin: ModelPins.Pin, manifest: ModelCacheAdoption.Manifest? = ModelCacheAdoption.bundledManifest) {
        let copy = cloneURL(of: folder)
        guard FileManager.default.fileExists(atPath: copy.path), let lock = Lock(folder) else { return }
        defer { lock.close() }
        guard lock.take() else { return }
        putBack(from: copy, to: folder, pinned: files(of: pin, in: manifest))
    }

    /// Where the clone goes: hidden, beside the model's folder, so it's never read as a model.
    static func cloneURL(of folder: URL) -> URL {
        folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent).kept", isDirectory: true)
    }

    /// `clonefile` only. A volume that can't clone gets no copy, never a full one.
    static func apfsClone(_ source: URL, _ target: URL) -> Bool {
        clonefile(source.path, target.path, 0) == 0
    }

    // MARK: - Putting back

    private static func files(of pin: ModelPins.Pin, in manifest: ModelCacheAdoption.Manifest?) -> [File] {
        guard let entry = manifest?.repos[pin.repo], entry.revision == pin.revision else { return [] }
        return entry.files
    }

    /// Moves back each damaged bundle or file, whole, then removes the clone.
    private static func putBack(from copy: URL, to folder: URL, pinned: [File]) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: copy.path) else { return }
        // No folder at all means someone removed the model, which a load never does, so the clone goes too.
        if fm.fileExists(atPath: folder.path) {
            guard let names = try? fm.contentsOfDirectory(atPath: copy.path) else { return }
            var failed = false
            for name in names where !name.hasPrefix(".") && !isPartial(name) {
                let inside = pinned.filter { $0.path == name || $0.path.hasPrefix(name + "/") }
                guard needsPutBack(name, copy: copy, folder: folder, pinned: inside) else { continue }
                let real = folder.appendingPathComponent(name)
                do {
                    if fm.fileExists(atPath: real.path) { try fm.removeItem(at: real) }
                    try fm.moveItem(at: copy.appendingPathComponent(name), to: real)
                } catch {
                    failed = true
                }
            }
            // What couldn't be moved stays for the next try.
            if failed { return }
        }
        try? fm.removeItem(at: copy)
    }

    /// `name` is a bundle or a file at the top of the folder.
    private static func needsPutBack(_ name: String, copy: URL, folder: URL, pinned: [File]) -> Bool {
        let fm = FileManager.default
        let paths = regularFiles(name, in: copy)
        // Untouched since the clone was made, so there's nothing to hash.
        if paths.allSatisfy({ unchanged($0, copy: copy, folder: folder) }) { return false }
        if !pinned.isEmpty {
            return !ModelCacheAdoption.filesMatch(folder: folder, files: pinned)
                && ModelCacheAdoption.filesMatch(folder: copy, files: pinned)
        }
        let there = paths.filter { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        return there.count < paths.count
            && there.allSatisfy {
                fm.contentsEqual(atPath: folder.appendingPathComponent($0).path, andPath: copy.appendingPathComponent($0).path)
            }
    }

    /// The files of `name` under `root`, as paths from `root`, leaving out unfinished downloads.
    private static func regularFiles(_ name: String, in root: URL) -> [String] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else { return [name] }
        let inside = fm.subpaths(atPath: root.appendingPathComponent(name).path) ?? []
        return inside.map { "\(name)/\($0)" }.filter { path in
            var directory: ObjCBool = false
            return !isPartial(path) && fm.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &directory)
                && !directory.boolValue
        }
    }

    private static func unchanged(_ path: String, copy: URL, folder: URL) -> Bool {
        let fm = FileManager.default
        guard let kept = try? fm.attributesOfItem(atPath: copy.appendingPathComponent(path).path),
            let real = try? fm.attributesOfItem(atPath: folder.appendingPathComponent(path).path)
        else { return false }
        return kept[.size] as? Int == real[.size] as? Int && kept[.modificationDate] as? Date == real[.modificationDate] as? Date
    }

    private static func isPartial(_ path: String) -> Bool {
        path.hasSuffix(".partial") || path.hasSuffix(".partial.etag")
    }

    /// An exclusive `flock` on a file beside the folder, so loads of one model take turns, here and in another process such
    /// as `mouthtype transcribe`. A killed process drops it.
    private struct Lock {
        private let descriptor: Int32

        init?(_ folder: URL) {
            let file = folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent).lock")
            descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            if descriptor < 0 { return nil }
        }

        func take() -> Bool { flock(descriptor, LOCK_EX | LOCK_NB) == 0 }

        /// Closing drops the lock.
        func close() { _ = Darwin.close(descriptor) }
    }
}
