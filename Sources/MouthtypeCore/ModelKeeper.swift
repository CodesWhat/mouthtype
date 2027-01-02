import Darwin
import FluidAudio
import Foundation

/// FluidAudio deletes a model bundle that fails to load and downloads it again, so offline one passing failure leaves no
/// model. This sets an APFS clone of the folder aside while loading, which takes no space and next to no time, and puts
/// back from it what a failed load took.
///
/// A file only goes back when it matches its digest in `ModelManifest.json`. A model with no digests there gets back only
/// what's missing, nothing over a file that differs or one the clone lacks, and only between folders at the pinned
/// revision. A clone left by a killed load is used the same way by `recover`.
enum ModelKeeper {
    typealias File = ModelCacheAdoption.Manifest.File

    /// Runs `load`, which can delete files in `folder`. A failed load can retry once after replacing `repairingFile`.
    ///
    /// Loads of one folder take turns, for up to `wait`. Where no clone can be made, `load` runs without one.
    ///
    /// `provesModel` says a `load` that returns has loaded the model. Pass false for a step that only fetches or looks
    /// for files: its success keeps a clone an earlier call left.
    static func keeping<T: Sendable>(
        _ folder: URL, pin: ModelPins.Pin, provesModel: Bool = true, repairingFile: String? = nil,
        manifest: ModelCacheAdoption.Manifest? = ModelCacheAdoption.bundledManifest,
        clone: @Sendable (URL, URL) -> Bool = ModelKeeper.apfsClone,
        wait: Duration = .seconds(30),
        fetchFile: @Sendable (ModelPins.Pin, String) async throws -> Data = ModelKeeper.fetchPinnedFile,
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

        let copy = cloneURL(of: folder)
        putBack(from: copy, to: folder, pin: pin, manifest: manifest)

        // Any bundle at all: one missing small file mustn't leave a good encoder unprotected. The digests decide what goes
        // back. A copy still here couldn't be put back, so it isn't replaced.
        let inside = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        var cloned = false
        if inside.contains(where: { $0.hasSuffix(".mlmodelc") }), !fm.fileExists(atPath: copy.path) {
            cloned = clone(folder, copy)
            if !cloned { try? fm.removeItem(at: copy) }
        }
        do {
            let loaded: T
            do {
                loaded = try await load()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError),
                    let repairingFile, let file = files(of: pin, in: manifest).first(where: { $0.path == repairingFile }),
                    file.sha256 != nil || file.blob != nil,
                    fm.fileExists(atPath: folder.appendingPathComponent(file.path).path),
                    !ModelCacheAdoption.filesMatch(folder: folder, files: [file])
                else { throw error }

                // Fetch just this file. FluidAudio's full download can change other files before it gets to the vocabulary.
                let data = try await fetchFile(pin, file.path)
                try Task.checkCancellation()
                let staging = folder.appendingPathComponent(".repair-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? fm.removeItem(at: staging) }
                let candidate = staging.appendingPathComponent(file.path)
                try data.write(to: candidate)
                guard ModelCacheAdoption.filesMatch(folder: staging, files: [file]) else { throw error }
                let target = folder.appendingPathComponent(file.path)
                guard rename(candidate.path, target.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                loaded = try await load()
            }
            // A model that loaded needs no clone, including one an earlier failed restore left. A step that proves nothing
            // takes back only its own.
            if provesModel || cloned { try? fm.removeItem(at: copy) }
            return loaded
        } catch {
            putBack(from: copy, to: folder, pin: pin, manifest: manifest)
            throw error
        }
    }

    private static func fetchPinnedFile(_ pin: ModelPins.Pin, _ name: String) async throws -> Data {
        let url = try ModelRegistry.resolveModel(pin.repo, name, revision: pin.revision)
        return try await ModelHub.fetchFile(from: url, description: name)
    }

    /// Uses a clone a killed load left behind. Call before anything decides whether the model is there. Does nothing
    /// while a load of this folder is running, which deals with its own. It can hash hundreds of megabytes, so never
    /// call it on the main thread.
    static func recover(
        _ folder: URL, pin: ModelPins.Pin, manifest: ModelCacheAdoption.Manifest? = ModelCacheAdoption.bundledManifest,
        swap: (URL, URL) -> Bool = ModelKeeper.atomicSwap
    ) {
        let copy = cloneURL(of: folder)
        guard FileManager.default.fileExists(atPath: copy.path), let lock = Lock(folder) else { return }
        defer { lock.close() }
        guard lock.take() else { return }
        putBack(from: copy, to: folder, pin: pin, manifest: manifest, swap: swap)
    }

    /// Where the clone goes: hidden, beside the model's folder, so it's never read as a model.
    static func cloneURL(of folder: URL) -> URL {
        folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent).kept", isDirectory: true)
    }

    /// `clonefile` only. A volume that can't clone gets no copy, never a full one.
    static func apfsClone(_ source: URL, _ target: URL) -> Bool {
        clonefile(source.path, target.path, 0) == 0
    }

    /// Exchanges two items in one step.
    static func atomicSwap(_ first: URL, _ second: URL) -> Bool {
        renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0
    }

    // MARK: - Putting back

    private static func files(of pin: ModelPins.Pin, in manifest: ModelCacheAdoption.Manifest?) -> [File] {
        guard let entry = manifest?.repos[pin.repo], entry.revision == pin.revision else { return [] }
        return entry.files
    }

    private static func marker(_ folder: URL) -> String? {
        let file = folder.appendingPathComponent(ModelCacheAdoption.markerName)
        return (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Puts back each damaged bundle or file, whole, then removes the clone.
    private static func putBack(
        from copy: URL, to folder: URL, pin: ModelPins.Pin, manifest: ModelCacheAdoption.Manifest?,
        swap: (URL, URL) -> Bool = ModelKeeper.atomicSwap
    ) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: copy.path) else { return }
        let pinned = files(of: pin, in: manifest)
        // With no digests the revision is all there is: files from another one would stay under the new marker for good.
        if pinned.isEmpty, marker(copy) != pin.revision || (marker(folder) ?? pin.revision) != pin.revision {
            try? fm.removeItem(at: copy)
            return
        }
        var failed = false
        // The marker goes back first. Without it the next download empties the folder, so a kill partway through the files
        // mustn't leave them unmarked. With it, FluidAudio downloads whatever is still missing.
        let mark = folder.appendingPathComponent(ModelCacheAdoption.markerName)
        if !fm.fileExists(atPath: mark.path), marker(copy) == pin.revision {
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try fm.copyItem(at: copy.appendingPathComponent(ModelCacheAdoption.markerName), to: mark)
            } catch {
                failed = true
            }
        }
        // FluidAudio empties and remakes the folder on a revision mismatch, so a folder that's gone is filled again too.
        for name in names where !name.hasPrefix(".") && !isPartial(name) {
            let inside = pinned.filter { $0.path == name || $0.path.hasPrefix(name + "/") }
            guard needsPutBack(name, copy: copy, folder: folder, pinned: inside) else { continue }
            let kept = copy.appendingPathComponent(name)
            let real = folder.appendingPathComponent(name)
            do {
                if fm.fileExists(atPath: real.path) {
                    // Swapped, so a kill leaves a whole bundle on one side or the other. The damaged one goes with the clone.
                    if !swap(kept, real) { failed = true }
                } else {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    try fm.moveItem(at: kept, to: real)
                }
            } catch {
                failed = true
            }
        }
        // What couldn't be moved stays for the next try.
        if !failed { try? fm.removeItem(at: copy) }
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
        // A live bundle with a file the clone's lacks came from a fuller download than the clone did.
        guard Set(regularFiles(name, in: folder)).isSubset(of: paths) else { return false }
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

    /// Optional cache work can defer if another operation (including the caller) already holds this lock.
    static func withLockIfAvailable<T>(_ folder: URL, _ operation: () -> T) -> T? {
        guard let lock = Lock(folder) else { return nil }
        defer { lock.close() }
        guard lock.take() else { return nil }
        return operation()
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
