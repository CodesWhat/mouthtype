import AppKit
import Foundation

/// Who opened a `mouthtype://` link, as far as the Apple Event says.
enum AutomationSender: Equatable {
    /// A running app with this bundle id.
    case app(bundleID: String)
    /// The event carried no sender, or the sender isn't running or has no bundle id.
    case unknown
}

/// Turns a sender pid into an `AutomationSender`. The lookup is injected so tests don't need a running app.
enum AutomationSenderResolver {
    static func resolve(pid: pid_t?, bundleID: (pid_t) -> String?) -> AutomationSender {
        guard let pid, pid > 0, let id = bundleID(pid), !id.isEmpty else { return .unknown }
        return .app(bundleID: id)
    }

    /// The sender of the Apple Event being delivered right now (`keySenderPIDAttr`).
    static func resolve(event: NSAppleEventDescriptor?) -> AutomationSender {
        resolve(pid: event?.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value) {
            NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
        }
    }
}

/// Decides whether a sender is a web browser. Links in a page can't be trusted with the user's last transcript.
struct BrowserDetector: Sendable {
    /// Fallback for browsers the system lookups miss.
    static let knownBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "company.thebrowser.Browser", "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "com.kagi.kagimacOS",
        "com.duckduckgo.macos.browser", "app.zen-browser.zen",
    ]

    /// Bundle id of the default handler for https links.
    var defaultHandler: @Sendable () -> String?
    /// Bundle ids of every app registered to open https links.
    var registeredHandlers: @Sendable () -> [String]

    static let system = BrowserDetector(
        defaultHandler: {
            NSWorkspace.shared.urlForApplication(toOpen: probeURL).flatMap { Bundle(url: $0)?.bundleIdentifier }
        },
        registeredHandlers: {
            NSWorkspace.shared.urlsForApplications(toOpen: probeURL).compactMap { Bundle(url: $0)?.bundleIdentifier }
        })

    private static let probeURL = URL(string: "https://example.com")!

    /// An unknown sender counts as a browser: the caller can't tell, so the data-exposing verbs stay closed.
    func isBrowser(_ sender: AutomationSender) -> Bool {
        guard case let .app(id) = sender else { return true }
        return Self.knownBundleIDs.contains(id) || defaultHandler() == id || registeredHandlers().contains(id)
    }
}
