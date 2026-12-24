import AppKit

/// Calls `release` when nobody is at the Mac: it sleeps, the screen locks or sleeps, or the user session goes inactive. Also
/// on wake, for a unit a take left running as the Mac went to sleep.
@MainActor
final class MicReadyInterruptions {
    /// Lock and sleep, as dictation hears them. Its one handler belongs to dictation, so this is its own instance.
    private let screen: ScreenInterruptionObserver

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        release: @escaping @MainActor () -> Void
    ) {
        screen = ScreenInterruptionObserver(workspaceCenter: workspaceCenter, distributedCenter: distributedCenter)
        screen.onInterruption = release
        // Kept for the app's life, like the observer's own.
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.didWakeNotification] {
            _ = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { release() } }
        }
    }
}
