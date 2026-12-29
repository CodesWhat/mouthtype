import Foundation
import MouthtypeTestSupport
import Testing
import os
@testable import MouthtypeMac

@MainActor private final class OutputObservation: QuietOutputObservation {
    var changed = false
    var cancelled = false
    func cancel() { cancelled = true }
}

private enum OutputFailure: Error { case unavailable }

@MainActor private final class QuietOutputFake: QuietOutputAccess {
    var current = QuietOutput(id: 1, uid: "speakers")
    var identity = QuietOutput(id: 1, uid: "speakers")
    var muted = false
    var unavailable = false
    var writeFails = false
    var observeFails = false
    var beforeRead: (() -> Void)?
    var writes: [(UInt32, Bool)] = []
    var observations: [OutputObservation] = []
    var hasMute = true
    var volumes: [UInt32: Float] = [0: 0.5]
    var volumeWrites: [(element: UInt32, volume: Float)] = []
    var failingElements: Set<UInt32> = []
    var quantize: (Float) -> Float = { $0 }
    var ignoresWrites = false
    var beforeVolumeRead: (() -> Void)?
    var beforeVolumeWrite: (() -> Void)?
    var lowered: [QuietVolumeChannel]?
    func currentOutput() throws -> QuietOutput {
        if unavailable { throw OutputFailure.unavailable }
        return current
    }
    func output(forUID uid: String) throws -> QuietOutput? {
        if unavailable { throw OutputFailure.unavailable }
        return identity.uid == uid ? identity : nil
    }
    func isMuted(_ output: QuietOutput) throws -> Bool {
        guard !unavailable, identity == output else { throw OutputFailure.unavailable }
        beforeRead?()
        return muted
    }
    func setMuted(_ muted: Bool, output: QuietOutput) throws {
        guard hasMute, !writeFails, identity == output else { throw OutputFailure.unavailable }
        writes.append((output.id, muted))
        self.muted = muted
        observations.filter { !$0.cancelled }.forEach { $0.changed = true }
    }
    func volumeElements(_ output: QuietOutput) throws -> [UInt32] { volumes.keys.sorted() }
    func volume(_ element: UInt32, output: QuietOutput) throws -> Float {
        guard !unavailable, identity == output, let volume = volumes[element] else { throw OutputFailure.unavailable }
        beforeVolumeRead?()
        return volume
    }
    func setVolume(_ volume: Float, element: UInt32, output: QuietOutput) throws {
        beforeVolumeWrite?()
        guard !failingElements.contains(element), identity == output else { throw OutputFailure.unavailable }
        volumeWrites.append((element, volume))
        if !ignoresWrites { volumes[element] = quantize(volume) }
    }
    func observeChanges(_ output: QuietOutput, lowered: [QuietVolumeChannel]?) throws -> any QuietOutputObservation {
        if observeFails { throw OutputFailure.unavailable }
        self.lowered = lowered
        let observation = OutputObservation()
        observations.append(observation)
        return observation
    }
    func userChanged(muted: Bool? = nil) {
        if let muted { self.muted = muted }
        observations.filter { !$0.cancelled }.forEach { $0.changed = true }
    }
}

@MainActor @Suite struct RecordingAudioQuietTests {
    @Test func offAndPreexistingMuteAreNeverChanged() {
        let output = QuietOutputFake()
        let off = RecordingAudioQuiet(output: output, mode: { .off })
        off.begin(); off.end()
        #expect(output.writes.isEmpty && output.observations.isEmpty)
        output.muted = true
        let on = RecordingAudioQuiet(output: output, mode: { .mute })
        on.begin(); on.end()
        #expect(output.writes.isEmpty && output.observations.isEmpty)
    }

    @Test func restoresOnlyItsOwnMuteOnce() {
        let output = QuietOutputFake()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        quiet.begin(); quiet.begin()
        #expect(output.muted)
        #expect(output.writes.count == 1)
        #expect(output.observations.count == 1)
        quiet.end(); quiet.end()
        #expect(!output.muted)
        #expect(output.writes.map { $0.1 } == [true, false])
        #expect(output.observations.first?.cancelled == true)
    }

    @Test(arguments: [true, false]) func userChangesRelinquishRestoration(remute: Bool) {
        let output = QuietOutputFake()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        quiet.begin()
        if remute { output.userChanged(muted: false); output.userChanged(muted: true) } else { output.userChanged() }  // Volume change while still muted.
        quiet.end()
        #expect(output.writes.map { $0.1 } == [true])
        #expect(output.muted)
        #expect(output.observations.first?.cancelled == true)
    }

    @Test func userChangeDuringRestoreReadIsNotOverwritten() {
        let output = QuietOutputFake()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        quiet.begin()
        output.beforeRead = { output.userChanged() }
        quiet.end()
        #expect(output.writes.map { $0.1 } == [true])
        #expect(output.observations.first?.cancelled == true)
    }

    @Test func restoresOriginalDeviceInsteadOfNewDefault() {
        let output = QuietOutputFake()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        quiet.begin()
        output.current = QuietOutput(id: 2, uid: "headphones")
        quiet.end()
        #expect(output.writes.map { $0.0 } == [1, 1])
        #expect(!output.muted)
    }

    @Test func disconnectedOrReusedDeviceIsNotWritten() {
        let output = QuietOutputFake()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        quiet.begin()
        output.identity = QuietOutput(id: 1, uid: "different-device")
        quiet.end()
        #expect(output.writes.map { $0.1 } == [true])
        #expect(output.observations.first?.cancelled == true)
    }

    @Test func failuresDoNotOwnOrInventOutputChanges() {
        let output = QuietOutputFake()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        output.unavailable = true
        quiet.begin(); quiet.end()
        #expect(output.writes.isEmpty)
        output.unavailable = false
        output.writeFails = true
        quiet.begin(); quiet.end()
        #expect(output.writes.isEmpty)
        output.writeFails = false
        output.observeFails = true
        quiet.begin(); quiet.end()
        #expect(output.writes.map { $0.1 } == [true, false])
        #expect(!output.muted)
    }

    @Test func preferenceDefaultsToMuteAndOldOnOffValuesKeepTheirMeaning() {
        let name = TestDefaults.name("QuietAudioTests")
        let defaults = TestDefaults.suite(name)!
        #expect(QuietAudioPreference.mode(defaults) == .mute)
        defaults.set(true, forKey: QuietAudioPreference.key)
        #expect(QuietAudioPreference.mode(defaults) == .mute)
        defaults.set(false, forKey: QuietAudioPreference.key)
        #expect(QuietAudioPreference.mode(defaults) == .off)
        for mode in QuietAudioMode.allCases {
            QuietAudioPreference.set(mode, in: defaults)
            #expect(QuietAudioPreference.mode(defaults) == mode)
            #expect(defaults.object(forKey: QuietAudioPreference.key) as? Bool == (mode != .off))
        }
        // An older build turning it off wins over a stored Lower.
        QuietAudioPreference.set(.lower, in: defaults)
        defaults.set(false, forKey: QuietAudioPreference.key)
        #expect(QuietAudioPreference.mode(defaults) == .off)
    }

    /// The switch and the mode are saved apart, and nothing read between them may be a mode nobody chose.
    @Test func turningItOnNeverReadsAsTheOldMode() {
        let defaults = TestDefaults.make("QuietAudioOrder")
        QuietAudioPreference.set(.mute, in: defaults)
        QuietAudioPreference.set(.off, in: defaults)
        let seen = OSAllocatedUnfairLock(initialState: [QuietAudioMode]())
        let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { _ in
            let mode = QuietAudioPreference.mode(defaults)
            seen.withLock { $0.append(mode) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        QuietAudioPreference.set(.lower, in: defaults)
        let modes = seen.withLock { $0 }
        #expect(modes.last == .lower && modes.allSatisfy { $0 == .off || $0 == .lower }, "\(modes)")
    }

    @Test func aCrashedMuteIsRestoredOnNextLaunch() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        let crashed = RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker)
        crashed.begin()  // Process dies here: end() never runs.
        #expect(output.muted && marker.markedUID == "speakers")
        let relaunched = RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker)
        #expect(relaunched.recoverFromCrash())
        #expect(!output.muted)
        #expect(marker.markedUID == nil)
    }

    @Test func aCleanEndLeavesNothingToRecover() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker)
        quiet.begin(); quiet.end()
        #expect(marker.markedUID == nil)
        output.muted = true  // The user's own mute later.
        #expect(!quiet.recoverFromCrash())
        #expect(output.muted)
    }

    @Test func aStaleMarkerNeverUnmutesAnotherDeviceOrAnAlreadyUnmutedOne() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        marker.markedUID = "headphones"
        output.muted = true
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker)
        #expect(!quiet.recoverFromCrash())
        #expect(output.muted && output.writes.isEmpty && marker.markedUID == nil)
        marker.markedUID = "speakers"
        output.muted = false
        #expect(!quiet.recoverFromCrash())
        #expect(output.writes.isEmpty && marker.markedUID == nil)
    }

    @Test func recoveryReachesAMarkedDeviceThatIsNoLongerTheDefault() {
        let output = QuietOutputFake()
        output.identity = QuietOutput(id: 2, uid: "headphones")
        output.current = QuietOutput(id: 1, uid: "speakers")
        output.muted = true
        let marker = InMemoryQuietMuteMarker()
        marker.markedUID = "headphones"
        #expect(RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker).recoverFromCrash())
        #expect(!output.muted && output.writes.count == 1 && output.writes[0] == (2, false))
        #expect(marker.markedUID == nil)
    }

    @Test func recoveryClearsTheMarkerWhenTheMarkedDeviceIsGone() {
        let output = QuietOutputFake()
        output.muted = true
        let marker = InMemoryQuietMuteMarker()
        marker.markedUID = "usb-dac"
        #expect(!RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker).recoverFromCrash())
        #expect(output.muted && output.writes.isEmpty && marker.markedUID == nil)
    }

    @Test func aFailedMuteWriteLeavesNoMarker() {
        let output = QuietOutputFake()
        output.writeFails = true
        let marker = InMemoryQuietMuteMarker()
        RecordingAudioQuiet(output: output, mode: { .mute }, marker: marker).begin()
        #expect(marker.markedUID == nil)
    }

    @Test func defaultsMarkerRoundTrips() throws {
        let defaults = TestDefaults.make("RecordingAudioQuietTests")
        let marker = DefaultsQuietMuteMarker(defaults)
        #expect(marker.markedUID == nil)
        marker.markedUID = "speakers"
        #expect(DefaultsQuietMuteMarker(defaults).markedUID == "speakers")
        marker.markedUID = nil
        #expect(DefaultsQuietMuteMarker(defaults).markedUID == nil)
    }

    private func lowering(
        _ output: QuietOutputFake, _ marker: InMemoryQuietMuteMarker = InMemoryQuietMuteMarker()
    ) -> RecordingAudioQuiet {
        RecordingAudioQuiet(output: output, mode: { .lower }, marker: marker)
    }

    @Test func lowerTakesAFifthAndRestoresTheExactVolumeOnce() {
        let output = QuietOutputFake()
        output.volumes = [0: 0.73]
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin(); quiet.begin()
        #expect(output.volumes[0] == Float(0.73) * 0.2)
        #expect(output.writes.isEmpty && output.volumeWrites.count == 1)
        #expect(output.lowered?.first?.applied == Float(0.73) * 0.2)
        #expect(marker.markedUID == nil && marker.volumeRecords.map(\.uid) == ["speakers"])
        quiet.end(); quiet.end()
        #expect(output.volumes[0] == 0.73)
        #expect(output.volumeWrites.count == 2 && marker.volumeRecords.isEmpty)
        #expect(output.observations.first?.cancelled == true)
    }

    @Test func theRecordIsSavedBeforeTheFirstVolumeWrite() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        var saved: [QuietVolumeRecord] = []
        output.beforeVolumeWrite = { if saved.isEmpty { saved = marker.volumeRecords } }
        lowering(output, marker).begin()
        #expect(saved == [QuietVolumeRecord(uid: "speakers", channels: [.init(element: 0, earlier: 0.5, target: 0.1)])])
    }

    @Test func mutedOrSilentOutputsAreLeftAlone() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        output.muted = true
        let quiet = lowering(output, marker)
        quiet.begin(); quiet.end()
        output.muted = false
        output.volumes = [0: 0]
        quiet.begin(); quiet.end()
        #expect(output.writes.isEmpty && output.volumeWrites.isEmpty && marker.volumeRecords.isEmpty)
    }

    @Test func aChannelOnlyOutputRestoresEachChannel() {
        let output = QuietOutputFake()
        output.hasMute = false
        output.volumes = [1: 0.8, 2: 0.4]
        let quiet = lowering(output)
        quiet.begin()
        #expect(output.volumes == [1: Float(0.8) * 0.2, 2: Float(0.4) * 0.2])
        quiet.end()
        #expect(output.volumes == [1: 0.8, 2: 0.4] && output.writes.isEmpty)
    }

    @Test func noVolumeControlFallsBackToMute() {
        let output = QuietOutputFake()
        output.volumes = [:]
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin()
        #expect(output.muted && marker.markedUID == "speakers")
        quiet.end()
        #expect(!output.muted && marker.markedUID == nil && marker.volumeRecords.isEmpty)
    }

    @Test func aQuantizedReadBackStillCountsAsOurs() {
        let output = QuietOutputFake()
        output.volumes = [0: 0.5]
        output.quantize = { ($0 * 16).rounded() / 16 }
        let quiet = lowering(output)
        quiet.begin()
        #expect(output.volumes[0] == 0.125)
        #expect(output.lowered?.first?.isOurs(0.125) == true)
        quiet.end()
        #expect(output.volumes[0] == 0.5)
    }

    @Test(arguments: [Float(0.9), 0.0, 0.12]) func aChangedVolumeIsNeverOverwritten(volume: Float) {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin()
        output.volumes[0] = volume  // Caught by the restore read even with no notification.
        quiet.end()
        #expect(output.volumes[0] == volume && output.volumeWrites.count == 1 && marker.volumeRecords.isEmpty)
    }

    @Test func anObservedVolumeChangeRelinquishesEvenAtOurVolume() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin()
        output.userChanged()
        quiet.end()
        #expect(output.volumeWrites.count == 1 && output.writes.isEmpty && marker.volumeRecords.isEmpty)
    }

    /// The device may or may not unmute when its volume is written.
    @Test(arguments: [false, true]) func aMuteDuringALoweredTakeStaysOnOverTheRestoredVolume(writesUnmute: Bool) {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin()
        output.muted = true
        if writesUnmute { output.beforeVolumeWrite = { output.muted = false } }
        quiet.end()
        #expect(output.volumes[0] == 0.5 && output.muted && marker.volumeRecords.isEmpty)
        #expect(output.writes.count == (writesUnmute ? 1 : 0))
    }

    @Test func aChangeDuringTheRestoreReadIsNotOverwritten() {
        let output = QuietOutputFake()
        let quiet = lowering(output)
        quiet.begin()
        output.beforeVolumeRead = { output.userChanged() }
        quiet.end()
        #expect(output.volumeWrites.count == 1)
    }

    @Test func switchingOutputMidTakeRestoresTheOriginalOne() {
        let output = QuietOutputFake()
        let quiet = lowering(output)
        quiet.begin()
        output.current = QuietOutput(id: 2, uid: "headphones")
        quiet.end()
        #expect(output.volumes[0] == 0.5)
    }

    @Test func anUnpluggedOutputIsRestoredWhenItComesBack() {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin()
        output.identity = QuietOutput(id: 2, uid: "headphones")
        quiet.end()
        #expect(output.volumeWrites.count == 1 && marker.volumeRecords.count == 1)
        output.identity = QuietOutput(id: 7, uid: "speakers")  // Back, under a new numeric ID.
        output.current = output.identity
        quiet.begin()  // Restored first, so the take lowers from the real volume.
        #expect(output.volumes[0] == 0.1)
        quiet.end()
        #expect(output.volumes[0] == 0.5 && marker.volumeRecords.isEmpty)
    }

    @Test(arguments: [true, false]) func crashRestoreNeedsTheVolumeWeApplied(stillOurs: Bool) {
        let output = QuietOutputFake()
        let marker = InMemoryQuietMuteMarker()
        lowering(output, marker).begin()  // Process dies here.
        if !stillOurs { output.volumes[0] = 0.3 }
        let relaunched = RecordingAudioQuiet(output: output, mode: { .off }, marker: marker)
        #expect(relaunched.recoverFromCrash() == stillOurs)
        #expect(output.volumes[0] == (stillOurs ? 0.5 : 0.3))
        #expect(marker.volumeRecords.isEmpty)
    }

    @Test func aCrashBetweenTheWriteAndTheReadBackStillRestores() {
        let output = QuietOutputFake()
        output.volumes = [1: 0.125, 2: 0.5]  // Channel 1 was quantized; channel 2 was never written.
        let marker = InMemoryQuietMuteMarker()
        marker.volumeRecords = [
            QuietVolumeRecord(
                uid: "speakers", channels: [.init(element: 1, earlier: 0.5, target: 0.1), .init(element: 2, earlier: 0.5, target: 0.1)])
        ]
        #expect(lowering(output, marker).recoverFromCrash())
        #expect(output.volumes == [1: 0.5, 2: 0.5] && marker.volumeRecords.isEmpty)
    }

    @Test func aDeviceThatAppliesLateIsStillRestored() {
        let output = QuietOutputFake()
        output.ignoresWrites = true
        let quiet = lowering(output)
        quiet.begin()
        output.volumes[0] = 0.1  // The write lands after the read-back.
        output.ignoresWrites = false
        quiet.end()
        #expect(output.volumes[0] == 0.5)
    }

    @Test(arguments: [Float(0.1625), 0.0375])
    func aVolumeKeyPressOnADeviceThatAppliesLateIsKept(volume: Float) {
        let output = QuietOutputFake()
        output.ignoresWrites = true
        let quiet = lowering(output)
        quiet.begin()
        output.volumes[0] = volume  // One key step from the lowered 0.1.
        output.ignoresWrites = false
        quiet.end()
        #expect(output.volumes[0] == volume)
    }

    @Test func aFailedLoweringWriteLeavesNothingHalfDone() {
        let output = QuietOutputFake()
        output.volumes = [1: 0.8, 2: 0.4]
        output.failingElements = [2]
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin(); quiet.end()
        #expect(output.volumes == [1: 0.8, 2: 0.4])
        #expect(marker.volumeRecords.isEmpty && output.observations.isEmpty && !output.muted)
    }

    @Test func aFailedObservationRestoresTheVolume() {
        let output = QuietOutputFake()
        output.observeFails = true
        let marker = InMemoryQuietMuteMarker()
        lowering(output, marker).begin()
        #expect(output.volumes[0] == 0.5 && marker.volumeRecords.isEmpty)
    }

    @Test func aFailedRestoreKeepsTheRecordAndIsRetried() {
        let output = QuietOutputFake()
        output.volumes = [1: 0.8, 2: 0.4]
        let marker = InMemoryQuietMuteMarker()
        let quiet = lowering(output, marker)
        quiet.begin()
        output.failingElements = [2]
        quiet.end()
        #expect(marker.volumeRecords.count == 1)
        quiet.begin()  // Still failing: never lower from our own quiet volume.
        #expect(output.volumes[2] == Float(0.4) * 0.2)
        quiet.end()
        output.failingElements = []
        #expect(quiet.recoverFromCrash())
        #expect(output.volumes == [1: 0.8, 2: 0.4] && marker.volumeRecords.isEmpty)
    }

    @Test func anOldMuteRecordStillRecoversUnderLower() throws {
        let name = TestDefaults.name("RecordingAudioQuietTests")
        let defaults = try #require(TestDefaults.suite(name))
        defaults.set("speakers", forKey: "quietOtherAudioMutedUID")
        let output = QuietOutputFake()
        output.muted = true
        let quiet = RecordingAudioQuiet(output: output, mode: { .lower }, marker: DefaultsQuietMuteMarker(defaults))
        #expect(quiet.recoverFromCrash())
        #expect(!output.muted && output.volumeWrites.isEmpty)
    }

    @Test func defaultsVolumeRecordsRoundTrip() throws {
        let name = TestDefaults.name("RecordingAudioQuietTests")
        let defaults = try #require(TestDefaults.suite(name))
        let record = QuietVolumeRecord(uid: "speakers", channels: [.init(element: 1, earlier: 0.5, target: 0.1, applied: 0.125)])
        let marker = DefaultsQuietMuteMarker(defaults)
        marker.volumeRecords = [record]
        #expect(DefaultsQuietMuteMarker(defaults).volumeRecords == [record])
        #expect(marker.markedUID == nil)
        marker.volumeRecords = []
        #expect(defaults.object(forKey: DefaultsQuietMuteMarker.volumeKey) == nil)
    }
}
