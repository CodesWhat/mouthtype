import AppKit
import Darwin
import Foundation

/// Who opened a `mouthtype://` link, as far as the Apple Event says.
enum AutomationSender: Equatable {
    /// The outermost app bundle around the sender's executable. A browser's helper process maps to the browser itself.
    case app(bundleID: String)
    /// A sender that isn't inside an app bundle, like `/usr/bin/open` from the CLI, Terminal or a script command.
    case noApp
    /// The event carried no sender, or the sender had already exited.
    case unknown
}

/// Turns a sender pid into an `AutomationSender`. The lookups are injected so tests don't need a running process.
enum AutomationSenderResolver {
    /// Every `.app` directory prefix of the path, outermost first, so
    /// `Chrome.app/Contents/Frameworks/.../Chrome Helper.app/...` gives `Chrome.app` before `Chrome Helper.app`.
    static func appCandidates(in path: String) -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.indices
            .filter { parts[$0].lowercased().hasSuffix(".app") }
            .map { "/" + parts[...$0].joined(separator: "/") }
    }

    /// The outermost candidate that is a real bundle with an id. A plain folder named `Tools.app` around the real app
    /// has no id and is skipped, so it can't hide a browser from the gate.
    static func resolve(pid: pid_t?, executablePath: (pid_t) -> String?, bundleID: (String) -> String?) -> AutomationSender {
        guard let pid, pid > 0, let path = executablePath(pid), !path.isEmpty else { return .unknown }
        for app in appCandidates(in: path) {
            if let id = bundleID(app), !id.isEmpty { return .app(bundleID: id) }
        }
        return .noApp
    }

    /// The sender of the Apple Event being delivered right now (`keySenderPIDAttr`).
    static func resolve(event: NSAppleEventDescriptor?) -> AutomationSender {
        resolve(
            pid: event?.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value,
            executablePath: { pid in
                var buffer = [CChar](repeating: 0, count: 4096)
                let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
                guard length > 0 else { return nil }
                return String(decoding: buffer[..<Int(length)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            },
            bundleID: { Bundle(path: $0)?.bundleIdentifier })
    }
}

/// Decides whether a sender is a web browser. Only a positively identified browser counts: the CLI, Terminal, script
/// launchers and anything unreadable are not.
struct BrowserDetector: Sendable {
    /// Browsers the default-handler lookup might miss (not the default, or not yet chosen).
    static let knownBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.apple.Safari.WebApp",
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.google.chrome.for.testing", "com.pushplaylabs.sidekick", "com.sigmaos.sigmaos.macos",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "one.ablaze.floorp", "io.gitlab.librewolf-community.librewolf", "net.waterfox.waterfox", "org.torproject.torbrowser",
        "com.github.Eloston.UngoogledChromium",
        "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX", "com.vivaldi.Vivaldi", "com.kagi.kagimacOS",
        "com.duckduckgo.macos.browser", "app.zen-browser.zen",
    ]

    /// Bundle id of the default handler for https links.
    var defaultHandler: @Sendable () -> String?

    static let system = BrowserDetector(defaultHandler: {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
    })

    private static let lowercasedKnownIDs = Set(knownBundleIDs.map { $0.lowercased() })
    private static let safariWebAppPrefix = "com.apple.safari.webapp."
    private static let appShimInfix = ".app."

    /// A browser's own id, a Safari web app (`com.apple.Safari.WebApp.<UUID>`), or a Chromium app shim
    /// (`<browser id>.app.<id>`). Bundle ids are case-insensitive, so the prefix checks compare lowercased.
    func isBrowser(_ sender: AutomationSender) -> Bool {
        guard case let .app(id) = sender else { return false }
        if Self.knownBundleIDs.contains(id) || defaultHandler() == id { return true }
        let lowered = id.lowercased()
        if lowered.hasPrefix(Self.safariWebAppPrefix) { return true }
        if let range = lowered.range(of: Self.appShimInfix) {
            let base = String(lowered[..<range.lowerBound])
            if Self.lowercasedKnownIDs.contains(base) { return true }
        }
        guard let handler = defaultHandler()?.lowercased(), !handler.isEmpty else { return false }
        return lowered.hasPrefix(handler + Self.appShimInfix)
    }
}
