import ApplicationServices
import Foundation

/// Accessibility trust: prompts once, then polls until it is granted. The event taps are created only after
/// that, so macOS has no reason to raise an Input Monitoring prompt.
@MainActor
final class AccessibilityAccess {
    static let promptedKey = "AccessibilityPrompted"
    static let pollInterval: Duration = .seconds(1)

    private(set) var isGranted: Bool
    /// Called on the main actor whenever the grant changes, and once from `start()` with the current state.
    var onChange: (@MainActor (Bool) -> Void)?

    private let defaults: UserDefaults
    private let requestPrompt: @MainActor () -> Void
    private let probe: @MainActor () -> Bool
    private var polling: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        probe = { AXIsProcessTrusted() }
        requestPrompt = {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
        }
        isGranted = AXIsProcessTrusted()
    }

    init(defaults: UserDefaults, probe: @escaping @MainActor () -> Bool, requestPrompt: @escaping @MainActor () -> Void = {}) {
        self.defaults = defaults
        self.probe = probe
        self.requestPrompt = requestPrompt
        isGranted = probe()
    }

    /// Shows the system prompt the first time only; after that the menu line opens the pane.
    func start(prompt: Bool = true) {
        isGranted = probe()
        onChange?(isGranted)
        guard !isGranted else { return }
        if prompt, !defaults.bool(forKey: Self.promptedKey) {
            defaults.set(true, forKey: Self.promptedKey)
            requestPrompt()
            Log.permissions.info("accessibility prompt shown")
        }
        poll()
    }

    func stop() {
        polling?.cancel()
        polling = nil
    }

    private func poll() {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, !Task.isCancelled else { return }
                if self.tick() { return }
            }
        }
    }

    /// One poll. Returns true once granted.
    func tick() -> Bool {
        let granted = probe()
        if granted != isGranted {
            isGranted = granted
            // Polling stopped at the grant, so it starts again to see it come back.
            if !granted { poll() }
            onChange?(granted)
        }
        return granted
    }

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    static func statusText(granted: Bool, copyOnly: Bool = false) -> String {
        if copyOnly { return "Copies your words · Accessibility adds pasting" }
        return granted ? "Accessibility: allowed" : "Accessibility: needed"
    }
}
