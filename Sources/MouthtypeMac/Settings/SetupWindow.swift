import AppKit
import AVFoundation
import MouthtypeCore
import SwiftUI

@MainActor struct SetupActions {
    var refresh: () -> Void = {}
    var poll: () -> Void = {}
    var microphone: () -> Void = {}
    var accessibility: () -> Void = {}
    var retrySpeech: () -> Void = {}
    var microphoneSettings: () -> Void = {}
    var inputSettings: () -> Void = {}
    var done: () -> Void = {}
}

/// Its own class, so code that looks for the Mouthtype window never picks this one. The traffic lights sit where that
/// window draws them.
final class SetupNSWindow: NSWindow {
    /// AppKit lays the titlebar out again on resize and on key changes, so put the buttons back whenever one moves.
    func observeTrafficLights() {
        for light in SettingsNSWindow.trafficLightCentres {
            guard let button = standardWindowButton(light.button) else { continue }
            button.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(trafficLightMoved), name: NSView.frameDidChangeNotification, object: button)
        }
    }

    @objc private func trafficLightMoved() { placeTrafficLights() }

    func placeTrafficLights() {
        guard !styleMask.contains(.fullScreen) else { return }
        for light in SettingsNSWindow.trafficLightCentres {
            guard let button = standardWindowButton(light.button), let bar = button.superview else { continue }
            let size = button.frame.size
            let y = bar.isFlipped ? light.centre.y - size.height / 2 : bar.bounds.height - light.centre.y - size.height / 2
            let origin = CGPoint(x: light.centre.x - size.width / 2, y: y)
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }
}

/// Setup's window: the main window's size and header strip.
@MainActor final class SetupWindow: NSWindowController, NSWindowDelegate {
    static let contentSize = SettingsTheme.windowSize
    static let minimumSize = SettingsTheme.minimumSize

    let model: SetupModel
    private let refresh: () -> Void
    private let poll: () -> Void
    private let pollInterval: TimeInterval
    private var pollTimer: Timer?
    private let screen: ScreenInterruptionObserver
    var isPolling: Bool { pollTimer != nil }

    init(
        model: SetupModel, actions: SetupActions, pollInterval: TimeInterval = 2,
        screen: ScreenInterruptionObserver = ScreenInterruptionObserver(),
        visibleFrame: NSSize? = NSScreen.main?.visibleFrame.size
    ) {
        self.model = model
        self.pollInterval = pollInterval
        self.screen = screen
        refresh = actions.refresh
        poll = actions.poll
        let fit = SettingsWindowFit(visible: visibleFrame)
        let window = SetupNSWindow(
            contentRect: NSRect(origin: .zero, size: fit.content),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Set Up Mouthtype"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentMinSize = fit.minimum
        window.isReleasedWhenClosed = false
        super.init(window: window)
        var actions = actions
        actions.done = { [weak self] in self?.close() }
        let hosting = NSHostingView(rootView: SetupView(model: model, actions: actions))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setContentSize(fit.content)
        window.placeTrafficLights()
        window.observeTrafficLights()
        window.delegate = self
        window.center()
        screen.onInterruption = { [weak model] in model?.screenChanged(away: true) }
    }

    required init?(coder: NSCoder) { nil }

    /// Shows Setup. A window that was closed starts over, on Welcome or at the first requirement that isn't met.
    func present(welcome: Bool) {
        refresh()
        model.refreshInstructions()
        if window?.isVisible != true, window?.isMiniaturized != true { model.open(welcome: welcome) }
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refresh()
        model.refreshInstructions()
        model.screenChanged(away: screen.isAway)
        model.windowKeyChanged(true)
        startPolling()
    }

    func windowDidResignKey(_ notification: Notification) {
        stopPolling()
        model.windowKeyChanged(false)
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
        model.windowClosed()
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.poll()
                self.model.screenChanged(away: self.screen.isAway)
                self.model.settle()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
