import AppKit
import SwiftUI

@MainActor final class SettingsWindow: NSWindowController, NSWindowDelegate {
    let model: SettingsModel
    private let refreshDiagnostics: () -> Void
    private(set) var actions: SettingsActions
    private let reduceTransparency: () -> Bool
    private let fullKeyboardAccess: @MainActor () -> Bool
    private let favicons: SiteFaviconStore
    private let notifications: NotificationCenter
    private let visibleFrame: @MainActor (NSWindow?) -> NSRect?
    private let isDragging: @MainActor () -> Bool
    private let screenFrames: @MainActor () -> [NSRect]
    private nonisolated(unsafe) var transparencyObserver: NSObjectProtocol?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private let screenNotifications: NotificationCenter
    /// The visible frame the window was last fitted to. The size is the user's until that changes.
    private var fittedVisible: NSRect?
    private var pendingFit: Task<Void, Never>?
    /// Whether the focus AppKit hands out as an opened window first becomes key has been cleared.
    private var focusClearedOnKey = true
    private var presentedThisTurn = false
    var isObservingTransparency: Bool { transparencyObserver != nil }

    init(
        model: SettingsModel, actions: SettingsActions = SettingsActions(),
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        fullKeyboardAccess: @escaping @MainActor () -> Bool = SettingsView.systemFullKeyboardAccess,
        notifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        favicons: SiteFaviconStore = .shared,
        visibleFrame: @escaping @MainActor (NSWindow?) -> NSRect? = { ($0?.screen ?? NSScreen.main)?.visibleFrame },
        screenNotifications: NotificationCenter = .default,
        isDragging: @escaping @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 },
        screenFrames: @escaping @MainActor () -> [NSRect] = { NSScreen.screens.map(\.frame) }
    ) {
        self.model = model
        self.fullKeyboardAccess = fullKeyboardAccess
        self.favicons = favicons
        self.actions = actions
        self.reduceTransparency = reduceTransparency
        self.notifications = notifications
        self.visibleFrame = visibleFrame
        self.screenNotifications = screenNotifications
        self.isDragging = isDragging
        self.screenFrames = screenFrames
        refreshDiagnostics = actions.refreshDiagnostics
        let fit = SettingsWindowFit(visible: visibleFrame(nil)?.size)
        let window = SettingsNSWindow(
            contentRect: NSRect(origin: .zero, size: fit.content),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Mouthtype Settings"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = fit.minimum
        window.isReleasedWhenClosed = false
        window.model = model
        super.init(window: window)
        applyContent()
        window.setContentSize(fit.content)
        window.placeTrafficLights()
        window.observeTrafficLights()
        window.delegate = self
        window.center()
        // A new resolution or Dock position changes the visible frame without the window changing screen.
        screenObserver = screenNotifications.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.fitToScreen() } }
    }

    required init?(coder: NSCoder) { nil }

    /// Keeps the window no larger than its screen, and the resize limit reachable on it, when it is first shown and when its
    /// screen or that screen's visible frame changes. A window the user stretched past one screen is left alone otherwise.
    func fitToScreen() {
        guard let window, !window.styleMask.contains(.fullScreen), let visible = visibleFrame(window), visible != fittedVisible else { return }
        // Resizing under a drag would pull the window from the pointer, so wait for the button to come up.
        if isDragging() {
            fitAfterDrag()
            return
        }
        fittedVisible = visible
        window.contentMinSize = SettingsWindowFit(visible: visible.size).minimum
        // A window the user stretched across displays stays that way, whichever of them AppKit calls its own.
        guard screenFrames().filter({ $0.intersects(window.frame) }).count <= 1,
            window.frame.width > visible.width || window.frame.height > visible.height
        else { return }
        window.setFrame(SettingsWindowFit.frame(window.frame, within: visible), display: true)
    }

    private func fitAfterDrag() {
        guard pendingFit == nil else { return }
        pendingFit = Task { @MainActor [weak self] in
            // Ends when the button comes up, when the window goes, or after a minute.
            for _ in 0..<600 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self else { return }
                if !self.isDragging() { break }
            }
            guard let self else { return }
            self.pendingFit = nil
            if !self.isDragging() { self.fitToScreen() }
        }
    }

    func windowDidResize(_ notification: Notification) { (window as? SettingsNSWindow)?.placeTrafficLights() }
    func windowDidResignKey(_ notification: Notification) { (window as? SettingsNSWindow)?.placeTrafficLights() }
    func windowDidChangeScreen(_ notification: Notification) { fitToScreen() }
    func windowDidExitFullScreen(_ notification: Notification) {
        (window as? SettingsNSWindow)?.placeTrafficLights()
        fitToScreen()
    }

    deinit {
        if let transparencyObserver { notifications.removeObserver(transparencyObserver) }
        if let screenObserver { screenNotifications.removeObserver(screenObserver) }
    }

    /// Installs the glass or solid sidebar to match Reduce Transparency. Called at init and again whenever the setting changes.
    private func applyContent() {
        guard let window else { return }
        let solid = reduceTransparency()
        let hosting = NSHostingView(rootView: SettingsView(model: model, actions: actions, solid: solid, fullKeyboardAccess: fullKeyboardAccess, favicons: favicons))
        hosting.sizingOptions = []
        if solid {
            window.backgroundColor = .windowBackgroundColor
            window.contentView = hosting
        } else {
            window.backgroundColor = .clear
            let glass = NSGlassEffectView()
            glass.contentView = hosting
            window.contentView = glass
        }
    }

    private func startObservingTransparency() {
        guard transparencyObserver == nil else { return }
        transparencyObserver = notifications.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                let size = window.contentView?.frame.size
                self.applyContent()
                if let size { window.setContentSize(size) }
            }
        }
    }

    func present(page: SettingsPage? = nil) {
        present(destination: page.map { .page($0) })
    }

    /// Shows the window and goes to `destination`. A page goes through `select`, so an unsaved draft still asks first.
    func present(destination: SettingsDestination?) {
        // The Transcribe window opens by itself; the Mouthtype window isn't brought up behind it.
        if destination == .transcribeFile { model.open(.transcribeFile); return }
        startObservingTransparency()
        if let destination { model.open(destination) }
        refreshDiagnostics()
        model.refresh()
        reloadHome()
        // The window becoming key a moment later would repeat all three; skip it within this run-loop turn.
        presentedThisTurn = true
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.presentedThisTurn = false } }
        fitToScreen()
        // Opening or reopening shows nothing focused, the toggle included: AppKit hands it focus as the window's first control.
        let opening = window?.isVisible != true
        if opening { focusClearedOnKey = false }
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        // A link or menu open shows no ring, like the cold path. AppKit restores the old sidebar row as first responder when the window
        // becomes key and SettingsView's page-change handler can move it, so clear it now and once more after both have run.
        clearSidebarFocus(includingToggle: opening)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.clearSidebarFocus(includingToggle: opening)
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.clearSidebarFocus(includingToggle: opening) } }
            }
        }
    }

    /// Drops first responder when a sidebar row or the sidebar list holds it, which is what draws the ring. Focus in a text field or
    /// page control is left alone, and so is the sidebar toggle unless the window is only now opening. The next Tab or arrow key
    /// starts keyboard navigation again.
    func clearSidebarFocus(includingToggle: Bool = false) {
        guard let window, let responder = window.firstResponder as? NSView, !(responder is NSText) else { return }
        if includingToggle, responder is SidebarToggleButton {
            _ = window.makeFirstResponder(nil)
            return
        }
        guard responder.convert(responder.bounds, to: nil).minX < SettingsView.sidebarEdge(in: window), responder !== window.contentView,
            !(responder is SidebarToggleButton)
        else { return }
        _ = window.makeFirstResponder(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        (window as? SettingsNSWindow)?.placeTrafficLights()
        // Opened in the background, the window first becomes key long after `present`, and AppKit may hand out focus then.
        if !focusClearedOnKey {
            focusClearedOnKey = true
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.clearSidebarFocus(includingToggle: true) } }
        }
        startObservingTransparency()
        guard !presentedThisTurn else { return }
        refreshDiagnostics()
        model.refresh()
        reloadHome()
    }

    /// The Home log and the stats are watched only while the window is open on their pages.
    func windowWillClose(_ notification: Notification) {
        model.home.deactivate()
        model.stats.deactivate()
        model.deactivateWords()
        if let testTake = model.microphone.testTake { Task { await testTake.cancel(owner: .settings) } }
    }

    /// The window a new sheet or panel should attach to: the Mouthtype window, or the Settings sheet when one is up,
    /// so nested editors open on top of it rather than queueing behind it.
    var topmostWindow: NSWindow? {
        var top = window
        while let sheet = top?.attachedSheet { top = sheet }
        return top
    }

    /// Closing with an unsaved spelling or phrase draft asks first, as the separate editor windows did.
    func windowShouldClose(_ sender: NSWindow) -> Bool { model.resolveDraft(.closing) }

    /// Quit never reaches windowShouldClose, so the app asks here. With an unsaved draft the window comes forward first; Keep Editing
    /// on instructions then opens Style on their row.
    /// Saying yes doesn't discard the draft: the quit may still be delayed or cancelled while the recording is preserved, so
    /// `discardDraftForQuit` runs once the quit is certain.
    func resolveDraftForQuit() -> Bool {
        guard model.unsavedDraft != nil else { return true }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        return model.resolveDraft(.quitting, discard: false)
    }

    /// Drops the draft the user agreed to discard, so the closing windows don't ask again.
    func discardDraftForQuit() { model.discardUnsavedDraft() }

    private func reloadHome() {
        let home = model.home
        if model.page == .home {
            home.activate()
            home.startReload()
        } else {
            home.deactivate()
        }
        model.stats.follow(model.page)
        model.syncWords()
    }
}

/// The Settings window. The app runs without a main menu, so nothing supplies Cmd-W; handle it here.
final class SettingsNSWindow: NSWindow {
    weak var model: SettingsModel?
    /// Moves the window with the pointer. A test reads it instead of starting a real drag.
    var dragHeader: (NSWindow, NSEvent) -> Void = { $0.performDrag(with: $1) }

    /// A window with a sheet attached drops clicks on its content, the header's drag strip included, so the drag starts here.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, attachedSheet != nil,
            contentView?.superview?.hitTest(event.locationInWindow) is WindowDragView
        {
            dragHeader(self, event)
            return
        }
        super.sendEvent(event)
    }

    /// Traffic light centres from the window's top left, as drawn.
    static let trafficLightCentres: [(button: NSWindow.ButtonType, centre: CGPoint)] = [
        (.closeButton, CGPoint(x: 26, y: 23)), (.miniaturizeButton, CGPoint(x: 46, y: 23)), (.zoomButton, CGPoint(x: 66, y: 23)),
    ]

    /// AppKit lays the titlebar out again on resize and on key changes, so put the buttons back whenever one moves.
    func observeTrafficLights() {
        for light in Self.trafficLightCentres {
            guard let button = standardWindowButton(light.button) else { continue }
            button.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(trafficLightMoved), name: NSView.frameDidChangeNotification, object: button)
        }
    }

    @objc private func trafficLightMoved() { placeTrafficLights() }

    func placeTrafficLights() {
        guard !styleMask.contains(.fullScreen) else { return }
        for light in Self.trafficLightCentres {
            guard let button = standardWindowButton(light.button), let bar = button.superview else { continue }
            let size = button.frame.size
            let y = bar.isFlipped ? light.centre.y - size.height / 2 : bar.bounds.height - light.centre.y - size.height / 2
            let origin = CGPoint(x: light.centre.x - size.width / 2, y: y)
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }

    /// The sidebar toggle button, a button, key command and View menu item all end here.
    @objc func toggleMouthtypeSidebar(_ sender: Any?) {
        guard let model, attachedSheet == nil else { return }
        let hiding = !model.sidebarHidden
        let moveFocus = hiding && sidebarHoldsFocus
        model.setSidebarHidden(hiding)
        guard moveFocus else { return }
        focusSidebarToggle()
        // Removing the sidebar can drop first responder a turn later.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.model?.sidebarHidden == true, self.firstResponder === self else { return }
                self.focusSidebarToggle()
            }
        }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(toggleMouthtypeSidebar(_:)) else { return super.validateMenuItem(menuItem) }
        menuItem.title = SidebarToggle.label(hidden: model?.sidebarHidden == true)
        return attachedSheet == nil
    }

    private var sidebarHoldsFocus: Bool {
        guard let view = firstResponder as? NSView, !(view is NSText), view !== contentView, let content = contentView else { return false }
        let frame = view.convert(view.bounds, to: nil)
        return frame.minX < SettingsTheme.sidebarWidth && frame.maxY <= content.frame.height - SettingsTheme.headerHeight + 1
    }

    var sidebarToggle: SidebarToggleButton? {
        func find(_ view: NSView) -> SidebarToggleButton? {
            (view as? SidebarToggleButton) ?? view.subviews.lazy.compactMap(find).first
        }
        return contentView.flatMap(find)
    }

    private func focusSidebarToggle() {
        if let sidebarToggle { _ = makeFirstResponder(sidebarToggle) }
    }

    /// The Mouthtype settings window, whichever window happens to be key. Sheets that belong to a page attach here.
    @MainActor static var existing: SettingsNSWindow? {
        let all = NSApp.windows.compactMap { $0 as? SettingsNSWindow }
        return all.first { $0.isVisible } ?? all.first
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown, flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        if event.type == .keyDown, flags == [.command, .control], event.charactersIgnoringModifiers?.lowercased() == "s" {
            toggleMouthtypeSidebar(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Shift-Tab. SwiftUI links the hosted controls forward only, so AppKit's own backward walk skips from a page control to the
    /// end of the window. Step back through the forward Tab order instead, which is the order Tab already follows.
    override func selectKeyView(preceding view: NSView) {
        guard let previous = SettingsKeyLoop.previous(of: view, in: contentView) else { return super.selectKeyView(preceding: view) }
        focusByKeyboard(previous)
    }

    /// True while a Tab, Shift-Tab or key view step is moving focus, so mouse clicks don't jump the page.
    private var isMovingFocusByKeyboard = false

    override func selectNextKeyView(_ sender: Any?) { keyboardStep { super.selectNextKeyView(sender) } }
    override func selectPreviousKeyView(_ sender: Any?) { keyboardStep { super.selectPreviousKeyView(sender) } }
    override func selectKeyView(following view: NSView) { keyboardStep { super.selectKeyView(following: view) } }

    private func keyboardStep(_ body: () -> Void) {
        let was = isMovingFocusByKeyboard
        isMovingFocusByKeyboard = true
        defer { isMovingFocusByKeyboard = was }
        body()
    }

    /// Moves focus the way Tab does, which also scrolls the page to the new control.
    @discardableResult func focusByKeyboard(_ view: NSView) -> Bool {
        var moved = false
        keyboardStep { moved = makeFirstResponder(view) }
        return moved
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let moved = super.makeFirstResponder(responder)
        if moved, isMovingFocusByKeyboard, let responder { scrollFocusIntoView(responder) }
        return moved
    }

    /// Scrolls the page so the focused control is on screen with a small margin. The sidebar rows always fit, so they're left alone.
    private func scrollFocusIntoView(_ responder: NSResponder) {
        var target = responder as? NSView
        if let editor = responder as? NSText, editor.isFieldEditor, let owner = editor.delegate as? NSView { target = owner }
        guard let view = target, view.enclosingScrollView != nil,
            view.convert(view.bounds, to: nil).minX >= SettingsView.sidebarEdge(in: self)
        else { return }
        view.scrollToVisible(view.bounds.insetBy(dx: 0, dy: -12))
    }
}

/// The Settings window's Tab order, walked forward from the content view.
@MainActor enum SettingsKeyLoop {
    static func order(in root: NSView?) -> [NSView] {
        guard let root else { return [] }
        var views: [NSView] = []
        var current = root.nextValidKeyView
        while let view = current, view !== root, !views.contains(where: { $0 === view }) {
            views.append(view)
            current = view.nextValidKeyView
        }
        return views
    }

    /// The control before `view` in Tab order, wrapping from the first to the last. Nil when `view` is not in the loop.
    static func previous(of view: NSView, in root: NSView?) -> NSView? {
        let order = order(in: root)
        guard let index = order.firstIndex(where: { $0 === view }), !order.isEmpty else { return nil }
        return order[(index - 1 + order.count) % order.count]
    }
}

@MainActor struct SettingsActions {
    var openSetup: () -> Void = {}
    var changeShortcut: () -> Void = {}
    var cleaner: (any CleanupModelManaging)?
    var diagnostics: SettingsDiagnostics?
    var retrySpeech: () -> Void = {}
    var refreshDiagnostics: () -> Void = {}
    var toggleRemap: () -> Void = {}
    var openMicSettings: () -> Void = {}
    var openAccessibilitySettings: () -> Void = {}
    var openKeyboardSettings: () -> Void = {}
    var editDictionary: () -> Void = {}
    var editPhrasesFile: () -> Void = {}
    var chooseFont: () -> Void = {}
    var updater: AppUpdater?
    /// Nil in a build without the iCloud entitlement.
    var sync: SyncSettings?

}
