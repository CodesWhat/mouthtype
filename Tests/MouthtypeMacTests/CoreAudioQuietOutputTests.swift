import CoreAudio
import Foundation
import Testing
@testable import MouthtypeMac

@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MOUTHTYPE_NATIVE_AUDIO_TESTS"] == "1"))
struct CoreAudioQuietOutputTests {
    @Test func delayedOwnMuteNotificationsStillAllowRestoration() async throws {
        let output = CoreAudioQuietOutput()
        let device = try output.currentOutput()
        try #require(try !output.isMuted(device), "Native audio checks require an initially unmuted output")
        defer { try? output.setMuted(false, output: device) }

        for _ in 0..<10 {
            let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
            quiet.begin()
            try await Task.sleep(for: .milliseconds(150))
            #expect(try output.isMuted(device))
            quiet.end()
            #expect(try !output.isMuted(device))
            try output.setMuted(false, output: device)
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test func subsequentUnmuteAndRemutePreserveTheNewMute() async throws {
        let output = CoreAudioQuietOutput()
        let device = try output.currentOutput()
        try #require(try !output.isMuted(device), "Native audio checks require an initially unmuted output")
        defer { try? output.setMuted(false, output: device) }
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        quiet.begin()
        try await Task.sleep(for: .milliseconds(150))
        try output.setMuted(false, output: device)
        try await Task.sleep(for: .milliseconds(150))
        try output.setMuted(true, output: device)
        try await Task.sleep(for: .milliseconds(150))
        quiet.end()
        #expect(try output.isMuted(device))
    }

    @Test func volumeAdjustmentWhileMutedRelinquishesRestoration() async throws {
        let output = CoreAudioQuietOutput()
        let device = try output.currentOutput()
        try #require(try !output.isMuted(device), "Native audio checks require an initially unmuted output")
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        try #require(AudioObjectGetPropertyData(device.id, &address, 0, nil, &size, &volume) == noErr)
        let original = volume
        let quiet = RecordingAudioQuiet(output: output, mode: { .mute })
        defer {
            quiet.end()
            volume = original
            _ = AudioObjectSetPropertyData(device.id, &address, 0, nil, size, &volume)
            try? output.setMuted(false, output: device)
        }
        quiet.begin()
        try await Task.sleep(for: .milliseconds(150))
        volume = original < 0.95 ? original + 0.01 : original - 0.01
        try #require(AudioObjectSetPropertyData(device.id, &address, 0, nil, size, &volume) == noErr)
        try await Task.sleep(for: .milliseconds(150))
        quiet.end()
        #expect(try output.isMuted(device))
    }

    /// The volumes to put back, or a failed requirement when the output can't show a lowered volume.
    private func volumes(_ output: CoreAudioQuietOutput, _ device: QuietOutput) throws -> [(element: UInt32, volume: Float)] {
        let volumes = try output.volumeElements(device).map { ($0, try output.volume($0, output: device)) }
        try #require(!volumes.isEmpty && volumes.allSatisfy { $0.1 > 0.05 }, "Native volume checks require an audible output with a volume control")
        return volumes
    }

    @Test func loweringRestoresTheExactVolumeAndIgnoresItsOwnNotifications() async throws {
        let output = CoreAudioQuietOutput()
        let device = try output.currentOutput()
        try #require(try !output.isMuted(device), "Native audio checks require an initially unmuted output")
        let earlier = try volumes(output, device)
        defer { for (element, volume) in earlier { try? output.setVolume(volume, element: element, output: device) } }
        for _ in 0..<5 {
            let quiet = RecordingAudioQuiet(output: output, mode: { .lower })
            quiet.begin()
            try await Task.sleep(for: .milliseconds(150))
            for (element, volume) in earlier { #expect(try output.volume(element, output: device) < volume * 0.5) }
            quiet.end()
            for (element, volume) in earlier { #expect(abs(try output.volume(element, output: device) - volume) <= QuietVolumeChannel.tolerance) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    @Test func aMuteOverALoweredVolumeStaysAndTheVolumeComesBack() async throws {
        let output = CoreAudioQuietOutput()
        let device = try output.currentOutput()
        try #require(try !output.isMuted(device), "Native audio checks require an initially unmuted output")
        let earlier = try volumes(output, device)
        defer {
            for (element, volume) in earlier { try? output.setVolume(volume, element: element, output: device) }
            try? output.setMuted(false, output: device)
        }
        let quiet = RecordingAudioQuiet(output: output, mode: { .lower })
        quiet.begin()
        try await Task.sleep(for: .milliseconds(150))
        try output.setMuted(true, output: device)
        try await Task.sleep(for: .milliseconds(150))
        quiet.end()
        #expect(try output.isMuted(device))
        for (element, volume) in earlier { #expect(abs(try output.volume(element, output: device) - volume) <= QuietVolumeChannel.tolerance) }
    }
}
