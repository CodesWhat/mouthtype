import AppKit
import XCTest

/// Launches the real Mouthtype bundle (built by scripts/build-app.sh and registered with LaunchServices before the run) and
/// drives it through its accessibility tree. The app is a menu-bar agent (LSUIElement), so it never takes the foreground the
/// way a regular app does, and every wait is generous because a cold runner is slow.
@MainActor
final class MouthtypeSmokeTests: XCTestCase {
    static let bundleID = "com.codeswhat.mouthtype"
    static let smokeVariable = "MOUTHTYPE_UI_SMOKE"
    /// The second opt-in: deliver into the frontmost app for real instead of always landing on the Copy card.
    static let insertVariable = "MOUTHTYPE_UI_SMOKE_INSERT"
    static let textEditBundleID = "com.apple.TextEdit"
    /// Set by the workflow (as TEST_RUNNER_UI_SMOKE_AX_GRANTED) when its TCC step granted and verified Accessibility for the
    /// bundle. Absent on a plain local run, where the insertion test skips instead of failing for want of a grant.
    static let accessibilityGrantedVariable = "UI_SMOKE_AX_GRANTED"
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
    }

    /// Launches Mouthtype for the test. MOUTHTYPE_UI_SMOKE=1 points the app's data at a temp folder (see SupportRoot). The app asks
    /// for no microphone or Accessibility grant at launch, so there is no system prompt to get past. `insertion` adds
    /// MOUTHTYPE_UI_SMOKE_INSERT=1, which makes delivery read the real focus and paste into the frontmost app.
    private func launchMouthtype(insertion: Bool = false) {
        app.launchEnvironment[Self.smokeVariable] = "1"
        if insertion { app.launchEnvironment[Self.insertVariable] = "1" }
        // Never restore windows from an earlier run.
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        launchedApp = true
        insertionLaunch = insertion
    }

    /// Whether this test launched the app, so teardown terminates that instance and nothing else.
    private var launchedApp = false

    /// Whether the app was launched with the insert flag, so a link sent to it carries the same environment.
    private var insertionLaunch = false

    override func tearDownWithError() throws {
        // Only the instance this test launched. A test that skipped before launching must not touch a Mouthtype that was
        // already running on the machine, which `app.state` would still report by bundle ID.
        if launchedApp, app.state != .notRunning { app.terminate() }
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
        if insertionLaunch { configuration.environment[Self.insertVariable] = "1" }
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
        launchMouthtype()
        // The ready marker only exists once the history store is open and finishLaunch ran, so this needs no fixed sleep.
        waitForReady()
        XCTAssertTrue(statusItem.exists || setupWindow.exists, "ready, but neither the status item nor the Setup window is there")
        XCTAssertTrue(isRunning, "app exited, state \(app.state.rawValue)")
    }

    func testFirstRunShowsSetupOrTheStatusItem() {
        launchMouthtype()
        let found = poll(timeout: Self.launchTimeout) { setupWindow.exists || statusItem.exists }
        XCTAssertTrue(found, "neither the Set Up Mouthtype window nor the status item appeared")
    }

    func testSettingsOpensAndPagesSwitch() throws {
        launchMouthtype()
        waitForReady()
        try openMouthtypeWindow(page: "home")
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: Self.uiTimeout), "the Mouthtype window did not open")

        // The sidebar pages and what each one shows: a heading (SettingsPage.headline), or the heading's identifier where the
        // heading is the user's shortcut (Home) or a word the sidebar also says.
        let pages: [(id: String, heading: String?, identifier: String?)] = [
            ("home", nil, "home-title"),
            ("stats", nil, "stats-title"),
            ("dictionary", nil, "dictionary-title"),
            ("transforms", nil, "transforms-title"),
            ("style", nil, "style-title"),
            ("appearance", nil, "appearance-title"),
        ]
        // Reversed so the first click leaves Home and every later click really changes the page.
        var shown = 0
        for page in pages.reversed() {
            let row = element("settings-page-" + page.id)
            XCTAssertTrue(row.waitForExistence(timeout: Self.uiTimeout), "no sidebar row for \(page.id)")
            row.click()
            let title = page.identifier.map { element($0) } ?? app.staticTexts[page.heading ?? ""]
            XCTAssertTrue(title.waitForExistence(timeout: Self.uiTimeout), "\(page.id) did not show its heading")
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

    /// One dictation end to end with the app's fake engine and capture (no microphone, no model). A smoke run reports no paste target, so
    /// the take goes to the "Nothing to paste into" card. The test fails if that card never shows the text.
    func testFakeDictationLandsOnTheCopyCard() throws {
        launchMouthtype()
        waitForReady()
        send(try XCTUnwrap(URL(string: "mouthtype://smoke/dictate")))

        XCTAssertTrue(
            element(containing: Self.smokeTranscript).waitForExistence(timeout: Self.dictationTimeout),
            "no Copy card showed \"\(Self.smokeTranscript)\" within \(Int(Self.dictationTimeout)) s")
        // The header pins the clipboard-only card, so a screen-away or paste-failed card with the same text can't pass.
        XCTAssertTrue(
            element(containing: "Nothing to paste into").waitForExistence(timeout: Self.uiTimeout),
            "the card showed the take but not the \"Nothing to paste into\" header")
        let copy = app.buttons["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: Self.uiTimeout), "the card showed the take but offered no Copy button")

        // Delivery may already have put the text on the clipboard, so a sentinel goes on right before the click. Only a Copy
        // that works can then bring the transcript back.
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("ui-smoke-sentinel", forType: .string)
        copy.click()
        let copied = poll(timeout: 5) { pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) == Self.smokeTranscript }
        XCTAssertTrue(copied, "Copy did not put the take on the clipboard, it holds \(pasteboard.string(forType: .string) ?? "nothing")")
        print("UI smoke path: Copy card, copied to the clipboard")
    }

    // MARK: Real insertion

    private var textEdit: XCUIApplication!

    /// Whether `bundleID` is the frontmost application, by the workspace's own answer and not the test's belief.
    private func isFrontmost(_ bundleID: String) -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    /// Opens a blank TextEdit document of its own, brings it to the front and puts the caret in it. Returns its text area.
    /// Only a throwaway Untitled document is ever used, and nothing is typed until TextEdit is confirmed frontmost.
    private func openThrowawayDocument() throws -> XCUIElement {
        let editor = XCUIApplication(bundleIdentifier: Self.textEditBundleID)
        textEdit = editor
        // Open a blank document at launch, not the Open panel, and never bring back an earlier session's windows.
        editor.launchArguments += [
            "-NSShowAppCentricOpenPanelInsteadOfUntitledFile", "NO", "-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO",
        ]
        editor.launch()
        addTeardownBlock { [editor] in if editor.state != .notRunning { editor.terminate() } }

        editor.activate()
        let front = poll(timeout: Self.uiTimeout) { isFrontmost(Self.textEditBundleID) }
        XCTAssertTrue(front, "TextEdit never became the frontmost app, \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none") is")

        // A new document is normally open already. When it isn't, Cmd-N makes one, and only now that TextEdit is in front.
        if !editor.windows.firstMatch.waitForExistence(timeout: 10) {
            XCTAssertTrue(isFrontmost(Self.textEditBundleID), "TextEdit lost the front before a new document was made")
            editor.typeKey("n", modifierFlags: .command)
        }
        let window = editor.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: Self.uiTimeout), "TextEdit opened no document window")
        let text = editor.textViews.firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: Self.uiTimeout), "the TextEdit document has no text area")
        XCTAssertEqual(text.value as? String ?? "", "", "the TextEdit document was not blank, so it is not a throwaway")

        // The caret has to be in the text area, in front, before the take starts.
        text.click()
        let focused = editor.textViews.matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        let ready = poll(timeout: Self.uiTimeout) { isFrontmost(Self.textEditBundleID) && focused.exists }
        XCTAssertTrue(ready, "the TextEdit text area did not take focus, front is \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
        return text
    }

    func testDictationWithoutAccessibilityCopiesInsteadOfPasting() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UI_SMOKE_BEFORE_GRANT"] == "1", "Runs before the CI Accessibility grant")
        launchMouthtype(insertion: true)
        waitForReady()
        let text = try openThrowawayDocument()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("before-dictation", forType: .string))
        XCTAssertTrue(isFrontmost(Self.textEditBundleID))
        send(try XCTUnwrap(URL(string: "mouthtype://smoke/dictate")))

        XCTAssertTrue(element(containing: "Copied. Press").waitForExistence(timeout: Self.dictationTimeout))
        XCTAssertEqual(pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), Self.smokeTranscript)
        XCTAssertEqual(text.value as? String, "", "No text should be inserted without Accessibility")
    }

    /// One dictation end to end with the app's fake engine and capture, but real focus reading and real insertion: the take must
    /// land in a TextEdit document. Needs Accessibility for Mouthtype, which the workflow grants through TCC (see the README); a
    /// run without that grant skips here, because without it the take can only go to the Copy card.
    func testFakeDictationIsInsertedIntoATextWindow() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment[Self.accessibilityGrantedVariable] == "1",
            "Mouthtype has no Accessibility grant here (the workflow's TCC step did not run or did not verify), so a take cannot be pasted")

        launchMouthtype(insertion: true)
        waitForReady()
        // TextEdit comes up after Mouthtype, so it is the frontmost app and has the focus the take is read from.
        let text = try openThrowawayDocument()

        XCTAssertTrue(isFrontmost(Self.textEditBundleID), "TextEdit lost the front before the take")
        send(try XCTUnwrap(URL(string: "mouthtype://smoke/dictate")))

        let landed = poll(timeout: Self.dictationTimeout) { (text.value as? String ?? "").contains(Self.smokeTranscript) }
        if !landed {
            let card = element(containing: "Nothing to paste into").exists
            let untrusted = element(containing: "Copied. Press Command V to paste").exists
            XCTFail(
                "the take never reached TextEdit within \(Int(Self.dictationTimeout)) s. The document holds \"\(text.value as? String ?? "")\"."
                    + (card
                        ? " Mouthtype showed the \"Nothing to paste into\" card, so it found no paste target: focus was not in the TextEdit text area when the take was delivered."
                        : "")
                    + (untrusted
                        ? " Mouthtype showed the \"Copied. Press ⌘V to paste\" card, so it has no Accessibility grant here."
                        : ""))
            return
        }
        XCTAssertTrue((text.value as? String ?? "").contains(Self.smokeTranscript))
        print("UI smoke path: inserted into a TextEdit document")
    }
}
