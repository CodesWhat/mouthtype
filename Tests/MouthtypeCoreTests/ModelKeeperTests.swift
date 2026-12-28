import CryptoKit
import Foundation
import Testing
import os

@testable import MouthtypeCore

@Suite struct ModelKeeperTests {
    private let pin = ModelPins.Pin(repo: "owner/model", revision: String(repeating: "c", count: 40))

    /// A bundle of two files and a plain root file, as `path: contents`.
    private let good = [
        "Model.mlmodelc/coremldata.bin": Data("layout".utf8),
        "Model.mlmodelc/weights/weight.bin": Data("compiled model weights".utf8),
        "vocab.json": Data("{\"a\":1}".utf8),
    ]

    private var manifest: ModelCacheAdoption.Manifest {
        let files = good.map { path, data in
            ModelCacheAdoption.Manifest.File(path: path, size: data.count, sha256: DigestHex.string(SHA256.hash(data: data)), blob: nil)
        }
        return ModelCacheAdoption.Manifest(schema: 1, repos: [pin.repo: .init(revision: pin.revision, files: files)])
    }

    /// `<temp>/model` holding `files`. Remove the parent when done.
    private func makeModel(_ files: [String: Data]? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("keep-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("model", isDirectory: true)
        try write(files ?? good, to: folder)
        return folder
    }

    private func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    private func write(_ files: [String: Data], to folder: URL) throws {
        for (path, data) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    private func contents(_ folder: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        for path in FileManager.default.subpaths(atPath: folder.path) ?? [] {
            if let data = FileManager.default.contents(atPath: folder.appendingPathComponent(path).path) { found[path] = data }
        }
        return found
    }

    private func hasCopy(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path)
    }

    /// What FluidAudio does to a bundle that fails to load.
    @Sendable private static func purge(_ folder: URL) throws {
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Model.mlmodelc"))
    }

    private func keeping(
        _ folder: URL, manifest: ModelCacheAdoption.Manifest? = nil, pinned: Bool = true,
        clone: @Sendable (URL, URL) -> Bool = ModelKeeper.apfsClone, wait: Duration = .seconds(30), load: @Sendable () async throws -> Void
    ) async throws {
        try await ModelKeeper.keeping(
            folder, pin: pin, required: pinned ? nil : Array(good.keys), manifest: pinned ? manifest ?? self.manifest : nil,
            clone: clone, wait: wait, load: load)
    }

    @Test func aLoadThatWorksLeavesNoCopy() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        try await keeping(folder) {
            #expect(FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path))
        }
        #expect(!hasCopy(folder))
        #expect(contents(folder) == good)
    }

    @Test func anOfflineFailureKeepsEveryFile() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await keeping(folder) {
                try Self.purge(folder)
                throw URLError(.notConnectedToInternet)
            }
        }
        #expect(contents(folder) == good)
        #expect(!hasCopy(folder))
    }

    @Test func aCorruptFileStaysOut() async throws {
        var bad = good
        bad["Model.mlmodelc/weights/weight.bin"] = Data("compiled model weightz".utf8)
        let folder = try makeModel(bad)
        defer { remove(folder) }
        await #expect(throws: CocoaError(.fileReadCorruptFile)) {
            try await keeping(folder) {
                try Self.purge(folder)
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        // The whole bundle stays out, so the next load downloads it.
        #expect(contents(folder) == ["vocab.json": good["vocab.json"]!])
        #expect(!hasCopy(folder))
    }

    @Test func aFileDownloadedAgainIsNotOverwritten() async throws {
        var bad = good
        bad["Model.mlmodelc/weights/weight.bin"] = Data("old".utf8)
        let folder = try makeModel(bad)
        defer { remove(folder) }
        await #expect(throws: CocoaError(.fileReadCorruptFile)) {
            try await keeping(folder) {
                try Self.purge(folder)
                try write(good, to: folder)
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        #expect(contents(folder) == good)
    }

    @Test(arguments: [true, false]) func aFailureInTheMiddleOfTheDownloadPutsTheWholeBundleBack(pinned: Bool) async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        await #expect(throws: URLError(.networkConnectionLost)) {
            try await keeping(folder, pinned: pinned) {
                try Self.purge(folder)
                let path = "Model.mlmodelc/coremldata.bin"
                try write([path: good[path]!, "Model.mlmodelc/weights/weight.bin.partial": Data("comp".utf8)], to: folder)
                throw URLError(.networkConnectionLost)
            }
        }
        #expect(contents(folder) == good)
    }

    @Test func cancellationComesThroughAndTouchesNothing() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        await #expect(throws: CancellationError.self) {
            try await keeping(folder) { throw CancellationError() }
        }
        #expect(contents(folder) == good)
        #expect(!hasCopy(folder))
    }

    @Test func aCopyLeftByAKillIsUsedAndRemoved() throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try Self.purge(folder)
        ModelKeeper.recover(folder, pin: pin, manifest: manifest)
        #expect(contents(folder) == good)
        #expect(!hasCopy(folder))
    }

    @Test func aCopyOfARemovedModelDoesNotBringItBack() throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try FileManager.default.removeItem(at: folder)
        ModelKeeper.recover(folder, pin: pin, manifest: manifest)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(!hasCopy(folder))
    }

    @Test func twoLoadsAtOnceTakeTurnsAndKeepTheirCopies() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        let running = OSAllocatedUnfairLock(initialState: 0)
        let load: @Sendable () async throws -> Void = {
            let others = running.withLock { count -> Int in
                defer { count += 1 }
                return count
            }
            #expect(others == 0)
            // A check from elsewhere while loading must leave the copy alone.
            ModelKeeper.recover(folder, pin: ModelPins.sileroVAD, manifest: nil)
            try await Task.sleep(for: .milliseconds(100))
            #expect(FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path))
            running.withLock { $0 -= 1 }
        }
        async let first: Void = keeping(folder, load: load)
        async let second: Void = keeping(folder, load: load)
        _ = try await (first, second)
        #expect(!hasCopy(folder))
        #expect(contents(folder) == good)
    }

    @Test func aLockHeldTooLongLoadsWithoutTouchingTheHoldersCopy() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        // Another open of the lock file conflicts as another process would.
        let held = open(folder.deletingLastPathComponent().appendingPathComponent(".model.lock").path, O_CREAT | O_RDWR, 0o644)
        defer { close(held) }
        #expect(flock(held, LOCK_EX | LOCK_NB) == 0)
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await keeping(folder, wait: .milliseconds(100)) {
                try Self.purge(folder)
                throw URLError(.notConnectedToInternet)
            }
        }
        // `load` ran, nothing was put back, and the holder's copy is whole.
        #expect(contents(folder) == ["vocab.json": good["vocab.json"]!])
        #expect(contents(ModelKeeper.cloneURL(of: folder)) == good)
    }

    @Test func aVolumeThatCannotCloneStillLoads() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await keeping(folder, clone: { _, _ in false }) {
                #expect(!FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path))
                try Self.purge(folder)
                throw URLError(.notConnectedToInternet)
            }
        }
        #expect(contents(folder) == ["vocab.json": good["vocab.json"]!])
    }

    @Test func withoutDigestsOnlyWhatIsMissingGoesBack() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await keeping(folder, pinned: false) {
                try Self.purge(folder)
                throw URLError(.notConnectedToInternet)
            }
        }
        #expect(contents(folder) == good)

        var newer = good
        newer["Model.mlmodelc/weights/weight.bin"] = Data("a newer and longer set of weights".utf8)
        let replacement = newer
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await keeping(folder, pinned: false) {
                try Self.purge(folder)
                try write(replacement, to: folder)
                throw URLError(.notConnectedToInternet)
            }
        }
        #expect(contents(folder) == newer)
    }
}
