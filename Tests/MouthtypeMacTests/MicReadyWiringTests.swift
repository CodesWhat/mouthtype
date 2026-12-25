import AppKit
import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import MouthtypeMac

/// An input that only records what the app asks of a kept microphone. Nothing is opened.
private final class ReleaseSpy: CaptureInputDriving {
    enum Call: Equatable {
        case release(wait: Bool)
        case settingChanged
    }

    private let log = Mutex<[Call]>([])
    var calls: [Call] { log.withLock { $0 } }

    func prepare(device: InputDevice, followsDefault: Bool) throws {}
    func start(device: InputDevice, followsDefault: Bool, sink: InputSink) throws -> InputDevice { device }
    func stop() {}
    func releaseReady(wait: Bool) { log.withLock { $0.append(.release(wait: wait)) } }
    func readySettingChanged() { log.withLock { $0.append(.settingChanged) } }
}

/// The settings models write the process's standard defaults, so each test puts back what it changed.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct MicReadyWiringTests {
    private func delegate() -> (AppDelegate, ReleaseSpy) {
        let spy = ReleaseSpy()
        let delegate = AppDelegate.forTesting()
        delegate.micCapture = MicCapture(
            capture: AudioCapture(
                input: spy,
                resolveInput: {
                    CaptureInputSelection(device: InputDevice(sampleRate: 48_000, channels: 1, id: 1), followsDefault: false)
                }))
        return (delegate, spy)
    }

    private func restoring(_ keys: [String], _ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        try body()
    }

    @Test(arguments: [BluetoothMicReady.off, .oneMinute])
    func quittingReleasesTheMicrophoneAndWaitsOnlyWithTheSettingOn(setting: BluetoothMicReady) {
        restoring([BluetoothMicReady.key]) {
            BluetoothMicReady.set(setting, in: .standard)
            let (delegate, spy) = delegate()
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            #expect(spy.calls == [.release(wait: setting != .off)])
        }
    }

    @Test func turningTheSettingOffInSettingsReachesTheInput() {
        restoring([BluetoothMicReady.key]) {
            BluetoothMicReady.set(.oneMinute, in: .standard)
            let (delegate, spy) = delegate()
            delegate.settingsWindow.model.microphone.setReady(.off)
            #expect(spy.calls == [.settingChanged])
        }
    }

    @Test func choosingAMicrophoneReleasesTheKeptOne() {
        restoring([PreferredMicrophone.defaultsKey, MicrophonePriority.defaultsKey]) {
            let (delegate, spy) = delegate()
            delegate.settingsWindow.model.microphone.choose(.systemDefault)
            #expect(spy.calls == [.release(wait: false)])
        }
    }

    @Test(arguments: ["willSleep", "screenLocked"])
    func sleepAndLockReleaseTheKeptMicrophone(event: String) {
        let (delegate, spy) = delegate()
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        delegate.watchForMicInterruptions(workspaceCenter: workspace, distributedCenter: distributed)
        if event == "willSleep" {
            workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        } else {
            distributed.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        #expect(spy.calls == [.release(wait: false)])
        withExtendedLifetime(delegate) {}
    }
}
