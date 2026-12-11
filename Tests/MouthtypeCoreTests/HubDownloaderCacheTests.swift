import Foundation
import Testing
@testable import MouthtypeCore

@Suite struct HubDownloaderCacheTests {
    private let unknownRepo = "mouthtype-tests/never-downloaded-\(UUID().uuidString.lowercased())"
    private let commit = String(repeating: "a", count: 40)

    @Test func invalidRepositoryIdsAreRejectedBeforeAnyNetworkUse() async {
        let downloader = HubDownloader()
        await #expect(throws: CleanerError.failed("Invalid Hugging Face repository id 'not a repo'")) {
            _ = try await downloader.download(id: "not a repo", revision: nil, matching: [], useLatest: true, progressHandler: { _ in })
        }
        #expect(HubDownloader.cacheDirectory(for: "not a repo") == nil)
        #expect(HubDownloader.cachedRevision(id: "not a repo", revision: "main") == nil)
        #expect(!HubDownloader.isCached(id: "not a repo", revision: "main"))
    }

    @Test func offlineModeFailsAsUnavailableWhenNothingIsCached() async {
        var downloader = HubDownloader()
        downloader.offline = true
        await #expect(throws: CleanerError.unavailable(reason: "\(unknownRepo) is not downloaded")) {
            _ = try await downloader.download(id: unknownRepo, revision: commit, matching: [], useLatest: false, progressHandler: { _ in })
        }
    }

    @Test func aCommitHashNamesItsOwnSnapshotWithoutAnyCacheLookup() {
        #expect(HubDownloader.cachedRevision(id: unknownRepo, revision: commit) == commit)
        #expect(!HubDownloader.isCached(id: unknownRepo, revision: commit))
    }

    @Test func aBranchWithNoRefFileHasNoCachedRevision() {
        #expect(HubDownloader.cachedRevision(id: unknownRepo, revision: "main") == nil)
        #expect(!HubDownloader.isCached(id: unknownRepo, revision: "main"))
    }

    @Test func cacheDirectoryIsNamedForTheRepository() throws {
        let directory = try #require(HubDownloader.cacheDirectory(for: "acme/widget"))
        #expect(directory.lastPathComponent == "models--acme--widget")
    }

    @Test func uppercaseOrShortRefsAreNotCommitHashes() {
        #expect(!HubDownloader.isCommitHash(String(repeating: "A", count: 40)))
        #expect(!HubDownloader.isCommitHash(String(repeating: "a", count: 39)))
        #expect(HubDownloader.isCommitHash(commit))
    }
}
