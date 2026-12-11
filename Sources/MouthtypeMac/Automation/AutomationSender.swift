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
    /// The first `.app` directory on the path, so `Chrome.app/Contents/Frameworks/.../Chrome Helper.app/...` gives `Chrome.app`.
    static func outermostApp(in path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let index = parts.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return "/" + parts[...index].joined(separator: "/")
    }

    static func resolve(pid: pid_t?, executablePath: (pid_t) -> String?, bundleID: (String) -> String?) -> AutomationSender {
        guard let pid, pid > 0, let path = executablePath(pid), !path.isEmpty else { return .unknown }
        guard let app = outermostApp(in: path) else { return .noApp }
        guard let id = bundleID(app), !id.isEmpty else { return .noApp }
        return .app(bundleID: id)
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
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.google.chrome.for.testing", "com.pushplaylabs.sidekick", "com.sigmaos.sigmaos.macos",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "one.ablaze.floorp", "io.gitlab.librewolf-community.librewolf", "net.waterfox.waterfox", "org.torproject.torbrowser",
        "com.github.Eloston.UngoogledChromium",
        "company.thebrowser.Browser", "company.thebrowser.dia", "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX", "com.vivaldi.Vivaldi", "com.kagi.kagimacOS",
        "com.duckduckgo.macos.browser", "app.zen-browser.zen",
    ]

    /// Bundle id of the default handler for https links.
    var defaultHandler: @Sendable () -> String?

    static let system = BrowserDetector(defaultHandler: {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!).flatMap { Bundle(url: $0)?.bundleIdentifier }
    })

    func isBrowser(_ sender: AutomationSender) -> Bool {
        guard case let .app(id) = sender else { return false }
        return Self.knownBundleIDs.contains(id) || defaultHandler() == id
    }
}
