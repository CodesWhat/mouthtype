import CoreGraphics
import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
@Suite struct AutomationHotkeySyncTests {
    private let fn = CGEventFlags.maskSecondaryFn.rawValue

    private func events(_ service: HotkeyService, count: Int) async -> [HotkeyEvent] {
        let collector = Task { @MainActor in
            var received: [HotkeyEvent] = []
            for await event in service.events {
                received.append(event)
                if received.count == count { break }
            }
            return received
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { collector.cancel() }
        }
        let result = await collector.value
        deadline.cancel()
        return result
    }

    private func service(_ mode: RecordingMode) -> HotkeyService {
        HotkeyService(options: .init(source: .fnFlag, configuration: .init(recordingMode: mode)), otherKeysHeld: { _ in false })
    }

    @Test(.timeLimit(.minutes(1))) func aQuickFnTapStopsAnAdoptedRecordingInsteadOfDiscardingIt() async {
        for mode in [RecordingMode.hold, .toggle] {
            let service = service(mode)
            defer { service.stop() }
            service.adoptLockedRecording(startedAt: 0)
            let tapWanted = service.shared.recording.load(ordering: .relaxed)
            #expect(tapWanted)
            service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: 1_000_000))
            service.process(.init(kind: .flagsChanged, keyCode: 63, flags: 0, timestamp: 20_000_000))
            #expect(await events(service, count: 1) == [.released(at: 1_000_000)])
        }
    }

    @Test(.timeLimit(.minutes(1))) func escapeCancelsAnAdoptedRecording() async {
        let service = service(.hold)
        defer { service.stop() }
        service.adoptLockedRecording(startedAt: 0)
        service.process(.init(kind: .keyDown, keyCode: 53, flags: 0, timestamp: 5))
        #expect(await events(service, count: 1) == [.cancelled(reason: .escape)])
    }

    @Test func escapeAfterTheReleaseCancelsWhileATakeIsProcessing() async {
        let service = service(.hold)
        defer { service.stop() }
        service.setProcessing(true)
        service.process(.init(kind: .keyDown, keyCode: 53, flags: 0, timestamp: 5))
        #expect(await events(service, count: 1) == [.cancelled(reason: .escape)])
    }

    @Test func escapeIsIgnoredWhenNothingIsProcessing() async {
        let service = service(.hold)
        defer { service.stop() }
        service.process(.init(kind: .keyDown, keyCode: 53, flags: 0, timestamp: 5))
        service.setProcessing(true)
        service.setProcessing(false)
        service.process(.init(kind: .keyDown, keyCode: 53, flags: 0, timestamp: 6))
        #expect(await events(service, count: 1).isEmpty)
    }

    @Test func theKeyTapListensForEscapeWhileProcessingWithoutSwallowingIt() {
        let esc = TapSample(kind: .keyDown, keyCode: 53, flags: 0, timestamp: 0)
        let idle = TapPolicy.decide(esc, role: .keys, recording: false, swallowedKey: nil, idleKeysReported: false)
        let processing = TapPolicy.decide(esc, role: .keys, recording: false, swallowedKey: nil, idleKeysReported: false, processing: true)
        #expect(idle == .passThrough)
        #expect(processing == .observe)
    }

    @Test func releasingTheLockLetsTheNextPressStartFresh() async {
        let service = service(.hold)
        defer { service.stop() }
        service.adoptLockedRecording(startedAt: 0)
        service.releaseLock()
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: 1_000_000))
        #expect(await events(service, count: 1) == [.pressed(at: 1_000_000)])
    }

    @Test func adoptingMidPressTurnsTheHeldKeyIntoTheLockSoItsReleaseIsSwallowed() async {
        let service = service(.hold)
        defer { service.stop() }
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: 1_000_000))
        service.adoptLockedRecording(startedAt: 0)
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: 0, timestamp: 20_000_000))
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: 900_000_000))
        #expect(await events(service, count: 2) == [.pressed(at: 1_000_000), .released(at: 900_000_000)])
    }
}

/// Runs the real `scripts/mouthtype` with input that must be refused. Valid verbs hand off to `open`, so they stay out.
@Suite struct MouthtypeCLITests {
    private static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/mouthtype").path

    private func run(_ arguments: [String], app: URL? = nil) async throws -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [Self.script] + arguments
        if let app { process.environment = ["MOUTHTYPE_APP": app.path] }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let (outData, errData) = try await runProcess(process, stdout: out, stderr: err)
        return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }

    @Test(arguments: [
        [], ["mcp", "extra"], ["transcribe"], ["bogus"], ["Start"], ["start", "now"], ["stop", "extra"], ["copy-last", "x"],
        ["open", "nowhere"], ["open", "transcribeFile"], ["open", "savedSpellings"], ["open", "General"], ["open", "settings", "extra"], ["open", "page=general"],
        ["--help", "start"], ["-x"], [""],
    ])
    func refusesBadInputWithUsageOnStderr(arguments: [String]) async throws {
        let result = try await run(arguments)
        #expect(result.status == 64)
        #expect(result.out.isEmpty)
        #expect(result.err.hasPrefix("usage: mouthtype"))
    }

    @Test func transcriptionRequiresACapableAppAndForwardsTheExactArguments() async throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("Test \(UUID()).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let binary = app.appendingPathComponent("Contents/MacOS/Mouthtype")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/bash\nprintf '%s\\n' \"$@\"\nexit 7\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let arguments = ["transcribe", "two words & *.wav", "--format", "json", "--speakers"]
        let old = try await run(arguments, app: app)
        #expect(old.status == 69)
        #expect(old.out.isEmpty)
        let oldMCP = try await run(["mcp"], app: app)
        #expect(oldMCP.status == 69)
        let oldServe = try await run(["serve"], app: app)
        #expect(oldServe.status == 69)
        #expect(oldServe.out.isEmpty)
        let info = try PropertyListEncoder().encode(["MouthtypeFileCLI": true, "MouthtypeMCP": true, "MouthtypeServe": true])
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let mcp = try await run(["mcp"], app: app)
        #expect(mcp.status == 7)
        #expect(mcp.out == "mcp\n")
        let serve = try await run(["serve", "--port", "9000"], app: app)
        #expect(serve.status == 7)
        #expect(serve.out == "serve\n--port\n9000\n")
        let result = try await run(arguments, app: app)
        #expect(result.status == 7)
        #expect(result.out == arguments.joined(separator: "\n") + "\n")
        #expect(result.err.isEmpty)
    }

    @Test(arguments: ["--help", "-h"])
    func helpPrintsUsageToStdoutAndSucceeds(flag: String) async throws {
        let result = try await run([flag])
        #expect(result.status == 0)
        #expect(result.err.isEmpty)
        #expect(result.out.hasPrefix("usage: mouthtype"))
        #expect(result.out.contains("mouthtype serve [--port 8787]"))
        for verb in AutomationCommand.verbs { #expect(result.out.contains(verb)) }
        for page in AutomationPage.allCases { #expect(result.out.contains(page.rawValue)) }
        for name in AutomationURL.pageAliases.keys { #expect(result.out.contains(name)) }
        #expect(result.out.contains("defaults write com.codeswhat.mouthtype automationEnabled -bool true"))
    }
}

@Test func processDrainsBothPipesThroughTheFinalWrite() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", "head -c 262144 /dev/zero; head -c 262144 /dev/zero >&2; printf out; printf err >&2"]
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    let result = try await runProcess(process, stdout: out, stderr: err)
    let payload = Data(count: 262144)
    #expect(process.terminationStatus == 0)
    #expect(result.out == payload + Data("out".utf8))
    #expect(result.err == payload + Data("err".utf8))
}

@Test func cancelledProcessWaitStillObservesExitWithoutPipes() async throws {
    let exited = try await Task {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.1"]
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await runProcess(process)
        return process.processIdentifier > 0 && !process.isRunning
    }.value
    #expect(exited)
}
