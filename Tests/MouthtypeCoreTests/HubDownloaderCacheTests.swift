import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct HubDownloaderCacheTests {
    private let unknownRepo = "mouthtype-tests/never-downloaded-\(UUID().uuidString.lowercased())"
    private let commit = String(repeating: "a", count: 40)

    /// A fresh empty cache root, so no test reads or writes the real Hugging Face cache.
    private func makeCache() throws -> (cache: HubDownloader.Cache, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hub-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (HubDownloader.Cache(cacheDirectory: root), root)
    }

    @Test func invalidRepositoryIdsAreRejectedWithoutTouchingTheCache() async throws {
        let (cache, root) = try makeCache()
        defer { try? FileManager.default.removeItem(at: root) }
        var downloader = HubDownloader()
        downloader.cache = cache
        await #expect(throws: CleanerError.failed("Invalid Hugging Face repository id 'not a repo'")) {
            _ = try await downloader.download(id: "not a repo", revision: nil, matching: [], useLatest: true, progressHandler: { _ in })
        }
        #expect(HubDownloader.cacheDirectory(for: "not a repo", cache: cache) == nil)
        #expect(HubDownloader.cachedRevision(id: "not a repo", revision: "main", cache: cache) == nil)
        #expect(!HubDownloader.isCached(id: "not a repo", revision: "main", cache: cache))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func offlineModeFailsAsUnavailableWhenNothingIsCached() async throws {
        let (cache, root) = try makeCache()
        defer { try? FileManager.default.removeItem(at: root) }
        var downloader = HubDownloader()
        downloader.cache = cache
        downloader.offline = true
        await #expect(throws: CleanerError.unavailable(reason: "\(unknownRepo) is not downloaded")) {
            _ = try await downloader.download(id: unknownRepo, revision: commit, matching: [], useLatest: false, progressHandler: { _ in })
        }
    }

    @Test func aCommitHashNamesItsOwnSnapshotWithoutAnyCacheLookup() throws {
        let (cache, root) = try makeCache()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(HubDownloader.cachedRevision(id: unknownRepo, revision: commit, cache: cache) == commit)
        #expect(!HubDownloader.isCached(id: unknownRepo, revision: commit, cache: cache))
    }

    @Test func aBranchWithNoRefFileHasNoCachedRevision() throws {
        let (cache, root) = try makeCache()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(HubDownloader.cachedRevision(id: unknownRepo, revision: "main", cache: cache) == nil)
        #expect(!HubDownloader.isCached(id: unknownRepo, revision: "main", cache: cache))
    }

    @Test func cacheDirectoryIsNamedForTheRepository() throws {
        let (cache, root) = try makeCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try #require(HubDownloader.cacheDirectory(for: "acme/widget", cache: cache))
        #expect(directory.lastPathComponent == "models--acme--widget")
        #expect(directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
    }

    @Test func uppercaseOrShortRefsAreNotCommitHashes() {
        #expect(!HubDownloader.isCommitHash(String(repeating: "A", count: 40)))
        #expect(!HubDownloader.isCommitHash(String(repeating: "a", count: 39)))
        #expect(HubDownloader.isCommitHash(commit))
    }
}
