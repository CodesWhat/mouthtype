import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

private struct StubEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Stub"
    var failOnPrepare = false
    func prepare() async throws {
        if failOnPrepare { throw EngineError.notPrepared(id: id) }
    }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "", processingSeconds: 0, engineID: id)
    }
}

private actor RoutedStubEngine: Transcriber {
    nonisolated let id: String
    nonisolated let displayName = "Routed stub"
    var prepares = 0
    init(id: String) { self.id = id }
    func prepare() async throws { prepares += 1 }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "Test sentence.", processingSeconds: 0, engineID: id)
    }
}

private final class GatedEngine: Transcriber, @unchecked Sendable {
    let id: String
    let displayName = "Gated"
    private let gate: DownloadGate
    private let lock = NSLock()
    private var count = 0
    init(id: String, gate: DownloadGate) { self.id = id; self.gate = gate }
    var prepares: Int { lock.withLock { count } }
    func prepare() async throws {
        lock.withLock { count += 1 }
        await gate.wait()
    }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "", processingSeconds: 0, engineID: id)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@MainActor
@Suite struct EngineHostTests {
    /// Stands in for the idle countdown's sleep: each countdown waits here until the test fires it, and a cancelled
    /// countdown leaves at once, so no test depends on how long a real delay takes under load.
    private final class IdleSleeper: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [Int: CheckedContinuation<Void, Error>] = [:]
        private var next = 0

        var pending: Int { lock.withLock { waiting.count } }

        func sleep(_ delay: Duration) async throws {
            let id = lock.withLock { () -> Int in
                next += 1; return next
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let cancelled = lock.withLock { () -> Bool in
                        if Task.isCancelled { return true }
                        waiting[id] = continuation
                        return false
                    }
                    if cancelled { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let continuation = lock.withLock { waiting.removeValue(forKey: id) }
                continuation?.resume(throwing: CancellationError())
            }
        }

        /// Ends every countdown that is waiting, as if its delay had passed.
        func fire() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                defer { waiting = [:] }
                return Array(waiting.values)
            }
            for continuation in all { continuation.resume() }
        }
    }

    private func settle(_ host: EngineHost) async {
        await pollUntil { host.state != .loading }
    }

    @Test func languageChangesPrepareTheRightEngineAndRetainEarlierTakes() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: "whisper-large-v3-turbo")
        let host = EngineHost(makeEngine: { $0 == english.id ? english : whisper })
        await host.load()
        host.select(language: .explicit(.japanese))
        #expect(host.state == .loading)
        await settle(host)
        #expect(host.engine?.id == "whisper-large-v3-turbo")
        #expect(host.preparedEngine(for: .english)?.id == EngineHost.defaultEngineID)
        #expect(host.preparedEngine(for: .explicit(.hindi))?.id == "whisper-large-v3-turbo")
        let adapter = HostEngine(host: host)
        #expect(try await adapter.transcribe(samples: [0], language: .english).engineID == EngineHost.defaultEngineID)
        #expect(try await adapter.transcribe(samples: [0], language: .explicit(.tamil)).engineID == "whisper-large-v3-turbo")
        host.select(language: .english)
        await settle(host)
        #expect(host.engine?.id == EngineHost.defaultEngineID)
        #expect(await english.prepares == 1)
        #expect(await whisper.prepares == 1)
    }

    @Test func preparingTheOtherEngineLeavesTheSelectionAloneAndIsReused() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let host = EngineHost(makeEngine: { $0 == english.id ? english : whisper })
        await host.load()
        let state = host.state
        #expect(host.preparedEngine(for: .explicit(.japanese)) == nil)

        let first = try await host.prepareEngine(for: .explicit(.japanese))
        #expect(first.id == WhisperEngine.turboID)
        #expect(host.engine?.id == EngineHost.defaultEngineID && host.state == state && host.engineID == EngineHost.defaultEngineID)
        #expect(host.preparedEngine(for: .explicit(.hindi))?.id == WhisperEngine.turboID)

        let second = try await host.prepareEngine(for: .explicit(.tamil))
        #expect(second.id == WhisperEngine.turboID)
        #expect(await whisper.prepares == 1)
        #expect(await english.prepares == 1)
        // Selecting it later takes the cached engine without another load.
        host.select(language: .explicit(.japanese))
        await settle(host)
        #expect(host.engine?.id == WhisperEngine.turboID)
        #expect(await whisper.prepares == 1)
    }

    @Test func preparingAnEngineIgnoresTheLiveFallbackAndLoadsTheRequestedOne() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let host = EngineHost(engineID: WhisperEngine.turboID, makeEngine: { $0 == english.id ? english : whisper })
        await host.load()
        // Live routing still falls back to the loaded Whisper for English.
        #expect(host.preparedEngine(for: .english)?.id == WhisperEngine.turboID)
        let prepared = try await host.prepareEngine(for: .english)
        #expect(prepared.id == EngineHost.defaultEngineID)
        #expect(await english.prepares == 1)
        #expect(host.engine?.id == WhisperEngine.turboID)
    }

    @Test func selectingAnEngineARecoveryIsLoadingSharesThatLoad() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let gate = DownloadGate()
        let whisper = GatedEngine(id: WhisperEngine.turboID, gate: gate)
        let host = EngineHost(makeEngine: { id -> any Transcriber in id == english.id ? english : whisper })
        await host.load()
        let recovery = Task { @MainActor in try await host.prepareEngine(for: .explicit(.japanese)) }
        await pollUntil { whisper.prepares == 1 }
        host.select(language: .explicit(.japanese))
        // Let the selection reach the shared load before the gate opens.
        try await Task.sleep(for: .milliseconds(50))
        #expect(host.state == .loading)
        await gate.release()
        _ = try await recovery.value
        await settle(host)
        #expect(host.engine?.id == WhisperEngine.turboID)
        #expect(whisper.prepares == 1)
    }

    @Test func concurrentPreparationsOfOneEngineShareASingleLoad() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let host = EngineHost(makeEngine: { $0 == english.id ? english : whisper })
        await host.load()
        async let a = host.prepareEngine(for: .explicit(.japanese))
        async let b = host.prepareEngine(for: .explicit(.hindi))
        _ = try await (a, b)
        #expect(await whisper.prepares == 1)
    }

    @Test func aFailedPreparationThrowsAndLeavesTheSelectionAlone() async throws {
        struct Failing: Transcriber {
            let id = WhisperEngine.turboID
            let displayName = "Failing"
            func prepare() async throws { throw EngineError.notPrepared(id: id) }
            func transcribe(samples: [Float]) async throws -> Transcription {
                Transcription(text: "", processingSeconds: 0, engineID: id)
            }
        }
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let host = EngineHost(makeEngine: { id -> any Transcriber in id == english.id ? english : Failing() })
        await host.load()
        await #expect(throws: EngineError.self) { _ = try await host.prepareEngine(for: .explicit(.japanese)) }
        #expect(host.engine?.id == EngineHost.defaultEngineID && host.preparedEngine(for: .explicit(.japanese)) == nil)
    }

    @Test func lateModelProgressCannotReplaceTheNewSelection() async {
        actor DelayedEngine: PreparationReporting {
            nonisolated let id = "whisper-large-v3-turbo"
            nonisolated let displayName = "Delayed"
            let gate: DownloadGate
            var completed = false
            init(gate: DownloadGate) { self.gate = gate }
            func prepare() async throws {}
            func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
                await report(.downloading(fraction: 0.25))
                await gate.wait()
                await report(.downloading(fraction: 0.75))
                completed = true
            }
            func transcribe(samples: [Float]) async throws -> Transcription {
                Transcription(text: "", processingSeconds: 0, engineID: id)
            }
        }
        let gate = DownloadGate()
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let delayed = DelayedEngine(gate: gate)
        let host = EngineHost(makeEngine: { id in
            if id == english.id { return english }
            return delayed
        })
        await host.load()
        host.select(language: .explicit(.hindi))
        await pollUntil { !(host.downloadProgress?.fraction != 0.25) }
        #expect(host.downloadProgress?.fraction == 0.25)
        host.select(language: .english)
        await settle(host)
        await gate.release()
        for _ in 0..<200 where !(await delayed.completed) { await Task.yield() }
        #expect(host.engine?.id == EngineHost.defaultEngineID)
        #expect({ if case .ready(engineID: EngineHost.defaultEngineID, _) = host.state { true } else { false } }())
        #expect(host.downloadProgress == nil)
    }

    @Test func anAlreadyPreparedWhisperCanHandleAnEnglishCaller() async throws {
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let host = EngineHost(engineID: WhisperEngine.turboID, makeEngine: { _ in whisper })
        await host.load()
        let adapter = HostEngine(host: host)
        #expect(try await adapter.transcribe(samples: [0]).engineID == WhisperEngine.turboID)
        #expect(try await adapter.transcribe(samples: [0], language: .explicit(.german)).engineID == WhisperEngine.turboID)
    }

    @Test func modelDownloadProgressIsVisibleUntilPreparationFinishes() async {
        actor ProgressEngine: PreparationReporting {
            nonisolated let id = "parakeet-tdt-v3"
            nonisolated let displayName = "Progress"
            let gate: DownloadGate
            init(gate: DownloadGate) { self.gate = gate }
            func prepare() async throws {}
            func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
                await report(.downloading(fraction: 0.25))
                await gate.wait()
                await report(.loadingModel)
            }
            func transcribe(samples: [Float]) async throws -> Transcription {
                Transcription(text: "", processingSeconds: 0, engineID: id)
            }
        }
        let gate = DownloadGate()
        let engine = ProgressEngine(gate: gate)
        let host = EngineHost(makeEngine: { _ in engine })
        host.start()
        await pollUntil { host.statusText.contains("25%") }
        #expect(host.statusText == "Downloading speech model: 25%")
        await gate.release()
        await pollUntil { if case .ready = host.state { true } else { false } }
        #expect(host.statusText == "Parakeet TDT 0.6B v3 ready")
    }

    @Test func startCanRetryAFailedLoadWithoutRestarting() async {
        actor RetryEngine: Transcriber {
            nonisolated let id = "parakeet-tdt-v3"
            nonisolated let displayName = "Retry"
            var attempts = 0
            func prepare() async throws {
                attempts += 1
                if attempts == 1 { throw CocoaError(.fileReadUnknown) }
            }
            func transcribe(samples: [Float]) async throws -> Transcription {
                Transcription(text: "", processingSeconds: 0, engineID: id)
            }
        }
        let engine = RetryEngine()
        let host = EngineHost(makeEngine: { _ in engine })
        host.start()
        await pollUntil { if case .failed = host.state { true } else { false } }
        #expect({ if case .failed = host.state { true } else { false } }())
        host.start()
        await pollUntil { if case .ready = host.state { true } else { false } }
        #expect({ if case .ready = host.state { true } else { false } }())
        #expect(await engine.attempts == 2)
    }

    @Test func startsLoading() {
        let host = EngineHost(makeEngine: { _ in StubEngine() })
        #expect(host.state == .loading)
        #expect(host.state.statusText == "Loading model\u{2026}")
    }

    @Test func becomesReadyAfterPrepareAndWarmUp() async {
        let host = EngineHost(makeEngine: { _ in StubEngine() })
        await host.load()
        guard case let .ready(engineID, loadSeconds) = host.state else {
            Issue.record("expected ready, got \(host.state)")
            return
        }
        #expect(engineID == "parakeet-tdt-v3")
        #expect(loadSeconds >= 0)
        #expect(host.state.statusText == "Parakeet TDT 0.6B v3 ready")
    }

    @Test func prepareFailureReportsFailed() async {
        let host = EngineHost(makeEngine: { _ in StubEngine(failOnPrepare: true) })
        await host.load()
        guard case let .failed(message) = host.state else {
            Issue.record("expected failed, got \(host.state)")
            return
        }
        #expect(host.state.statusText == "The speech model didn't load: \(message)")
    }

    @Test func anEngineThatIsntSelectedIsReleasedAfterSittingIdleAndReloadsOnDemand() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let sleeper = IdleSleeper()
        let host = EngineHost(makeEngine: { $0 == english.id ? english : whisper }, idleSleep: sleeper.sleep)
        await host.load()
        host.select(language: .explicit(.japanese))
        await settle(host)
        #expect(host.engine?.id == WhisperEngine.turboID)
        #expect(host.preparedEngines.count == 2)
        #expect(sleeper.pending == 1)

        // The earlier English engine is released; the selected Whisper stays.
        sleeper.fire()
        await pollUntil { host.preparedEngines.count == 1 }
        #expect(host.preparedEngines.first?.id == WhisperEngine.turboID)
        #expect(host.engine?.id == WhisperEngine.turboID)

        // A take that needs English loads it again instead of falling back to Whisper.
        let adapter = HostEngine(host: host)
        #expect(try await adapter.transcribe(samples: [0], language: .english).engineID == EngineHost.defaultEngineID)
        #expect(await english.prepares == 2)
        #expect(await whisper.prepares == 1)
        #expect(host.engine?.id == WhisperEngine.turboID && host.state != .loading)
    }

    @Test func aReleasedEngineIsNotLoadedEvenWhileTheWhisperThatCouldStandInIs() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let sleeper = IdleSleeper()
        let host = EngineHost(makeEngine: { $0 == english.id ? english : whisper }, idleSleep: sleeper.sleep)
        await host.load()
        host.select(language: .explicit(.japanese))
        await settle(host)
        #expect(host.hasLoadedEngine(for: .english))
        sleeper.fire()
        await pollUntil { host.preparedEngines.count == 1 }
        #expect(!host.hasLoadedEngine(for: .english))
        #expect(host.hasLoadedEngine(for: .explicit(.japanese)))
    }

    @Test func theEngineReadingATakeCountsTheWhisperStandIn() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let sleeper = IdleSleeper()
        let host = EngineHost(
            engineID: WhisperEngine.turboID, makeEngine: { $0 == english.id ? english : whisper }, idleSleep: sleeper.sleep)
        let adapter = HostEngine(host: host)
        // Nothing prepared yet.
        #expect(adapter.readingEngineID(for: .english) == nil)

        await host.load()
        #expect(adapter.readingEngineID(for: .english) == WhisperEngine.turboID)
        #expect(adapter.readingEngineID(for: .explicit(.japanese)) == WhisperEngine.turboID)

        host.select(language: .english)
        await settle(host)
        #expect(adapter.readingEngineID(for: .english) == EngineHost.defaultEngineID)
        #expect(adapter.readingEngineID(for: .auto(candidates: [.english, .japanese])) == WhisperEngine.turboID)

        // A released engine is loaded again for its own takes, so nothing stands in for it.
        host.select(language: .explicit(.japanese))
        await settle(host)
        sleeper.fire()
        await pollUntil { host.preparedEngines.count == 1 }
        #expect(adapter.readingEngineID(for: .english) == nil)
    }

    @Test func aTakeNeedingTheEngineTheSelectionIsLoadingJoinsThatLoad() async throws {
        let gate = DownloadGate()
        let made = LockedCounter()
        let host = EngineHost(makeEngine: {
            made.increment(); return GatedEngine(id: $0, gate: gate)
        })
        host.start()
        await pollUntil { made.value == 1 }
        let joined = Task { try await host.prepareEngine(for: .english) }
        for _ in 0..<20 { await Task.yield() }
        await gate.release()
        _ = try await joined.value
        await settle(host)
        #expect(made.value == 1)
        #expect(host.engine?.id == EngineHost.defaultEngineID)
    }

    @Test func theSelectedEngineIsNeverReleased() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let sleeper = IdleSleeper()
        let host = EngineHost(makeEngine: { _ in english }, idleSleep: sleeper.sleep)
        await host.load()
        // The selected engine never gets a countdown, so there is nothing that could release it.
        #expect(sleeper.pending == 0)
        sleeper.fire()
        #expect(host.preparedEngines.count == 1)
        #expect(host.engine?.id == EngineHost.defaultEngineID)
    }

    @Test func selectingAnEngineBackBeforeItsIdleTimeEndsKeepsIt() async throws {
        let english = RoutedStubEngine(id: EngineHost.defaultEngineID)
        let whisper = RoutedStubEngine(id: WhisperEngine.turboID)
        let sleeper = IdleSleeper()
        let host = EngineHost(makeEngine: { $0 == english.id ? english : whisper }, idleSleep: sleeper.sleep)
        await host.load()
        host.select(language: .explicit(.japanese))
        await settle(host)
        host.select(language: .english)
        await settle(host)
        // English's countdown was cancelled when it was selected again; only the idle Whisper is still counting down.
        await pollUntil { sleeper.pending == 1 }
        sleeper.fire()
        await pollUntil { host.preparedEngines.count == 1 }
        // English is selected again, so only the idle Whisper goes.
        #expect(host.preparedEngines.map(\.id) == [EngineHost.defaultEngineID])
        #expect(host.engine?.id == EngineHost.defaultEngineID)
        #expect(await english.prepares == 1)
    }

    @Test func unknownEngineReportsFailed() async {
        let host = EngineHost(engineID: "nope")
        await host.load()
        if case .failed = host.state {} else { Issue.record("expected failed, got \(host.state)") }
    }
}
