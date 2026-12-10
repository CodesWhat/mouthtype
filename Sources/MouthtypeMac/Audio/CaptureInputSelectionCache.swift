import CoreAudio
import Foundation
import Synchronization

/// Reuses the resolved capture input between takes. Enumerating devices costs about six Core Audio property reads
/// per device, and the answer is almost always the same as at the last press. The two preference stores are read on
/// every call (a local decode), so a preference or priority change is seen at once; a device list, default input,
/// rate or channel change is reported by `observe` and drops the cached result. Errors are never cached.
final class CaptureInputSelectionCache: Sendable {
    struct Preferences: Equatable, Sendable {
        var priority: MicrophonePriority?
        var preferred: PreferredMicrophone?
    }

    struct Scan: Sendable {
        var devices: [MicrophoneDevice]
        var defaultInput: AudioDeviceID?
    }

    private struct State {
        var generation = 0
        var cached: (preferences: Preferences, generation: Int, selection: CaptureInputSelection)?
    }

    private let state = Mutex(State())
    private let loadPreferences: @Sendable () throws -> Preferences
    private let scan: @Sendable () throws -> Scan
    private let observer: DeviceListObserver?

    /// Production wiring: both stores from `UserDefaults.standard`, a live Core Audio scan, and listeners on the
    /// system device list, the default input and each scanned device's rate and input channels.
    convenience init() {
        let box = InvalidationBox()
        let observer = DeviceListObserver { box.fire() }
        self.init(
            loadPreferences: Self.standardPreferences,
            scan: {
                // Every device is watched, usable or not, and before any is read: an aggregate edited into a valid input,
                // or a format change during the scan, then still invalidates.
                let ids = try InputDevice.allDeviceIDs()
                observer.watch(ids)
                return Scan(devices: InputDevice.microphones(in: ids), defaultInput: InputDevice.defaultInputID())
            },
            observer: observer)
        box.attach(self)
    }

    init(
        loadPreferences: @escaping @Sendable () throws -> Preferences,
        scan: @escaping @Sendable () throws -> Scan,
        observer: DeviceListObserver? = nil
    ) {
        self.loadPreferences = loadPreferences
        self.scan = scan
        self.observer = observer
    }

    /// Drops the cached selection. Called when the device list, default input or a device's format changes.
    func invalidate() {
        state.withLock {
            $0.generation += 1
            $0.cached = nil
        }
    }

    func current() throws -> CaptureInputSelection {
        let preferences = try loadPreferences()
        let (hit, generation) = state.withLock { state -> (CaptureInputSelection?, Int) in
            if let cached = state.cached, cached.preferences == preferences, cached.generation == state.generation {
                return (cached.selection, state.generation)
            }
            return (nil, state.generation)
        }
        if let hit { return hit }
        let found = try scan()
        let selection = try CaptureInputSelection.resolve(
            preferred: preferences.priority?.enabled == true ? nil : preferences.preferred,
            priority: preferences.priority, devices: found.devices, defaultInput: found.defaultInput)
        state.withLock { state in
            // A change that landed during the scan makes this result suspect; use it once, do not keep it.
            if state.generation == generation { state.cached = (preferences, generation, selection) }
        }
        return selection
    }

    private static func standardPreferences() throws -> Preferences {
        let priority = try MicrophonePriority.load()
        return Preferences(priority: priority, preferred: priority?.enabled == true ? nil : try PreferredMicrophone.load())
    }
}

/// Lets the convenience initializer hand the observer a callback before `self` exists.
private final class InvalidationBox: Sendable {
    private struct Weak: @unchecked Sendable { weak var cache: CaptureInputSelectionCache? }
    private let target = Mutex(Weak())
    func attach(_ cache: CaptureInputSelectionCache) { target.withLock { $0.cache = cache } }
    func fire() { target.withLock { $0.cache }?.invalidate() }
}

/// Core Audio listeners behind the selection cache: the system device list and default input for good, plus the
/// rate and input channels of every device the last scan saw.
final class DeviceListObserver: Sendable {
    private struct Registration: @unchecked Sendable {
        var object: AudioObjectID
        var address: AudioObjectPropertyAddress
        var block: AudioObjectPropertyListenerBlock
    }

    private let queue = DispatchQueue(label: "mouthtype.capture.device-list-observer")
    private let changed: @Sendable () -> Void
    private let registrations = Mutex<[Registration]>([])
    private let watched = Mutex<[AudioDeviceID]>([])

    init(changed: @escaping @Sendable () -> Void) {
        self.changed = changed
        add(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal)
        add(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
    }

    deinit {
        for registration in registrations.withLock({ $0 }) {
            var address = registration.address
            AudioObjectRemovePropertyListenerBlock(registration.object, &address, queue, registration.block)
        }
    }

    /// Replaces the per-device listeners with ones for `ids`.
    func watch(_ ids: [AudioDeviceID]) {
        let changedSet = watched.withLock { current -> Bool in
            guard current != ids else { return false }
            current = ids
            return true
        }
        guard changedSet else { return }
        let stale = registrations.withLock { all -> [Registration] in
            let perDevice = all.filter { $0.object != AudioObjectID(kAudioObjectSystemObject) }
            all.removeAll { $0.object != AudioObjectID(kAudioObjectSystemObject) }
            return perDevice
        }
        for registration in stale {
            var address = registration.address
            AudioObjectRemovePropertyListenerBlock(registration.object, &address, queue, registration.block)
        }
        for id in ids {
            add(id, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal)
            add(id, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput)
            add(id, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal)
        }
    }

    private func add(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) {
        let changed = changed
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            registrations.withLock { $0.append(Registration(object: object, address: address, block: block)) }
        }
    }
}
