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
    static let dictationTimeout: TimeInterval = 60
    /// Set on the status item once launch has fully finished (history open, menu and URL handling up). Smoke runs only.
    static let readyIdentifier = "mouthtype-ready"
    /// What the app's fake engine returns for every take under MOUTHTYPE_UI_SMOKE=1.
    static let smokeTranscript = "Mouthtype smoke test take."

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

    /// Sends `url` to this exact bundle with the smoke environment, so a second registered copy can't take it and even a
    /// relaunch keeps the temp data folder. Opening a link would relaunch an app that already exited, and a relaunch is not
    /// the isolated one the test started, so an exited app fails here instead.
    private func send(_ url: URL) {
        XCTAssertNotEqual(app.state, .notRunning, "the app exited before the link was sent")
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else {
            XCTFail("LaunchServices does not know \(Self.bundleID)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.environment = [Self.smokeVariable: "1"]
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
    }

    /// Opens the Mouthtype window on `page` with the app's own `mouthtype://open` link, sent to this exact bundle so a second
    /// registered copy can't take it. `open` needs no automation opt-in. Falls back to the status item's "Open Mouthtype" row.
    private func openMouthtypeWindow(page: String) throws {
        send(try XCTUnwrap(URL(string: "mouthtype://open?page=\(page)")))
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

    /// Waits for the marker the app sets once launch has fully finished. The status item is created before the history store
    /// opens, so its mere existence says nothing about whether a link would be handled or queued.
    private func waitForReady(file: StaticString = #filePath, line: UInt = #line) {
        let ready = poll(timeout: Self.launchTimeout) { isRunning && element(Self.readyIdentifier).exists }
        XCTAssertTrue(ready, "launch never reached the ready marker, state \(app.state.rawValue)", file: file, line: line)
    }

    func testLaunchesAndStaysRunning() {
        // The ready marker only exists once the history store is open and finishLaunch ran, so this needs no fixed sleep.
        waitForReady()
        XCTAssertTrue(statusItem.exists || setupWindow.exists, "ready, but neither the status item nor the Setup window is there")
        XCTAssertTrue(isRunning, "app exited, state \(app.state.rawValue)")
    }

    func testFirstRunShowsSetupOrTheStatusItem() {
        let found = poll(timeout: Self.launchTimeout) { setupWindow.exists || statusItem.exists }
        XCTAssertTrue(found, "neither the Set Up Mouthtype window nor the status item appeared")
    }

    func testSettingsOpensAndPagesSwitch() throws {
        waitForReady()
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

    // MARK: Dictation

    /// Any element, of any type, whose label or value contains `text`. The Copy card draws its transcript differently per skin
    /// (a text view on Classic, a labelled proxy on Hi-Fi), so this matches on content, not on one element type.
    private func element(containing text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
    }

    /// One dictation end to end with the app's fake engine and capture (no microphone, no model). The runner has no Accessibility
    /// grant, so the paste can't land and the take waits on the Copy card. With a grant the paste may succeed instead; the test
    /// then finds the take in History. Which path happened is printed and asserted.
    func testFakeDictationLandsOnTheCopyCard() throws {
        waitForReady()
        // A sentinel on the clipboard, so a Copy that works is told apart from text a failed paste left behind.
        let pasteboard = NSPasteboard.general
        let sentinel = "mouthtype-ui-smoke-sentinel-\(UUID().uuidString)"
        pasteboard.clearContents()
        pasteboard.setString(sentinel, forType: .string)

        send(try XCTUnwrap(URL(string: "mouthtype://smoke/dictate")))

        let card = element(containing: Self.smokeTranscript)
        if card.waitForExistence(timeout: Self.dictationTimeout) {
            // A card can carry the text but no Copy button, so the button is checked on its own.
            let copy = app.buttons["Copy"].firstMatch
            XCTAssertTrue(copy.waitForExistence(timeout: Self.uiTimeout), "the card showed the take but offered no Copy button")
            copy.click()
            let copied = poll(timeout: Self.uiTimeout) { pasteboard.string(forType: .string)?.contains(Self.smokeTranscript) == true }
            XCTAssertTrue(copied, "Copy did not put the take on the clipboard, it holds \(pasteboard.string(forType: .string) ?? "nothing")")
            print("UI smoke path: Copy card (the paste did not land, the take was copied from the card)")
            return
        }

        // No card: delivery may have succeeded (Accessibility granted). The take is then in History on the Home page.
        try openMouthtypeWindow(page: "home")
        let inHistory = app.staticTexts[Self.smokeTranscript].waitForExistence(timeout: Self.uiTimeout) || element(containing: Self.smokeTranscript).exists
        XCTAssertTrue(inHistory, "no Copy card and no History row showed \"\(Self.smokeTranscript)\" within \(Int(Self.dictationTimeout)) s")
        print("UI smoke path: delivered (no Copy card, the take is in History)")
    }
}
