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
    var asked = false
    let active = await awaitCondition(timeout: timeout) {
        if NSApp.isActive { return true }
        NSApp.activate()
        // Another app that won't yield (Finder on the hosted desktop) defeats the cooperative request, so ask System Events to
        // raise this process, once. Only reached when the process isn't active after the first attempt.
        if !asked {
            asked = true
            raiseWithSystemEvents()
        }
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

/// Runs `osascript` to set this process frontmost through System Events. Best effort: any failure leaves the process inactive,
/// which the caller reports.
private func raiseWithSystemEvents() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = [
        "-e",
        "tell application \"System Events\" to set frontmost of (first process whose unix id is \(ProcessInfo.processInfo.processIdentifier)) to true",
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return }
    process.waitUntilExit()
}

@MainActor private enum activationReport { static var done = false }
