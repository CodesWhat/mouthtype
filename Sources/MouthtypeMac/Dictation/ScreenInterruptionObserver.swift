import AppKit
import Foundation

/// Tracks whether anybody is at the screen: it is away while the screen is locked or the display or Mac is asleep. The
/// notification centers are injectable so tests post the notifications themselves. Starts as available.
@MainActor
final class ScreenInterruptionObserver {
    /// Posted on the distributed center when the screen locks and unlocks. They have no public constants.
    static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    /// Fired each time the screen goes away (a lock or a sleep), including when it already was.
    var onInterruption: (@MainActor () -> Void)?

    private var locked = false
    private var asleep = false

    /// True while the screen is locked or asleep. Waking the display onto the lock screen doesn't bring anyone back.
    var isAway: Bool { locked || asleep }

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
    ) {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observe(name, on: workspaceCenter) { $0.asleep = true }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observe(name, on: workspaceCenter) { $0.asleep = false }
        }
        observe(Self.screenLocked, on: distributedCenter) { $0.locked = true }
        observe(Self.screenUnlocked, on: distributedCenter) { $0.locked = false }
    }

    /// The observer lives as long as the app, so the tokens are not kept.
    private func observe(_ name: Notification.Name, on center: NotificationCenter, _ update: @escaping @MainActor (ScreenInterruptionObserver) -> Void) {
        _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                update(self)
                if self.isAway { self.onInterruption?() }
            }
        }
    }
}
