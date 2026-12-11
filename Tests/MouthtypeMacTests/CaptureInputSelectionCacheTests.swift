import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import MouthtypeMac

@Suite struct CaptureInputSelectionCacheTests {
    private let desk = MicrophoneDevice(uid: "desk", name: "Desk", input: .init(sampleRate: 48_000, channels: 1, id: 11))
    private let builtin = MicrophoneDevice(uid: "built-in", name: "Built-in", input: .init(sampleRate: 48_000, channels: 1, id: 22))

    private final class World: Sendable {
        let preferences = Mutex(CaptureInputSelectionCache.Preferences())
        let devices = Mutex<[MicrophoneDevice]>([])
        let defaultInput = Mutex<AudioDeviceID?>(nil)
        let scans = Mutex(0)

        func cache() -> CaptureInputSelectionCache {
            CaptureInputSelectionCache(
                loadPreferences: { self.preferences.withLock { $0 } },
                scan: {
                    self.scans.withLock { $0 += 1 }
                    return .init(devices: self.devices.withLock { $0 }, defaultInput: self.defaultInput.withLock { $0 })
                })
        }
    }

    @Test func twoUnchangedStartsScanOnce() throws {
        let world = World()
        world.devices.withLock { $0 = [builtin, desk] }
        world.defaultInput.withLock { $0 = 22 }
        let cache = world.cache()
        let first = try cache.current()
        let second = try cache.current()
        #expect(first == second)
        #expect(first.device == builtin.input)
        #expect(world.scans.withLock { $0 } == 1)
    }

    @Test func hotPluggingAHigherPriorityMicWinsOnTheNextTake() throws {
        let world = World()
        world.devices.withLock { $0 = [builtin] }
        world.defaultInput.withLock { $0 = 22 }
        world.preferences.withLock {
            $0.priority = .init(
                enabled: true, devices: [.init(uid: desk.uid, name: desk.name), .init(uid: builtin.uid, name: builtin.name)])
        }
        let cache = world.cache()
        #expect(try cache.current().device == builtin.input)
        world.devices.withLock { $0 = [builtin, desk] }
        cache.invalidate()
        #expect(try cache.current().device == desk.input)
        #expect(world.scans.withLock { $0 } == 2)
    }

    @Test func aDefaultInputChangeIsPickedUpAfterInvalidation() throws {
        let world = World()
        world.devices.withLock { $0 = [builtin, desk] }
        world.defaultInput.withLock { $0 = 22 }
        let cache = world.cache()
        #expect(try cache.current().device == builtin.input)
        world.defaultInput.withLock { $0 = 11 }
        cache.invalidate()
        #expect(try cache.current().device == desk.input)
    }

    @Test func preferenceAndPriorityChangesInvalidateWithoutASignal() throws {
        let world = World()
        world.devices.withLock { $0 = [builtin, desk] }
        world.defaultInput.withLock { $0 = 22 }
        let cache = world.cache()
        #expect(try cache.current().device == builtin.input)
        world.preferences.withLock { $0.preferred = .init(uid: desk.uid, name: desk.name) }
        #expect(try cache.current().device == desk.input)
        world.preferences.withLock {
            $0.priority = .init(enabled: true, devices: [.init(uid: builtin.uid, name: builtin.name)])
        }
        #expect(try cache.current().device == builtin.input)
    }

    @Test func aMissingFixedMicStillThrowsAndIsNeverCached() throws {
        let world = World()
        world.devices.withLock { $0 = [builtin] }
        world.defaultInput.withLock { $0 = 22 }
        world.preferences.withLock { $0.preferred = .init(uid: desk.uid, name: desk.name) }
        let cache = world.cache()
        #expect(throws: CaptureError.self) { try cache.current() }
        world.devices.withLock { $0 = [builtin, desk] }
        #expect(try cache.current().device == desk.input)
        #expect(world.scans.withLock { $0 } == 2)
    }
}
