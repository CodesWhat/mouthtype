import Foundation
import Observation

/// The live level on Setup's microphone check. It listens only to move the meter: every recording is thrown away, so
/// nothing is transcribed, saved or pasted.
@MainActor @Observable final class SetupMicCheck {
    /// The input level right now, 0 to 1.
    private(set) var level = 0.0
    /// Set once the meter has moved clearly since listening started.
    private(set) var heard = false
    private(set) var isRunning = false
    private(set) var error: String?
    /// Which microphone is in use.
    private(set) var inputLine = ""

    /// A recording holds its samples in memory, so it is dropped and started again this often.
    static let ticksPerRecording = 600
    static let heardLevel = 0.3

    private let capture: any DictationCapturing
    private let readLevel: @MainActor () -> Float
    private let canStart: @MainActor () -> Bool
    private let readInputLine: @MainActor () -> String
    private let sleep: @Sendable (Duration) async throws -> Void
    private var task: Task<Void, Never>?
    /// Runs when the check lets go of the microphone.
    var onCaptureReleased: (@MainActor () -> Void)?

    init(
        capture: any DictationCapturing, readLevel: @escaping @MainActor () -> Float,
        canStart: @escaping @MainActor () -> Bool = { true }, inputLine: @escaping @MainActor () -> String = { "" },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.capture = capture
        self.readLevel = readLevel
        self.canStart = canStart
        readInputLine = inputLine
        self.sleep = sleep
        capture.onInterrupted = { [weak self] in self?.restart() }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        heard = false
        error = nil
        inputLine = readInputLine()
        let previous = task
        task = Task { [weak self] in
            // A stopped check may still be letting go of the microphone.
            await previous?.value
            await self?.run()
        }
    }

    /// Lets go of the microphone. A failure stays, so the check doesn't start again by itself.
    func stop() {
        guard isRunning else { return }
        task?.cancel()
        isRunning = false
        level = 0
    }

    /// Stops and forgets a failure, for leaving the step.
    func reset() {
        stop()
        if error != nil { error = nil }
    }

    /// Starts again after a failure.
    func retry() {
        guard error != nil else { return }
        error = nil
        start()
    }

    /// The input went away or changed: drop the recording, read the input's name again and start once more.
    private func restart() {
        guard isRunning else { return }
        stop()
        start()
    }

    /// Returns once the last recording has been dropped.
    func finished() async { await task?.value }

    private func run() async {
        while !Task.isCancelled {
            guard canStart() else { return fail(SetupTestTake.busyMessage) }
            do {
                try await capture.start(keyDownAtNanos: HostClock.now())
            } catch CaptureError.busy {
                return fail(SetupTestTake.busyMessage)
            } catch {
                fail(error.localizedDescription)
                onCaptureReleased?()
                return
            }
            for _ in 0..<Self.ticksPerRecording {
                if Task.isCancelled { break }
                try? await sleep(.milliseconds(100))
                if Task.isCancelled { break }
                level = SetupTestTake.meterFraction(db: Double(readLevel()))
                if level >= Self.heardLevel { heard = true }
            }
            await capture.cancel()
        }
        onCaptureReleased?()
    }

    private func fail(_ message: String) {
        guard !Task.isCancelled else { return }
        error = message
        isRunning = false
        level = 0
    }
}
