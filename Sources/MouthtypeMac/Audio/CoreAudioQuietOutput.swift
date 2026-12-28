import CoreAudio
import Foundation

@MainActor
final class CoreAudioQuietOutput: QuietOutputAccess {
    private enum Failure: Error { case unavailable, unsupported, status(OSStatus) }

    func currentOutput() throws -> QuietOutput {
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id))
        guard id != kAudioObjectUnknown, let uid = InputDevice.uid(of: id) else { throw Failure.unavailable }
        return QuietOutput(id: id, uid: uid)
    }

    func output(forUID uid: String) throws -> QuietOutput? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var qualifier: CFString = uid as CFString
        try withUnsafeMutablePointer(to: &qualifier) { pointer in
            try check(
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), pointer,
                    &size, &id))
        }
        guard id != kAudioObjectUnknown, InputDevice.uid(of: id) == uid else { return nil }
        return QuietOutput(id: id, uid: uid)
    }

    func isMuted(_ output: QuietOutput) throws -> Bool {
        try validate(output)
        var address = muteAddress
        // An output with a volume but no mute switch can still be lowered.
        guard AudioObjectHasProperty(output.id, &address) else { return false }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try check(AudioObjectGetPropertyData(output.id, &address, 0, nil, &size, &value))
        return value != 0
    }

    func setMuted(_ muted: Bool, output: QuietOutput) throws {
        try validate(output)
        var address = muteAddress
        var settable: DarwinBoolean = false
        try check(AudioObjectIsPropertySettable(output.id, &address, &settable))
        guard settable.boolValue else { throw Failure.unsupported }
        var value: UInt32 = muted ? 1 : 0
        try check(AudioObjectSetPropertyData(output.id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value))
    }

    func volumeElements(_ output: QuietOutput) throws -> [UInt32] {
        try validate(output)
        if isSettableVolume(kAudioObjectPropertyElementMain, device: output.id) { return [kAudioObjectPropertyElementMain] }
        let channels = try outputChannelCount(output.id)
        guard channels > 0 else { return [] }
        return (1...channels).filter { isSettableVolume($0, device: output.id) }
    }

    func volume(_ element: UInt32, output: QuietOutput) throws -> Float {
        try validate(output)
        var address = quietVolumeAddress(element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        try check(AudioObjectGetPropertyData(output.id, &address, 0, nil, &size, &value))
        return value
    }

    func setVolume(_ volume: Float, element: UInt32, output: QuietOutput) throws {
        try validate(output)
        var address = quietVolumeAddress(element)
        var value: Float32 = volume
        try check(AudioObjectSetPropertyData(output.id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value))
    }

    func observeChanges(_ output: QuietOutput, lowered: [QuietVolumeChannel]?) throws -> any QuietOutputObservation {
        try validate(output)
        return try CoreAudioQuietObservation(device: output.id, lowered: lowered)
    }

    private func isSettableVolume(_ element: UInt32, device: AudioDeviceID) -> Bool {
        var address = quietVolumeAddress(element)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private func outputChannelCount(_ device: AudioDeviceID) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size))
        let data = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { data.deallocate() }
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, data))
        let buffers = UnsafeMutableAudioBufferListPointer(data.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + $1.mNumberChannels }
    }

    private var muteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    private func validate(_ output: QuietOutput) throws {
        guard InputDevice.uid(of: output.id) == output.uid else { throw Failure.unavailable }
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw Failure.status(status) }
    }
}

private func quietVolumeAddress(_ element: UInt32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
}

private final class QuietOutputChange: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var changed: Bool { lock.withLock { value } }
    func markChanged() { lock.withLock { value = true } }
}

@MainActor
private final class CoreAudioQuietObservation: QuietOutputObservation {
    private let change = QuietOutputChange()
    private var registration: QuietOutputListener?
    var changed: Bool { change.changed }

    init(device: AudioDeviceID, lowered: [QuietVolumeChannel]?) throws {
        registration = try QuietOutputListener(device: device, lowered: lowered, change: change)
    }

    func cancel() { registration = nil }
}

private final class QuietOutputListener {
    private let device: AudioDeviceID
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertySelectorWildcard,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementWildcard)
    private let block: AudioObjectPropertyListenerBlock

    init(device: AudioDeviceID, lowered: [QuietVolumeChannel]?, change: QuietOutputChange) throws {
        self.device = device
        block = { count, addresses in
            for address in UnsafeBufferPointer(start: addresses, count: Int(count)) {
                switch address.mSelector {
                case kAudioDevicePropertyMute:
                    // A mute over a lowered volume isn't a volume change: the volume is still ours to put back.
                    guard lowered == nil else { continue }
                    var property = AudioObjectPropertyAddress(
                        mSelector: kAudioDevicePropertyMute,
                        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
                    var muted: UInt32 = 0
                    var size = UInt32(MemoryLayout<UInt32>.size)
                    let read = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &muted)
                    // Our mute can notify after registration. A matching value is still ours.
                    if read != noErr || muted == 0 { change.markChanged() }
                case kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyVolumeDecibels:
                    guard let lowered else {
                        change.markChanged()
                        continue
                    }
                    // Our volume write notifies too. Only a different value on a control we wrote is someone else's.
                    // A failed read isn't a change: the restore reads again before it writes.
                    guard let channel = lowered.first(where: { $0.element == address.mElement }) else { continue }
                    var property = quietVolumeAddress(channel.element)
                    var volume: Float32 = 0
                    var size = UInt32(MemoryLayout<Float32>.size)
                    if AudioObjectGetPropertyData(device, &property, 0, nil, &size, &volume) == noErr, !channel.isOurs(volume) {
                        change.markChanged()
                    }
                default: break
                }
            }
        }
        // A nil queue marks ownership loss at the callback, before any MainActor hop.
        let status = AudioObjectAddPropertyListenerBlock(device, &address, nil, block)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    deinit { _ = AudioObjectRemovePropertyListenerBlock(device, &address, nil, block) }
}
