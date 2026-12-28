import Foundation

/// The app's own actions, the same ones the menu and hotkeys use. The router holds no behavior of its own.
struct AutomationActions {
    var startDictation: @MainActor () -> Void
    var stopDictation: @MainActor () -> Void
    var toggleDictation: @MainActor () -> Void
    var cancelDictation: @MainActor () -> Void
    var copyLast: @MainActor () -> Void
    var pasteLast: @MainActor () -> Void
    var open: @MainActor (AutomationPage) -> Void
}

enum AutomationOutcome: Equatable {
    case performed(AutomationCommand)
    case rejected(AutomationParseError)
    case disabled(AutomationCommand)
    /// A start, toggle, Copy Last or Paste Last link opened from an identified web browser.
    case refusedFromBrowser(AutomationCommand)
}

@MainActor
struct AutomationRouter {
    /// Opt-in for everything that records, inserts or copies. A web page can open a `mouthtype://` link, so the default is off.
    nonisolated static let enabledKey = "automationEnabled"

    /// The switch as the commands that run outside the app read it, fresh on every request.
    nonisolated static func enabledOutsideApp() -> Bool {
        let domain = (Bundle.main.bundleIdentifier ?? "com.codeswhat.mouthtype") as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesGetAppBooleanValue(enabledKey as CFString, domain, nil)
    }

    let actions: AutomationActions
    let isEnabled: @MainActor () -> Bool
    let isBrowser: @MainActor (AutomationSender) -> Bool

    init(
        actions: AutomationActions, defaults: UserDefaults = .standard,
        isBrowser: @escaping @MainActor (AutomationSender) -> Bool = { BrowserDetector.system.isBrowser($0) }
    ) {
        self.actions = actions
        self.isEnabled = { defaults.bool(forKey: AutomationRouter.enabledKey) }
        self.isBrowser = isBrowser
    }

    init(
        actions: AutomationActions, isEnabled: @escaping @MainActor () -> Bool,
        isBrowser: @escaping @MainActor (AutomationSender) -> Bool = { BrowserDetector.system.isBrowser($0) }
    ) {
        self.actions = actions
        self.isEnabled = isEnabled
        self.isBrowser = isBrowser
    }

    @discardableResult
    func handle(_ url: URL, sender: AutomationSender) -> AutomationOutcome {
        switch AutomationURL.parse(url) {
        case let .failure(error):
            Log.app.info("automation ignored: \(String(describing: error), privacy: .public)")
            return .rejected(error)
        case let .success(command):
            guard !command.needsOptIn || isEnabled() else {
                Log.app.info("automation \(command.verb, privacy: .public) refused: not enabled")
                return .disabled(command)
            }
            if command.refusedFromBrowsers {
                guard !isBrowser(sender) else {
                    Log.app.info("automation \(command.verb, privacy: .public) refused: opened from a web browser")
                    return .refusedFromBrowser(command)
                }
                if sender == .unknown || sender == .noApp {
                    Log.app.info("automation \(command.verb, privacy: .public) allowed: sender isn't an identified browser (\(String(describing: sender), privacy: .public))")
                }
            }
            perform(command)
            return .performed(command)
        }
    }

    func perform(_ command: AutomationCommand) {
        switch command {
        case .start: actions.startDictation()
        case .stop: actions.stopDictation()
        case .toggle: actions.toggleDictation()
        case .cancel: actions.cancelDictation()
        case .copyLast: actions.copyLast()
        case .pasteLast: actions.pasteLast()
        case let .open(page): actions.open(page)
        }
    }
}
