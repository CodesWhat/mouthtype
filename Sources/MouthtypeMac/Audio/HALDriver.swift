import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// A unit built and initialized for one input, not started.
struct HALBuiltUnit {
    var unit: AudioUnit
    var context: RenderContext
    /// What the unit delivers.
    var format: AVAudioFormat
}

/// What `HALInput` asks of Core Audio and the system around it. Tests supply their own, so no microphone is opened.
struct HALDriver: Sendable {
    var build: @Sendable (InputDevice) throws -> HALBuiltUnit = { try HALInput.build(device: $0) }
    /// Restarts a running unit in the device's new format.
    var reformat: @Sendable (AudioUnit, InputDevice, RenderContext) throws -> AVAudioFormat = {
        try HALInput.restart($0, device: $1, context: $2)
    }
    var start: @Sendable (AudioUnit) -> OSStatus = { AudioOutputUnitStart($0) }
    var stop: @Sendable (AudioUnit) -> Void = { AudioOutputUnitStop($0) }
    var isRunning: @Sendable (AudioUnit) -> Bool = { unit in
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size)
        return status == noErr && running != 0
    }
    var snapshot: @Sendable (AudioDeviceID) -> DeviceWatcher.Snapshot = { DeviceWatcher.snapshot(of: $0) }
    var transport: @Sendable (AudioDeviceID) -> String = { InputDevice.transport(of: $0) }
    /// Whether a take starting now would still pick this device.
    var isChosen: @Sendable (AudioDeviceID) -> Bool = { id in (try? CaptureInputSelection.current())?.device.id == id }
    /// The screen is locked or asleep, or another user's session is in front.
    var screenAway: @Sendable () -> Bool = {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool == true || session["kCGSSessionOnConsoleKey"] as? Bool == false
    }
    var setting: @Sendable () -> BluetoothMicReady = { BluetoothMicReady.current() }
    var now: @Sendable () -> UInt64 = { HostClock.now() }
    var schedule: @Sendable (_ seconds: TimeInterval, _ fire: @escaping @Sendable () -> Void) -> Void = { seconds, fire in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: fire)
    }

    static let coreAudio = HALDriver()
}
