import AppKit

/// Makes the test process a regular, active app so a window it shows can become key. The hosted runner's desktop doesn't
/// activate a `swift test` process on its own, which leaves windows non-key with no key view loop. Waits for `NSApp.isActive`
/// and returns whether it held; callers that need key status assert on the window itself. Harmless on a desktop where the
/// process is already active, since it returns as soon as `isActive` is true.
///
/// macOS 14 made `NSApp.activate()` cooperative, so a process that nobody yields to stays inactive. The legacy
/// ignore-other-apps request is still tried each pass as a fallback, and the first call prints what the session looked like
/// so a run that still can't activate says why.
@MainActor
@discardableResult
func activateTestApp(timeout: Duration = .seconds(5)) async -> Bool {
    _ = NSApplication.shared
    let policySet = NSApp.activationPolicy() == .regular || NSApp.setActivationPolicy(.regular)
    NSApp.finishLaunching()
    let active = await awaitCondition(timeout: timeout) {
        if NSApp.isActive { return true }
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.perform(NSSelectorFromString("activateIgnoringOtherApps:"), with: true as NSNumber)
        return NSApp.isActive
    }
    if !active, !activationReport.done {
        activationReport.done = true
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        FileHandle.standardError.write(
            Data("activateTestApp: not active; policySet=\(policySet) policy=\(NSApp.activationPolicy().rawValue) frontmost=\(front) windows=\(NSApp.windows.count)\n".utf8))
    }
    return active
}

@MainActor private enum activationReport { static var done = false }
