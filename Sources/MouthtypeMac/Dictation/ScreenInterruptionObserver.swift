import AppKit
import Foundation

/// Tells the dictation controller when nobody is at the screen: the Mac is about to sleep, the display slept, or the screen
/// locked. The notification centers are injectable so tests post the notifications themselves.
@MainActor
final class ScreenInterruptionObserver {
    /// Posted on the distributed center when the screen locks. It has no public constant.
    static let screenLocked = Notification.Name("com.apple.screenIsLocked")

    var onInterruption: (@MainActor () -> Void)?

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
    ) {
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observe(name, on: workspaceCenter)
        }
        observe(Self.screenLocked, on: distributedCenter)
    }

    /// The observer lives as long as the app, so the tokens are not kept.
    private func observe(_ name: Notification.Name, on center: NotificationCenter) {
        _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onInterruption?() }
        }
    }
}
