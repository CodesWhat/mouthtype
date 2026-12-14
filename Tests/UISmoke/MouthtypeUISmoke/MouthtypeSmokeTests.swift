import AppKit
import XCTest

/// Launches the real Mouthtype bundle (built by scripts/build-app.sh and registered with LaunchServices before the run) and
/// drives it through its accessibility tree. The app is a menu-bar agent (LSUIElement), so it never takes the foreground the
/// way a regular app does, and every wait is generous because a cold runner is slow.
@MainActor
final class MouthtypeSmokeTests: XCTestCase {
    static let bundleID = "com.codeswhat.mouthtype"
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
        app.launchEnvironment["MOUTHTYPE_UI_SMOKE"] = "1"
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
        let url = try XCTUnwrap(URL(string: "mouthtype://open?page=\(page)"))
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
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

    func testLaunchesAndStaysRunning() {
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: Self.launchTimeout) || app.state == .runningBackground, "state \(app.state.rawValue)")
        // Still alive after the launch work (store open, engine start, status item) has had time to finish.
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(app.state == .runningForeground || app.state == .runningBackground, "app exited, state \(app.state.rawValue)")
    }

    func testFirstRunShowsSetupOrTheStatusItem() {
        let deadline = Date().addingTimeInterval(Self.launchTimeout)
        var found = false
        while Date() < deadline, !found {
            found = setupWindow.exists || statusItem.exists
            if !found { Thread.sleep(forTimeInterval: 0.5) }
        }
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
            ("dictionary", "Names, spelled your way."),
            ("transforms", "Say this, get that."),
            ("style", "Your words. Your way."),
        ]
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
