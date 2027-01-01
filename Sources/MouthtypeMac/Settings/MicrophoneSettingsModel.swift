import CoreAudio
import Foundation
import Observation

enum MicrophoneChoice: Hashable {
    case systemDefault
    case device(String)
    case priorityList
    case invalidPreference
}

@MainActor @Observable final class MicrophoneSettingsModel {
    private let defaults: UserDefaults
    private let devices: () throws -> [MicrophoneDevice]
    private let defaultInput: () -> AudioDeviceID?
    private let onChanged: () -> Void
    private let transport: (AudioDeviceID) -> String
    private let onReadyChanged: () -> Void
    private(set) var ready = BluetoothMicReady.off
    private var bluetoothConnected = false
    /// The Keep Bluetooth mic ready row: with a Bluetooth input connected, or to turn it off again.
    var showsReadyRow: Bool { bluetoothConnected || ready != .off }
    private(set) var choice = MicrophoneChoice.systemDefault
    private(set) var inputs: [MicrophoneDevice] = []
    private(set) var priority: MicrophonePriority?
    private(set) var preferred: PreferredMicrophone?
    private(set) var error: String?
    private(set) var systemDefaultName: String?
    /// The one test-take owner, shared with Setup. Nil hides the Test microphone row.
    var testTake: SetupTestTake?

    var status: String {
        if choice == .priorityList, let priority {
            if let selected = priority.devices.first(where: { choice in inputs.contains { $0.uid == choice.uid } }) {
                return "Using \(selected.name), the first available input in your list."
            }
            return priority.fallbackToDefault ? "No listed input is available. Using System Default." : "No listed input is available. Reconnect one or change your list."
        }
        if let preferred, !inputs.contains(where: { $0.uid == preferred.uid }) {
            return "\(preferred.name) is unavailable. Reconnect it or choose another input."
        }
        if inputs.isEmpty { return "No microphone found. Connect one, then refresh inputs." }
        if preferred != nil { return "Using this microphone. Your system input is unchanged." }
        return "Using System Default" + (systemDefaultName.map { " (\($0))." } ?? ".")
    }

    /// Whether `status` says a take can't use a microphone, so the line is drawn as an error.
    var statusFailed: Bool {
        if choice == .priorityList, let priority {
            let listed = priority.devices.contains { choice in inputs.contains { $0.uid == choice.uid } }
            return inputs.isEmpty || (!listed && !priority.fallbackToDefault)
        }
        if let preferred { return !inputs.contains { $0.uid == preferred.uid } }
        return inputs.isEmpty
    }

    init(
        defaults: UserDefaults = .standard,
        devices: @escaping () throws -> [MicrophoneDevice] = { try InputDevice.availableMicrophones() },
        defaultInput: @escaping () -> AudioDeviceID? = { InputDevice.defaultInputID() },
        onChanged: @escaping () -> Void = {},
        transport: @escaping (AudioDeviceID) -> String = { InputDevice.transport(of: $0) },
        onReadyChanged: @escaping () -> Void = {}
    ) {
        self.defaults = defaults
        self.devices = devices
        self.defaultInput = defaultInput
        self.onChanged = onChanged
        self.transport = transport
        self.onReadyChanged = onReadyChanged
        refresh()
    }

    func refresh() {
        error = nil
        ready = BluetoothMicReady.current(defaults)
        do {
            priority = try MicrophonePriority.load(defaults)
            preferred = priority?.enabled == true ? nil : try PreferredMicrophone.load(defaults)
            choice = priority?.enabled == true ? .priorityList : preferred.map { .device($0.uid) } ?? .systemDefault
        } catch {
            preferred = nil
            choice = .invalidPreference
            self.error = String(describing: error)
        }
        do {
            inputs = try devices()
            let id = defaultInput()
            systemDefaultName = inputs.first { $0.input.id == id }?.name
        } catch {
            inputs = []
            systemDefaultName = nil
            self.error = String(describing: error)
        }
        bluetoothConnected = inputs.contains { transport($0.input.id) == "bluetooth" }
    }

    func setReady(_ value: BluetoothMicReady) {
        guard value != ready else { return }
        BluetoothMicReady.set(value, in: defaults)
        ready = value
        onReadyChanged()
    }

    func choose(_ choice: MicrophoneChoice) {
        do {
            let selected: PreferredMicrophone?
            switch choice {
            case .systemDefault: selected = nil
            case .device(let uid):
                guard let device = inputs.first(where: { $0.uid == uid }) else { throw CaptureError.selectedMicrophoneUnavailable }
                selected = PreferredMicrophone(uid: device.uid, name: device.name)
            case .priorityList:
                var policy = (try? MicrophonePriority.load(defaults)) ?? MicrophonePriority(enabled: false, devices: [])
                if policy.devices.isEmpty, let initial = preferred ?? inputs.first.map({ PreferredMicrophone(uid: $0.uid, name: $0.name) }) {
                    policy.devices = [initial]
                }
                policy.enabled = true
                try policy.save(in: defaults)
                refresh()
                onChanged()
                return
            case .invalidPreference: return
            }
            try PreferredMicrophone.save(selected, in: defaults)
            if var policy = try? MicrophonePriority.load(defaults) {
                policy.enabled = false
                try policy.save(in: defaults)
            } else {
                defaults.removeObject(forKey: MicrophonePriority.defaultsKey)
            }
            refresh()
            onChanged()
        } catch { self.error = String(describing: error) }
    }
    private func updatePriority(_ change: (inout MicrophonePriority) -> Void) {
        do {
            guard var policy = try MicrophonePriority.load(defaults) else { return }
            change(&policy)
            try policy.save(in: defaults)
            refresh()
            onChanged()
        } catch { self.error = String(describing: error) }
    }

    func addPriority(uid: String) {
        guard let input = inputs.first(where: { $0.uid == uid }), priority?.devices.contains(where: { $0.uid == uid }) != true else { return }
        updatePriority { $0.devices.append(PreferredMicrophone(uid: input.uid, name: input.name)) }
    }

    func movePriority(uid: String, offset: Int) {
        guard let index = priority?.devices.firstIndex(where: { $0.uid == uid }),
            let count = priority?.devices.count, (0..<count).contains(index + offset)
        else { return }
        updatePriority { $0.devices.swapAt(index, index + offset) }
    }

    func removePriority(uid: String) { updatePriority { $0.devices.removeAll { $0.uid == uid } } }
    func setPriorityFallback(_ enabled: Bool) { updatePriority { $0.fallbackToDefault = enabled } }

}
