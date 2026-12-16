import AppKit

/// Makes the test process a regular, active app so a window it shows can become key. The hosted runner's desktop doesn't
/// activate a `swift test` process on its own, which leaves windows non-key with no key view loop. Waits for `NSApp.isActive`
/// and returns whether it held; callers that need key status assert on the window itself. Harmless on a desktop where the
/// process is already active, since it returns as soon as `isActive` is true.
@MainActor
@discardableResult
func activateTestApp(timeout: Duration = .seconds(5)) async -> Bool {
    _ = NSApplication.shared
    if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    NSApp.finishLaunching()
    return await awaitCondition(timeout: timeout) {
        if !NSApp.isActive { NSApp.activate() }
        return NSApp.isActive
    }
}
