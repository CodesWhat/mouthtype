import Foundation
import Testing
@testable import MouthtypeCore

@Suite(.serialized) struct ProjectFilesTests {
    private func makeRepo() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/Deep"), withIntermediateDirectories: true)
        try "x".write(to: root.appendingPathComponent("TopLevelZephyr.swift"), atomically: true, encoding: .utf8)
        try "x".write(to: root.appendingPathComponent("Sources/Deep/NestedQuillKit.swift"), atomically: true, encoding: .utf8)
        try "x".write(to: root.appendingPathComponent("SecretsIgnored.env"), atomically: true, encoding: .utf8)
        try "SecretsIgnored.env\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        return root
    }

    private func git(_ root: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProjectFiles.gitExecutable() ?? "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=t", "-c", "user.email=t@example.com"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    @Test func cwdInsideARepoResolvesToItsRoot() throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let nested = root.appendingPathComponent("Sources/Deep")
        #expect(ProjectFiles.repositoryRoot(containing: nested)?.standardizedFileURL.path == root.standardizedFileURL.path)
        #expect(ProjectFiles.repositoryRoot(containing: root)?.standardizedFileURL.path == root.standardizedFileURL.path)
    }

    @Test func aGitFilePointerIsOnlyFollowedIntoAWorktreeOrSubmoduleDirectory() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("gitdir-pointer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let worktreeGit = base.appendingPathComponent("main/.git/worktrees/w")
        let moduleGit = base.appendingPathComponent("main/.git/modules/m")
        let elsewhere = base.appendingPathComponent("elsewhere")
        for dir in [worktreeGit, moduleGit, elsewhere] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try "ref: refs/heads/x\n".write(to: dir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        }
        func point(_ pointer: String) throws -> URL? {
            let root = base.appendingPathComponent("checkout-\(UUID().uuidString)")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try pointer.write(to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
            return ProjectFiles.gitDirectory(of: root)
        }
        let resolvedWorktree = worktreeGit.resolvingSymlinksInPath().path
        #expect(try point("gitdir: \(worktreeGit.path)\n")?.path == resolvedWorktree)
        #expect(try point("gitdir: \(moduleGit.path)")?.path == moduleGit.resolvingSymlinksInPath().path)
        // Hostile pointers: system paths, a directory without the worktree shape, traversal, empty, wrong prefix.
        #expect(try point("gitdir: /etc\n") == nil)
        #expect(try point("gitdir: /\n") == nil)
        #expect(try point("gitdir: \(elsewhere.path)\n") == nil)
        #expect(try point("gitdir: \(worktreeGit.path)/../../../../elsewhere\n") == nil)
        #expect(try point("gitdir:\n") == nil)
        #expect(try point("not a pointer\n") == nil)
    }

    @Test(.enabled(if: ProjectFiles.gitExecutable() != nil)) func aRealLinkedWorktreeAndSubmoduleResolve() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("gitdir-real-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let main = base.appendingPathComponent("main")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try git(main, ["init", "-q"])
        try git(main, ["commit", "-q", "--allow-empty", "-m", "init"])
        let worktree = base.appendingPathComponent("wt")
        try git(main, ["worktree", "add", "-q", "-b", "side", worktree.path])
        let resolved = ProjectFiles.gitDirectory(of: worktree)
        #expect(resolved?.path.hasSuffix("/main/.git/worktrees/wt") == true)
        #expect(resolved.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("HEAD").path) } == true)
        // Submodule layout: the checkout's .git file points into the superproject's .git/modules.
        let module = main.appendingPathComponent(".git/modules/sub")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try "ref: refs/heads/x\n".write(to: module.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let sub = main.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "gitdir: ../.git/modules/sub\n".write(to: sub.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(ProjectFiles.gitDirectory(of: sub)?.path.hasSuffix("/main/.git/modules/sub") == true)
    }

    @Test func aPointerToAnArbitraryDirectoryWithAHeadOutsideAnyGitDirIsRejected() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("gitdir-outside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let stray = base.appendingPathComponent("stray/worktrees/w")
        let lookalike = base.appendingPathComponent("fake.git/worktrees/w")
        for dir in [stray, lookalike] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try "ref: refs/heads/x\n".write(to: dir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        }
        let root = base.appendingPathComponent("checkout")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for pointer in [stray.path, lookalike.path, "../stray/worktrees/w"] {
            try "gitdir: \(pointer)\n".write(to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
            #expect(ProjectFiles.gitDirectory(of: root) == nil)
        }
    }

    @Test func aRelativePointerIsResolvedAgainstTheCheckout() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("gitdir-relative-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let worktreeGit = base.appendingPathComponent("main/.git/worktrees/w")
        try fm.createDirectory(at: worktreeGit, withIntermediateDirectories: true)
        try "ref: refs/heads/x\n".write(to: worktreeGit.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let root = base.appendingPathComponent("wt")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try "gitdir: ../main/.git/worktrees/w\n".write(to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(ProjectFiles.gitDirectory(of: root)?.path == worktreeGit.resolvingSymlinksInPath().path)
    }

    @Test func aRealGitDirectoryIsUsedAsIs() throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(ProjectFiles.gitDirectory(of: root)?.path == root.appendingPathComponent(".git").path)
    }

    @Test func aDirectoryOutsideAnyRepoResolvesToNothing() throws {
        let loose = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: loose) }
        // The temp directory sits under no repository on a normal machine.
        #expect(ProjectFiles.repositoryRoot(containing: loose) == nil)
    }

    @Test(.enabled(if: ProjectFiles.gitExecutable() != nil)) func listsTrackedFilesOnly() async throws {
        ProjectFiles.resetCache()
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, ["init", "-q"])
        try git(root, ["add", "-A"])
        let files = await ProjectFiles.trackedFiles(in: root)
        #expect(Set(files) == [".gitignore", "TopLevelZephyr.swift", "Sources/Deep/NestedQuillKit.swift"])
        #expect(!files.contains("SecretsIgnored.env"))
        let names = EditorHints.terms(cursor: [], title: [], files: EditorHints.nameCandidates(fromPaths: files)).map(\.text)
        #expect(names == ["TopLevelZephyr", "NestedQuillKit"])
    }

    @Test func lsFilesTurnsOffTheRepoFsmonitorHookAndLazyFetch() {
        let root = URL(fileURLWithPath: "/tmp/some repo")
        #expect(
            ProjectFiles.lsFilesArguments(root: root, versionOutput: "git version 2.45.0")
                == ["--no-lazy-fetch", "-c", "core.fsmonitor=false", "-C", "/tmp/some repo", "ls-files", "-z"])
    }

    @Test(arguments: [
        ("git version 2.54.0 (Apple Git-157)", 2, 54), ("git version 2.45.1", 2, 45), ("git version 10.0.3", 10, 0),
    ])
    func parsesTheGitVersion(output: String, major: Int, minor: Int) {
        let version = ProjectFiles.parseGitVersion(output)
        #expect(version?.major == major && version?.minor == minor)
    }

    @Test(arguments: ["", "git", "git version", "git version abc", "git version 2", "usage: git"])
    func anUnparseableVersionIsNil(output: String) {
        #expect(ProjectFiles.parseGitVersion(output) == nil)
    }

    @Test(arguments: ["git version 2.44.0", "git version 2.39.5 (Apple Git-154)", "git version 1.9.0", "garbage"] as [String?] + [nil])
    func anOldOrUnknownGitSkipsTheListing(output: String?) {
        #expect(ProjectFiles.lsFilesArguments(root: URL(fileURLWithPath: "/tmp/r"), versionOutput: output) == nil)
    }

    @Test func aNewerMajorVersionIsAllowed() {
        #expect(ProjectFiles.lsFilesArguments(root: URL(fileURLWithPath: "/tmp/r"), versionOutput: "git version 3.0.0") != nil)
    }

    @Test func gitRunsWithLazyFetchDisabled() {
        #expect(ProjectFiles.gitEnvironment["GIT_NO_LAZY_FETCH"] == "1")
        #expect(ProjectFiles.gitEnvironment["GIT_OPTIONAL_LOCKS"] == "0")
    }

    @Test(.enabled(if: ProjectFiles.gitExecutable() != nil)) func aRepoFsmonitorCommandIsNeverRun() async throws {
        ProjectFiles.resetCache()
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.deletingLastPathComponent().appendingPathComponent("fsmonitor-ran-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        try git(root, ["init", "-q"])
        try git(root, ["add", "-A"])
        try git(root, ["config", "core.fsmonitor", "touch '\(marker.path)'; false"])
        let files = await ProjectFiles.trackedFiles(in: root)
        #expect(files.contains("TopLevelZephyr.swift"))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(.enabled(if: ProjectFiles.gitExecutable() != nil)) func cachesByRootUntilTheIndexChanges() async throws {
        ProjectFiles.resetCache()
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, ["init", "-q"])
        try git(root, ["add", "-A"])
        let first = await ProjectFiles.trackedFiles(in: root)
        try "x".write(to: root.appendingPathComponent("LateAddition.swift"), atomically: true, encoding: .utf8)
        // Untracked, and the index is untouched, so this is served from the cache.
        #expect(await ProjectFiles.trackedFiles(in: root) == first)
        try await Task.sleep(for: .milliseconds(1_100))
        try git(root, ["add", "LateAddition.swift"])
        #expect(await ProjectFiles.trackedFiles(in: root).contains("LateAddition.swift"))
    }

    @Test func aFolderThatIsNotARepositoryListsNothing() async throws {
        ProjectFiles.resetCache()
        let loose = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-repo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: loose) }
        #expect(await ProjectFiles.trackedFiles(in: loose).isEmpty)
    }

    // MARK: Cancel and launch

    private func sleeper(ignoringTerminate: Bool = false) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", (ignoringTerminate ? "trap '' TERM; echo ready; " : "") + "exec sleep 30"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    @Test func cancelBeforeLaunchStartsNothing() {
        let process = sleeper()
        let handle = ProjectFiles.ProcessHandle(process)
        handle.cancel()
        #expect(!handle.launch())
        #expect(!process.isRunning)
    }

    @Test func cancelRacingLaunchNeverLeavesAProcess() {
        for _ in 0..<40 {
            let process = sleeper()
            let handle = ProjectFiles.ProcessHandle(process)
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                _ = handle.launch(); group.leave()
            }
            group.enter()
            DispatchQueue.global().async {
                handle.cancel(); group.leave()
            }
            group.wait()
            // A launched process must be gone within the grace period plus the kill; one cancelled first never started.
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning, Date() < deadline { usleep(5_000) }
            #expect(!process.isRunning)
        }
    }

    @Test func aProcessThatIgnoresTerminateIsKilled() {
        let process = sleeper(ignoringTerminate: true)
        let ready = Pipe()
        process.standardOutput = ready
        let handle = ProjectFiles.ProcessHandle(process)
        #expect(handle.launch())
        _ = try? ready.fileHandleForReading.read(upToCount: 1)  // the trap is installed once sh says so
        handle.terminateBounded()
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGKILL)
    }
}
