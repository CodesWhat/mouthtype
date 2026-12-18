import Foundation
import Testing
@testable import MouthtypeCore

/// The process handling behind `claude -p`, run against throwaway shell scripts instead of the real CLI.
@Suite struct ClaudeCLITests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-claudecli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func script(_ name: String, body: String, in dir: URL, executable: Bool = true) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    @Test func returnsStdout() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "printf 'cleaned text'", in: dir)
        #expect(try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: "", timeout: 10) == "cleaned text")
    }

    @Test func passesStdinThrough() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "cat", in: dir)
        let input = "line one\nline two with \u{00E9}"
        #expect(try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: input, timeout: 10) == input)
    }

    @Test func passesArgumentsInOrder() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "printf '%s|' \"$@\"", in: dir)
        let output = try ClaudeCLI.runBlocking(executable: tool, arguments: ["-p", "--model", "haiku"], input: "", timeout: 10)
        #expect(output == "-p|--model|haiku|")
    }

    @Test func runsInTheTemporaryDirectory() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "pwd -P", in: dir)
        let output = try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: "", timeout: 10)
        // pwd -P resolves every link, including the /var to /private/var one `URL.resolvingSymlinksInPath` leaves alone.
        let expected = String(cString: try #require(realpath(FileManager.default.temporaryDirectory.path, nil)))
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == expected)
    }

    @Test func nonZeroExitCarriesStatusAndStderr() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "echo 'rate limited' >&2\nexit 3", in: dir)
        #expect(throws: CleanerError.failed("claude exited with status 3: rate limited")) {
            try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: "hi", timeout: 10)
        }
    }

    @Test func nonZeroExitWithNoStderrHasAnEmptyMessage() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "exit 1", in: dir)
        #expect(throws: CleanerError.failed("claude exited with status 1: ")) {
            try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: "", timeout: 10)
        }
    }

    @Test func stdoutIsDiscardedWhenTheExitIsNonZero() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try script("tool", body: "echo partial\necho oops >&2\nexit 2", in: dir)
        #expect(throws: CleanerError.failed("claude exited with status 2: oops")) {
            try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: "", timeout: 10)
        }
    }

    @Test func timeoutKillsTheProcessAndThrows() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // exec so the sleep is the process that gets terminated and no child holds the pipes open.
        let tool = try script("tool", body: "exec sleep 30", in: dir)
        let start = ContinuousClock.now
        var thrown: CleanerError?
        do {
            _ = try ClaudeCLI.runBlocking(executable: tool, arguments: [], input: "", timeout: 0.3)
        } catch let error as CleanerError {
            thrown = error
        }
        let elapsed = ContinuousClock.now - start
        // SIGTERM is signal 15, reported as the termination status.
        #expect(thrown == .failed("claude exited with status 15: "))
        #expect(elapsed < .seconds(10))
    }

    @Test func missingExecutableThrowsBeforeRunning() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("does-not-exist")
        #expect(throws: (any Error).self) {
            try ClaudeCLI.runBlocking(executable: missing, arguments: [], input: "", timeout: 10)
        }
    }

    // MARK: locate

    @Test func locateFindsAnExecutableOnThePath() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try script("claude", body: "true", in: dir)
        let found = ClaudeCLI.locate(path: "/nonexistent-a:\(dir.path)", home: dir.path + "/home")
        #expect(found?.path == dir.appendingPathComponent("claude").path)
    }

    @Test func locateTakesTheFirstPathEntryThatHasIt() throws {
        let first = try tempDir()
        let second = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        try script("claude", body: "true", in: first)
        try script("claude", body: "true", in: second)
        let found = ClaudeCLI.locate(path: "\(first.path):\(second.path)", home: second.path)
        #expect(found?.deletingLastPathComponent().path == first.path)
    }

    @Test func locateSkipsAFileThatIsNotExecutable() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try script("claude", body: "true", in: dir, executable: false)
        #expect(ClaudeCLI.locate(path: dir.path, home: dir.path + "/home") == nil)
    }

    @Test func locateFallsBackToTheHomeLocalBin() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try script("claude", body: "true", in: bin)
        let found = ClaudeCLI.locate(path: "/nonexistent-a", home: home.path)
        #expect(found?.path == bin.appendingPathComponent("claude").path)
    }

    @Test func locateSearchesThePathBeforeTheHomeLocalBin() throws {
        let pathDir = try tempDir()
        let home = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: pathDir)
            try? FileManager.default.removeItem(at: home)
        }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try script("claude", body: "true", in: bin)
        try script("claude", body: "true", in: pathDir)
        let found = ClaudeCLI.locate(path: pathDir.path, home: home.path)
        #expect(found?.deletingLastPathComponent().path == pathDir.path)
    }

    @Test func locateReturnsNilWhenNothingMatches() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(ClaudeCLI.locate(path: "", home: home.path) == nil)
    }
}
