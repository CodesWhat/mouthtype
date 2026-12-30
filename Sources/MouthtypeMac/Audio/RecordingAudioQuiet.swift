import Foundation

@MainActor
protocol RecordingAudioQuieting: AnyObject {
    func begin()
    func end()
}

struct QuietOutput: Equatable, Sendable {
    var id: UInt32
    var uid: String
}

/// One volume control we lowered: the output's main element, or one channel where there is no main volume.
struct QuietVolumeChannel: Codable, Equatable, Sendable {
    /// Devices round what we write, so values match within this.
    static let tolerance: Float = 0.005
    /// Half a volume-key step, so one key press isn't taken for our write. Used only while the device hasn't reported what
    /// it did with our write.
    static let unconfirmedTolerance: Float = 0.032

    var element: UInt32
    var earlier: Float
    var target: Float
    /// Read back after the write. Nil until the device has shown a change.
    var applied: Float?

    func isEarlier(_ volume: Float) -> Bool { abs(volume - earlier) <= Self.tolerance }

    /// True while the control still holds what our write left there.
    func isOurs(_ volume: Float) -> Bool {
        if let applied { return abs(volume - applied) <= Self.tolerance }
        // A crash before the read-back, or a device that applies late: it may still show the earlier volume.
        return isEarlier(volume) || (volume < earlier && abs(volume - target) <= Self.unconfirmedTolerance)
    }
}

struct QuietVolumeRecord: Codable, Equatable, Sendable {
    var uid: String
    var channels: [QuietVolumeChannel]
}

@MainActor
protocol QuietOutputObservation: AnyObject {
    var changed: Bool { get }
    func cancel()
}

@MainActor
protocol QuietOutputAccess: AnyObject {
    func currentOutput() throws -> QuietOutput
    /// The output device with this UID, or nil when it is no longer present.
    func output(forUID uid: String) throws -> QuietOutput?
    func isMuted(_ output: QuietOutput) throws -> Bool
    func setMuted(_ muted: Bool, output: QuietOutput) throws
    /// The settable volume controls: the main one, else each settable channel, else none.
    func volumeElements(_ output: QuietOutput) throws -> [UInt32]
    func volume(_ element: UInt32, output: QuietOutput) throws -> Float
    func setVolume(_ volume: Float, element: UInt32, output: QuietOutput) throws
    /// `lowered` is the volumes we wrote, or nil when we muted. Our own writes must not count as changes.
    func observeChanges(_ output: QuietOutput, lowered: [QuietVolumeChannel]?) throws -> any QuietOutputObservation
}

/// Remembers what we changed until we restore it, so a crash that skips `end()` can be repaired on next launch.
@MainActor
protocol QuietMuteMarkerStore: AnyObject {
    var markedUID: String? { get set }
    /// Lowered volumes, one record per output. An output that is gone keeps its record until it comes back.
    var volumeRecords: [QuietVolumeRecord] { get set }
}

@MainActor
final class InMemoryQuietMuteMarker: QuietMuteMarkerStore {
    var markedUID: String?
    var volumeRecords: [QuietVolumeRecord] = []
}

@MainActor
final class DefaultsQuietMuteMarker: QuietMuteMarkerStore {
    static let key = "quietOtherAudioMutedUID"
    static let volumeKey = "quietOtherAudioLoweredVolumes"
    private let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }
    var markedUID: String? {
        get { defaults.string(forKey: Self.key) }
        set { newValue == nil ? defaults.removeObject(forKey: Self.key) : defaults.set(newValue, forKey: Self.key) }
    }
    var volumeRecords: [QuietVolumeRecord] {
        get { defaults.data(forKey: Self.volumeKey).flatMap { try? JSONDecoder().decode([QuietVolumeRecord].self, from: $0) } ?? [] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.volumeKey)
            } else if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.volumeKey)
            }
        }
    }
}

@MainActor
final class RecordingAudioQuiet: RecordingAudioQuieting {
    /// Lower leaves this share of the volume the output had when the take started.
    static let loweredShare: Float = 0.2

    private let output: any QuietOutputAccess
    private let mode: @MainActor () -> QuietAudioMode
    private let marker: any QuietMuteMarkerStore
    private var owned: (device: QuietOutput, observation: any QuietOutputObservation, lowered: Bool)?

    init(
        output: any QuietOutputAccess, mode: @escaping @MainActor () -> QuietAudioMode,
        marker: any QuietMuteMarkerStore = InMemoryQuietMuteMarker()
    ) {
        self.output = output
        self.mode = mode
        self.marker = marker
    }

    /// Call once at launch. If a previous run muted or lowered an output and never restored it (a crash or
    /// force-quit), restore that output now, wherever the default has moved since. Returns true when it restored one.
    /// A mute marker for a device that is gone or already unmuted is dropped without touching anything.
    @discardableResult
    func recoverFromCrash() -> Bool {
        guard owned == nil else { return false }
        let restoredVolume = restorePendingVolumes()
        let restoredMute = recoverMute()
        return restoredVolume || restoredMute
    }

    private func recoverMute() -> Bool {
        guard let uid = marker.markedUID else { return false }
        marker.markedUID = nil
        guard let device = try? output.output(forUID: uid),
            (try? output.isMuted(device)) == true
        else {
            Log.app.notice("Stale quiet-audio marker cleared; the output was not left muted")
            return false
        }
        do {
            try output.setMuted(false, output: device)
            Log.app.notice("Restored output muted by a previous run that did not exit cleanly")
            return true
        } catch {
            Log.app.error("Could not restore output muted by a previous run")
            return false
        }
    }

    func begin() {
        guard owned == nil else { return }
        // A lowered output that was unplugged or refused the restore gets it now, before anything is measured.
        restorePendingVolumes()
        let mode = mode()
        guard mode != .off else { return }
        do {
            let device = try output.currentOutput()
            guard try !output.isMuted(device) else { return }
            if mode == .lower {
                let elements = try output.volumeElements(device)
                if !elements.isEmpty {
                    try lower(device, elements: elements)
                    return
                }
            }
            try mute(device)
        } catch {
            // Quieting an unsupported or missing output never prevents a dictation.
        }
    }

    private func mute(_ device: QuietOutput) throws {
        marker.markedUID = device.uid
        do { try output.setMuted(true, output: device) } catch {
            marker.markedUID = nil
            throw error
        }
        do {
            // The output adapter also filters delayed notifications from our mute write.
            let observation = try output.observeChanges(device, lowered: nil)
            owned = (device, observation, false)
        } catch {
            if (try? output.isMuted(device)) == true { try? output.setMuted(false, output: device) }
            marker.markedUID = nil
        }
    }

    private func lower(_ device: QuietOutput, elements: [UInt32]) throws {
        // Still unrestored: lowering again would treat our own quiet volume as the user's.
        guard !marker.volumeRecords.contains(where: { $0.uid == device.uid }) else { return }
        var channels = try elements.compactMap { element -> QuietVolumeChannel? in
            let earlier = try output.volume(element, output: device)
            guard earlier > 0 else { return nil }
            return QuietVolumeChannel(element: element, earlier: earlier, target: earlier * Self.loweredShare)
        }
        guard !channels.isEmpty else { return }
        save(QuietVolumeRecord(uid: device.uid, channels: channels))
        do {
            for channel in channels { try output.setVolume(channel.target, element: channel.element, output: device) }
            for index in channels.indices {
                let readBack = try output.volume(channels[index].element, output: device)
                if !channels[index].isEarlier(readBack) { channels[index].applied = readBack }
            }
            save(QuietVolumeRecord(uid: device.uid, channels: channels))
            owned = (device, try output.observeChanges(device, lowered: channels), true)
        } catch {
            if let record = marker.volumeRecords.first(where: { $0.uid == device.uid }) { settle(record) }
        }
    }

    func end() {
        guard let ownership = owned else { return }
        owned = nil
        defer { ownership.observation.cancel() }
        if ownership.lowered {
            guard let record = marker.volumeRecords.first(where: { $0.uid == ownership.device.uid }) else { return }
            settle(record) { ownership.observation.changed }
        } else {
            defer { marker.markedUID = nil }
            guard (try? output.isMuted(ownership.device)) == true, !ownership.observation.changed else { return }
            try? output.setMuted(false, output: ownership.device)
        }
    }

    @discardableResult
    private func restorePendingVolumes() -> Bool {
        var restored = false
        for record in marker.volumeRecords where settle(record) { restored = true }
        return restored
    }

    /// Puts a record's volumes back where they are still ours, and drops the record once nothing is left to do. It is
    /// kept when the output is gone or a read or write fails. Any control holding someone else's value leaves the
    /// whole output alone. A mute the user added while the volume was low stays on. Returns true when it wrote a restore.
    @discardableResult
    private func settle(_ record: QuietVolumeRecord, userTookOver: () -> Bool = { false }) -> Bool {
        guard let device = try? output.output(forUID: record.uid),
            let volumes = try? record.channels.map({ try output.volume($0.element, output: device) })
        else { return false }
        let current = zip(record.channels, volumes)
        // Asked after the reads, so a change that lands during them still wins.
        guard !userTookOver(), current.allSatisfy({ $0.isOurs($1) || $0.isEarlier($1) }) else {
            forget(record.uid)
            return false
        }
        let muted = (try? output.isMuted(device)) == true
        var restored = false
        var failed = false
        for (channel, volume) in current where channel.isOurs(volume) {
            do {
                try output.setVolume(channel.earlier, element: channel.element, output: device)
                restored = true
            } catch {
                // A control that never left its earlier volume has nothing to put back.
                if !channel.isEarlier(volume) { failed = true }
            }
        }
        // Some outputs unmute when their volume is written.
        if muted, restored, (try? output.isMuted(device)) == false { try? output.setMuted(true, output: device) }
        if failed { Log.app.error("Could not restore a lowered output volume; will try again") } else { forget(record.uid) }
        return restored
    }

    private func save(_ record: QuietVolumeRecord) {
        marker.volumeRecords = marker.volumeRecords.filter { $0.uid != record.uid } + [record]
    }

    private func forget(_ uid: String) {
        marker.volumeRecords = marker.volumeRecords.filter { $0.uid != uid }
    }
}

enum QuietAudioMode: String, CaseIterable, Sendable {
    case off, lower, mute

    var label: String {
        switch self {
        case .off: "Off"
        case .lower: "Lower"
        case .mute: "Mute"
        }
    }
}

/// Off stays in the old on/off key so older builds still read it; Lower or Mute lives beside it.
enum QuietAudioPreference {
    static let key = "quietOtherAudio"
    static let modeKey = "quietOtherAudioMode"
    static func mode(_ defaults: UserDefaults = .standard) -> QuietAudioMode {
        guard defaults.object(forKey: key) as? Bool ?? true else { return .off }
        return defaults.string(forKey: modeKey) == QuietAudioMode.lower.rawValue ? .lower : .mute
    }
    static func set(_ mode: QuietAudioMode, in defaults: UserDefaults = .standard) {
        // The mode first, so nothing reads the switch turned on with the old mode.
        if mode != .off { defaults.set(mode.rawValue, forKey: modeKey) }
        defaults.set(mode != .off, forKey: key)
    }
}
