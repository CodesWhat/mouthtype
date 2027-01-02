import CryptoKit
import FluidAudio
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

    /// `<temp>/model` holding `files`, marked as at the pin. Remove the parent when done.
    private func makeModel(_ files: [String: Data]? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("keep-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("model", isDirectory: true)
        try write(files ?? good, to: folder)
        try mark(folder, pin.revision)
        return folder
    }

    private func marker(_ folder: URL) -> URL {
        folder.appendingPathComponent(ModelCacheAdoption.markerName)
    }

    private func mark(_ folder: URL, _ revision: String?) throws {
        guard let revision else { return try FileManager.default.removeItem(at: marker(folder)) }
        try Data((revision + "\n").utf8).write(to: marker(folder))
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

    /// Every file but hidden ones.
    private func contents(_ folder: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        for path in FileManager.default.subpaths(atPath: folder.path) ?? [] where !path.hasPrefix(".") {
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
        _ folder: URL, manifest: ModelCacheAdoption.Manifest? = nil, pinned: Bool = true, provesModel: Bool = true,
        clone: @Sendable (URL, URL) -> Bool = ModelKeeper.apfsClone, wait: Duration = .seconds(30), load: @Sendable () async throws -> Void
    ) async throws {
        try await ModelKeeper.keeping(
            folder, pin: pin, provesModel: provesModel, manifest: pinned ? manifest ?? self.manifest : nil, clone: clone,
            wait: wait, load: load)
    }

    private let damagedVocabulary = Data("{\"a\":]}".utf8)

    private func makeModelWithDamagedVocabulary() throws -> URL {
        var damaged = good
        damaged["vocab.json"] = damagedVocabulary
        return try makeModel(damaged)
    }

    @Test func aCorruptVocabularyIsReplacedAndTheLoadSucceeds() async throws {
        let folder = try makeModelWithDamagedVocabulary()
        defer { remove(folder) }
        let vocabulary = folder.appendingPathComponent("vocab.json")
        let fresh = try #require(good["vocab.json"])
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let loaded = try await ModelKeeper.keeping(
            folder, pin: pin, repairingFile: "vocab.json", manifest: manifest,
            fetchFile: { requestedPin, name in
                #expect(requestedPin == pin)
                #expect(name == "vocab.json")
                let before = try Data(contentsOf: vocabulary)
                #expect(before == damagedVocabulary)
                return fresh
            }
        ) {
            loads.withLock { $0 += 1 }
            let data = try Data(contentsOf: vocabulary)
            _ = try JSONSerialization.jsonObject(with: data)
            return data
        }
        #expect(loaded == fresh)
        #expect(loads.withLock { $0 } == 2)
        #expect(contents(folder) == good)
        #expect(!hasCopy(folder))
    }

    @Test func offlineWithACorruptVocabularyKeepsEveryModelFile() async throws {
        let folder = try makeModelWithDamagedVocabulary()
        defer { remove(folder) }
        let before = contents(folder)
        let downloads = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await ModelKeeper.keeping(
                folder, pin: pin, repairingFile: "vocab.json", manifest: manifest,
                fetchFile: { _, _ in
                    downloads.withLock { $0 += 1 }
                    throw URLError(.notConnectedToInternet)
                }
            ) {
                try Self.purge(folder)
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        #expect(downloads.withLock { $0 } == 1)
        #expect(contents(folder) == before)
        #expect(try String(contentsOf: marker(folder), encoding: .utf8) == pin.revision + "\n")
        #expect(!hasCopy(folder))
    }

    @Test func aLoadFailureKeepsGoodVocabularyWithoutFetching() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        let vocabulary = folder.appendingPathComponent("vocab.json")
        let original = try Self.fileNumber(vocabulary)
        let loads = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: CocoaError(.fileReadUnknown)) {
            try await ModelKeeper.keeping(
                folder, pin: pin, repairingFile: "vocab.json", manifest: manifest,
                fetchFile: { _, _ in
                    Issue.record("A matching vocabulary must not be downloaded again")
                    return Data()
                }
            ) {
                loads.withLock { $0 += 1 }
                throw CocoaError(.fileReadUnknown)
            }
        }
        #expect(loads.withLock { $0 } == 1)
        #expect(try Self.fileNumber(vocabulary) == original)
        #expect(contents(folder) == good)
    }

    @Test func aSecondLoadFailureDoesNotRetryAgain() async throws {
        let folder = try makeModelWithDamagedVocabulary()
        defer { remove(folder) }
        let vocabulary = folder.appendingPathComponent("vocab.json")
        let fresh = try #require(good["vocab.json"])
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let downloads = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: CocoaError(.fileReadUnknown)) {
            try await ModelKeeper.keeping(
                folder, pin: pin, repairingFile: "vocab.json", manifest: manifest,
                fetchFile: { _, _ in
                    downloads.withLock { $0 += 1 }
                    return fresh
                }
            ) {
                let attempt = loads.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { throw CocoaError(.fileReadCorruptFile) }
                if attempt == 2 {
                    try damagedVocabulary.write(to: vocabulary)
                    throw CocoaError(.fileReadUnknown)
                }
            }
        }
        #expect(loads.withLock { $0 } == 2)
        #expect(downloads.withLock { $0 } == 1)
        #expect(!hasCopy(folder))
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

    @Test func aGoodFileDownloadedAgainIsLeftAlone() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        let downloaded = OSAllocatedUnfairLock(initialState: 0)
        let file = folder.appendingPathComponent("Model.mlmodelc/weights/weight.bin")
        await #expect(throws: CocoaError(.fileReadCorruptFile)) {
            try await keeping(folder) {
                try Self.purge(folder)
                try write(good, to: folder)
                let number = try Self.fileNumber(file)
                downloaded.withLock { $0 = number }
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        // The same file, not the clone's copy of it.
        #expect(try Self.fileNumber(file) == downloaded.withLock { $0 })
    }

    @Sendable private static func fileNumber(_ file: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int)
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

    @Test func aLoadSeesWhatAKilledOneLost() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try Self.purge(folder)
        try await keeping(folder) {
            #expect(contents(folder) == good)
        }
        #expect(!hasCopy(folder))
    }

    @Test(arguments: [true, false]) func aFolderThatIsGoneIsFilledAgain(pinned: Bool) throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try FileManager.default.removeItem(at: folder)
        ModelKeeper.recover(folder, pin: pin, manifest: pinned ? manifest : nil)
        #expect(contents(folder) == good)
        // Without its marker the next download would empty the folder again.
        #expect((try? String(contentsOf: marker(folder), encoding: .utf8)) == pin.revision + "\n")
        #expect(!hasCopy(folder))
    }

    @Test(arguments: [("other", "pin"), ("none", "pin"), ("pin", "other")])
    func withoutDigestsFilesFromAnotherRevisionStayOut(clone: String, real: String) throws {
        let revision = ["pin": pin.revision, "other": String(repeating: "d", count: 40)]
        let folder = try makeModel()
        defer { remove(folder) }
        try mark(folder, revision[clone])
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try Self.purge(folder)
        if revision[clone] != nil { try mark(folder, revision[real]) } else { try write([:], to: folder) }
        ModelKeeper.recover(folder, pin: pin, manifest: nil)
        #expect(contents(folder) == ["vocab.json": good["vocab.json"]!])
        #expect(!hasCopy(folder))
    }

    @Test func oneMissingFileStillGetsAClone() async throws {
        var some = good
        some["vocab.json"] = nil
        let folder = try makeModel(some)
        defer { remove(folder) }
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await keeping(folder) {
                try Self.purge(folder)
                throw URLError(.notConnectedToInternet)
            }
        }
        #expect(contents(folder) == some)
    }

    @Test func aDamagedBundleIsSwappedNotDeletedFirst() throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Model.mlmodelc/weights"))
        let damaged = contents(folder)
        // A swap that fails leaves the damaged bundle and the clone: nothing was deleted to make room.
        ModelKeeper.recover(folder, pin: pin, manifest: manifest, swap: { _, _ in false })
        #expect(contents(folder) == damaged)
        #expect(contents(ModelKeeper.cloneURL(of: folder)) == good)
        // Both sides are there when they're exchanged.
        ModelKeeper.recover(folder, pin: pin, manifest: manifest) { kept, real in
            #expect(FileManager.default.fileExists(atPath: kept.path))
            #expect(FileManager.default.fileExists(atPath: real.path))
            return ModelKeeper.atomicSwap(kept, real)
        }
        #expect(contents(folder) == good)
        #expect(!hasCopy(folder))
    }

    @Test func aLoadThatWorksRemovesAnOldClone() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Model.mlmodelc/weights"))
        // A folder that can't be written to makes the restore fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try await keeping(folder) {
            #expect(FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path))
        }
        #expect(!hasCopy(folder))
    }

    @Test func aStepThatOnlyFetchesLeavesAnOldClone() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Model.mlmodelc/weights"))
        // The restore fails, so the clone is still the only good copy when the download step finds its files.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try await keeping(folder, provesModel: false) {}
        #expect(contents(ModelKeeper.cloneURL(of: folder)) == good)
    }

    @Test func aStepThatOnlyFetchesRemovesTheCloneItMade() async throws {
        let folder = try makeModel()
        defer { remove(folder) }
        try await keeping(folder, provesModel: false) {
            #expect(FileManager.default.fileExists(atPath: ModelKeeper.cloneURL(of: folder).path))
        }
        #expect(!hasCopy(folder))
        #expect(contents(folder) == good)
    }

    @Test func theMarkerGoesBackBeforeAnyFile() throws {
        let folder = try makeModel()
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Model.mlmodelc/weights"))
        try mark(folder, nil)
        let mark = marker(folder)
        ModelKeeper.recover(folder, pin: pin, manifest: manifest) { kept, real in
            #expect(FileManager.default.fileExists(atPath: mark.path))
            return ModelKeeper.atomicSwap(kept, real)
        }
        #expect(contents(folder) == good)
        #expect(!hasCopy(folder))
    }

    /// What a kill leaves while a folder that was gone is refilled: the marker alone, or a bundle moved and no marker.
    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func aKillWhileRefillingIsFinishedByTheNextRecover(markerThere: Bool, pinned: Bool) throws {
        let folder = try makeModel()
        defer { remove(folder) }
        let copy = ModelKeeper.cloneURL(of: folder)
        #expect(ModelKeeper.apfsClone(folder, copy))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if markerThere {
            try mark(folder, pin.revision)
        } else {
            let bundle = "Model.mlmodelc"
            try FileManager.default.moveItem(at: copy.appendingPathComponent(bundle), to: folder.appendingPathComponent(bundle))
        }
        ModelKeeper.recover(folder, pin: pin, manifest: pinned ? manifest : nil)
        #expect(contents(folder) == good)
        #expect((try? String(contentsOf: marker(folder), encoding: .utf8)) == pin.revision + "\n")
        #expect(!hasCopy(folder))
    }

    @Test func withoutDigestsABundleWithMoreThanTheCloneStays() throws {
        let layout = "Model.mlmodelc/coremldata.bin"
        let program = "Model.mlmodelc/model.mil"
        let folder = try makeModel([layout: good[layout]!, program: Data("program".utf8)])
        defer { remove(folder) }
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        // A download got a file the clone never had, and another is missing for now.
        try FileManager.default.removeItem(at: folder.appendingPathComponent(program))
        try write(["Model.mlmodelc/weights/weight.bin": Data("downloaded weights".utf8)], to: folder)
        let live = contents(folder)
        ModelKeeper.recover(folder, pin: pin, manifest: nil)
        #expect(contents(folder) == live)
        #expect(!hasCopy(folder))
    }

    @Test func theNamesModelCountsAWaitingCloneWithoutTouchingIt() throws {
        let folder = try makeModel(["vocab.json": good["vocab.json"]!])
        defer { remove(folder) }
        #expect(!VocabularyBoostModel.isCached(in: folder))
        #expect(ModelKeeper.apfsClone(folder, ModelKeeper.cloneURL(of: folder)))
        #expect(VocabularyBoostModel.isCached(in: folder))
        #expect(hasCopy(folder))
        // The keeper and the getter look beside the same folder.
        #expect(
            CtcModels.defaultCacheDirectory(for: .ctc110m).standardizedFileURL
                == ModelCacheAdoption.cacheFolder(for: .parakeetCtc110m).standardizedFileURL)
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

    @Test(.timeLimit(.minutes(1))) func aLockHeldTooLongLoadsWithoutTouchingTheHoldersCopy() async throws {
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
