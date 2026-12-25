import AppKit
import Foundation

/// The session's real lock and display state, read to correct the notification-driven state when a wake or unlock was missed.
@MainActor
protocol ScreenStateReading {
    /// Whether the login session says the screen is locked. Nil when it can't be read.
    func sessionIsLocked() -> Bool?
    func displayIsAsleep() -> Bool
}

struct SystemScreenState: ScreenStateReading {
    func sessionIsLocked() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    func displayIsAsleep() -> Bool { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
}

/// Tracks whether anybody is at the screen: it is away while the screen is locked or the display or Mac is asleep. The
/// notification centers and the session reader are injectable so tests drive them. Starts as available.
@MainActor
final class ScreenInterruptionObserver {
    /// Posted on the distributed center when the screen locks and unlocks. They have no public constants.
    static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    /// Fired each time the screen goes away (a lock or a sleep), including when it already was.
    var onInterruption: (@MainActor () -> Void)?

    private var locked = false
    private var asleep = false
    private let state: any ScreenStateReading

    /// Bumped on every lock or sleep. A take that saw the epoch change since it was released was not delivered to a screen
    /// that stayed available, even if the screen is back now.
    private(set) var awayEpoch = 0

    /// True while the screen is locked or asleep. Waking the display onto the lock screen doesn't bring anyone back. While
    /// away, each read checks the session's real state first, so a missed unlock or wake can't leave it stuck.
    var isAway: Bool {
        if locked || asleep { reconcile() }
        return locked || asleep
    }

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        state: any ScreenStateReading = SystemScreenState()
    ) {
        self.state = state
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observe(name, on: workspaceCenter, goesAway: true) { $0.asleep = true }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observe(name, on: workspaceCenter, goesAway: false) { $0.asleep = false }
        }
        observe(Self.screenLocked, on: distributedCenter, goesAway: true) { $0.locked = true }
        observe(Self.screenUnlocked, on: distributedCenter, goesAway: false) { $0.locked = false }
    }

    /// The system's own answer right now, ignoring the notification-driven state: the session is locked or the display is
    /// asleep. For the last check before an event, which a notification still queued on the main actor hasn't reached.
    func liveIsAway() -> Bool { state.sessionIsLocked() == true || state.displayIsAsleep() }

    /// Whether somebody is at the screen now: false when it is locked or asleep, true only when the session says unlocked,
    /// nil when it can't say.
    func presence() -> Bool? {
        if isAway || liveIsAway() { return false }
        return state.sessionIsLocked() == false ? true : nil
    }

    /// Clears the away state when the session says it is unlocked and the display is awake.
    private func reconcile() {
        guard state.sessionIsLocked() == false, !state.displayIsAsleep() else { return }
        locked = false
        asleep = false
    }

    /// The observer lives as long as the app, so the tokens are not kept.
    private func observe(
        _ name: Notification.Name, on center: NotificationCenter, goesAway: Bool,
        _ update: @escaping @MainActor (ScreenInterruptionObserver) -> Void
    ) {
        _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                update(self)
                if goesAway {
                    self.awayEpoch += 1
                    self.onInterruption?()
                } else if self.locked || self.asleep {
                    self.reconcile()
                }
            }
        }
    }
}
