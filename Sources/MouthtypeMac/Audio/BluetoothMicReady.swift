import Foundation

/// How long a Bluetooth microphone is kept running after a take, so the next one doesn't wait for the headset to switch to
/// its microphone mode again. Off by default: macOS shows the microphone indicator for as long as it runs.
enum BluetoothMicReady: String, CaseIterable, Sendable {
    case off, oneMinute, fiveMinutes

    static let key = "keepBluetoothMicReady"

    /// An unknown stored value reads as off.
    static func current(_ defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .off
    }
    static func set(_ value: Self, in defaults: UserDefaults = .standard) { defaults.set(value.rawValue, forKey: key) }

    var duration: TimeInterval? {
        switch self {
        case .off: nil
        case .oneMinute: 60
        case .fiveMinutes: 300
        }
    }

    var label: String {
        switch self {
        case .off: "Off"
        case .oneMinute: "For 1 minute"
        case .fiveMinutes: "For 5 minutes"
        }
    }
}

/// Which wait, if any, is keeping a unit running after a take. It only decides: its owner starts the timer and stops the
/// unit. A value confined to the owner's queue; times are `HostClock` nanoseconds the owner passes in.
struct MicReadyHold {
    /// One timer to run. A newer wait, or none, makes it stale.
    struct Wait: Equatable, Sendable {
        var number: Int
        var seconds: TimeInterval
    }

    private var number = 0
    /// When the take that is being waited on ended. Nil while nothing waits.
    private var since: UInt64?

    var isWaiting: Bool { since != nil }

    /// Seconds a unit on `transport` stays running, `elapsed` seconds after its take ended. Nil to stop it now.
    static func remaining(transport: String, setting: BluetoothMicReady, elapsed: TimeInterval) -> TimeInterval? {
        guard transport == "bluetooth", let duration = setting.duration, elapsed < duration else { return nil }
        return duration - elapsed
    }

    /// A take ended. The wait to run, or nil to stop the unit now.
    mutating func takeEnded(transport: String, setting: BluetoothMicReady, now: UInt64) -> Wait? {
        cancel()
        guard let seconds = Self.remaining(transport: transport, setting: setting, elapsed: 0) else { return nil }
        since = now
        return Wait(number: number, seconds: seconds)
    }

    /// The setting changed during a wait. The wait that replaces it, or nil to stop the unit now.
    mutating func settingChanged(to setting: BluetoothMicReady, now: UInt64) -> Wait? {
        guard let since,
            let seconds = Self.remaining(transport: "bluetooth", setting: setting, elapsed: HostClock.seconds(from: since, to: now))
        else {
            cancel()
            return nil
        }
        number += 1
        return Wait(number: number, seconds: seconds)
    }

    /// Ends the wait: a new take began, or the unit is stopping.
    mutating func cancel() {
        number += 1
        since = nil
    }

    /// Whether `wait`'s timer still speaks for the unit.
    func isCurrent(_ wait: Wait) -> Bool { since != nil && wait.number == number }
}
