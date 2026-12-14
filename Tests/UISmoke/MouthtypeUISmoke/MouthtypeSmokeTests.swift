import AppKit
import XCTest

/// Launches the real Mouthtype bundle (built by scripts/build-app.sh and registered with LaunchServices before the run) and
/// drives it through its accessibility tree. The app is a menu-bar agent (LSUIElement), so it never takes the foreground the
/// way a regular app does, and every wait is generous because a cold runner is slow.
@MainActor
final class MouthtypeSmokeTests: XCTestCase {
    static let bundleID = "com.codeswhat.mouthtype"
    static let smokeVariable = "MOUTHTYPE_UI_SMOKE"
    static let settingsWindowTitle = "Mouthtype Settings"
    static let setupWindowTitle = "Set Up Mouthtype"
    static let launchTimeout: TimeInterval = 60
    static let uiTimeout: TimeInterval = 30

    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: Self.bundleID)
        // MOUTHTYPE_UI_SMOKE=1 points the app's data at a temp folder (see SupportRoot). The app asks for no microphone or
        // Accessibility grant at launch, so there is no system prompt to get past.
        app.launchEnvironment[Self.smokeVariable] = "1"
        // Never restore windows from an earlier run.
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
    }

    override func tearDownWithError() throws {
        if app.state != .notRunning { app.terminate() }
    }

    private var setupWindow: XCUIElement { app.windows[Self.setupWindowTitle] }
    private var settingsWindow: XCUIElement { app.windows[Self.settingsWindowTitle] }
    private var statusItem: XCUIElement { app.menuBars.statusItems.firstMatch }

    /// An element by accessibility identifier, whatever its type: SwiftUI decides whether a row is a button or a group.
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Opens the Mouthtype window on `page` with the app's own `mouthtype://open` link, sent to this exact bundle so a second
    /// registered copy can't take it. `open` needs no automation opt-in. Falls back to the status item's "Open Mouthtype" row.
    private func openMouthtypeWindow(page: String) throws {
        // Opening a link would relaunch an app that already exited, and a relaunch is not the isolated one the test started.
        XCTAssertNotEqual(app.state, .notRunning, "the app exited before the link was sent")
        let url = try XCTUnwrap(URL(string: "mouthtype://open?page=\(page)"))
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            // Belt and braces: even a relaunch keeps the temp data folder.
            configuration.environment = [Self.smokeVariable: "1"]
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
        }
        if settingsWindow.waitForExistence(timeout: Self.uiTimeout) { return }
        XCTAssertTrue(statusItem.waitForExistence(timeout: Self.uiTimeout), "no status item to fall back on")
        statusItem.click()
        let open = app.menuItems["Open Mouthtype"]
        XCTAssertTrue(open.waitForExistence(timeout: Self.uiTimeout), "no Open Mouthtype menu item")
        open.click()
    }

    // MARK: Tests

    private var isRunning: Bool { app.state == .runningForeground || app.state == .runningBackground }

    /// Polls until `condition` holds or `timeout` passes. An LSUIElement app may sit in either running state, so this never
    /// waits on one specific state.
    private func poll(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return condition()
    }

    func testLaunchesAndStaysRunning() {
        // The status item or the Setup window only exists once launch got past UI setup, so this needs no fixed sleep.
        let launched = poll(timeout: Self.launchTimeout) { isRunning && (statusItem.exists || setupWindow.exists) }
        XCTAssertTrue(launched, "launch did not reach the status item or Setup window, state \(app.state.rawValue)")
        XCTAssertTrue(isRunning, "app exited, state \(app.state.rawValue)")
    }

    func testFirstRunShowsSetupOrTheStatusItem() {
        let found = poll(timeout: Self.launchTimeout) { setupWindow.exists || statusItem.exists }
        XCTAssertTrue(found, "neither the Set Up Mouthtype window nor the status item appeared")
    }

    func testSettingsOpensAndPagesSwitch() throws {
        XCTAssertTrue(
            statusItem.waitForExistence(timeout: Self.launchTimeout) || setupWindow.waitForExistence(timeout: Self.launchTimeout),
            "the app never finished launching")
        try openMouthtypeWindow(page: "home")
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: Self.uiTimeout), "the Mouthtype window did not open")

        // The sidebar pages and the heading each one shows (SettingsPage.headline).
        let pages: [(id: String, heading: String)] = [
            ("home", "Your recent takes."),
            ("stats", "Your numbers."),
            ("dictionary", "Your names, spelled right."),
            ("transforms", "Say this, get that."),
            ("style", "Your words. Your way."),
        ]
        // Reversed so the first click leaves Home and every later click really changes the page.
        var shown = 0
        for page in pages.reversed() {
            let row = element("settings-page-" + page.id)
            XCTAssertTrue(row.waitForExistence(timeout: Self.uiTimeout), "no sidebar row for \(page.id)")
            row.click()
            XCTAssertTrue(app.staticTexts[page.heading].waitForExistence(timeout: Self.uiTimeout), "\(page.id) did not show \"\(page.heading)\"")
            shown += 1
        }
        XCTAssertGreaterThanOrEqual(shown, 3)
    }
}
