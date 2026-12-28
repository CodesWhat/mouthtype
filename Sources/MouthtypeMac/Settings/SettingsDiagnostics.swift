import AVFoundation
import Observation
import MouthtypeCore

@MainActor @Observable final class SettingsDiagnostics {
    var engineStatus = "Loading model…"
    var engineFailed = false
    var microphoneStatus = AVAuthorizationStatus.notDetermined
    /// The grant arriving ends the choice to go on without it, so a grant lost later is a fault again.
    var accessibilityGranted = false {
        didSet { if accessibilityGranted, choseCopyOnly { setCopyOnlyChoice(false) } }
    }
    private(set) var choseCopyOnly: Bool
    @ObservationIgnored var onCopyOnlyChange: (@MainActor () -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    var hotkeyHealth = HotkeyHealth.off
    var globe: GlobeKeyCheck?
    var remapChecked = false
    var remapConflict = false
    var shortcut: DictationShortcut?
    var cleanupNeedsAttention = false
    var dictionaryError: String?
    var phrasesError: String?
    var historyError: String?
    /// Set when history couldn't be opened at launch. History stays off for the session.
    var historyOpenFailure: String?
    /// Set when a damaged history file was set aside at launch and a new one started.
    var historyNotice: String?
    /// Set when the last take's history row couldn't be written; cleared when the next one can.
    var historyWriteFailure = false
    /// Median stage times over recent takes. Nil until there are enough takes to say anything.
    var latency: LatencySummary?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        choseCopyOnly = CopyOnlyPreference.isChosen(defaults)
    }

    /// Not granted, and the user chose to go on without it: takes are copied for them to paste.
    var copyOnly: Bool { !accessibilityGranted && choseCopyOnly }

    func goOnWithoutAccessibility() {
        guard !accessibilityGranted else { return }
        setCopyOnlyChoice(true)
    }

    private func setCopyOnlyChoice(_ chosen: Bool) {
        CopyOnlyPreference.set(chosen, in: defaults)
        choseCopyOnly = chosen
        onCopyOnlyChange?()
    }

    func refreshModels(speech: String, failed: Bool, cleaner: any CleanupModelManaging, level: CleanupLevel) {
        engineStatus = speech
        engineFailed = failed
        switch cleaner.state {
        case .absent, .failed: cleanupNeedsAttention = level.needsModel
        default: cleanupNeedsAttention = false
        }
    }

    var canRemapFn: Bool { shortcut == nil }
    /// What is wrong with dictation right now, and how badly. Serious problems come first, so a minor one never hides them.
    struct Attention: Equatable {
        /// Serious: dictation or saving it doesn't work. Minor: worth a look.
        enum Severity: Equatable { case serious, minor }
        let text: String
        let severity: Severity

        static func serious(_ text: String) -> Attention { Attention(text: text, severity: .serious) }
        static func minor(_ text: String) -> Attention { Attention(text: text, severity: .minor) }
    }

    /// What a problem is about, so a page can ask how bad the trouble behind one of its rows is.
    enum Subject { case microphone, accessibility, speech, input, history, library, cleanup }

    var attention: Attention? { problems.first?.attention }

    /// Whether something about `subject` stops dictation or saving it, by the same judgement as `attention`.
    func isSerious(_ subject: Subject) -> Bool {
        problems.contains { $0.subject == subject && $0.attention.severity == .serious }
    }

    /// Everything wrong right now, serious first.
    private var problems: [(subject: Subject, attention: Attention)] {
        var found: [(subject: Subject, attention: Attention)] = []
        if microphoneStatus != .authorized { found.append((.microphone, .serious("Microphone access needed…"))) }
        // A held hot key still dictates without the grant, so that is worth a look and not an outage.
        if !accessibilityGranted, hotkeyHealth != .listening {
            // Going without the grant was the user's choice, so then it is the input that is off.
            let subject: Subject = copyOnly ? .input : .accessibility
            found.append((subject, .serious(copyOnly ? "Dictation input is off…" : "Accessibility access needed…")))
        }
        if engineFailed { found.append((.speech, .serious("Speech model needs attention…"))) }
        if hotkeyHealth == .off { found.append((.input, .serious("Dictation input is off…"))) }
        if historyOpenFailure != nil { found.append((.history, .serious("History couldn't be opened…"))) }
        if historyWriteFailure { found.append((.history, .serious("History isn't saving…"))) }
        if !accessibilityGranted, !copyOnly { found.append((.accessibility, .minor("Accessibility access needed…"))) }
        switch hotkeyHealth {
        case .recovering: found.append((.input, .minor("Dictation input is recovering…")))
        case .secureInputOn: found.append((.input, .minor("Dictation is paused by Secure Input…")))
        case .off, .listening: break
        }
        if canRemapFn, remapConflict { found.append((.input, .minor("Another app keeps changing the Fn key mapping…"))) }
        if canRemapFn, !remapChecked, globe?.hasConflict == true { found.append((.input, .minor("Globe key conflicts with dictation…"))) }
        if cleanupNeedsAttention { found.append((.cleanup, .minor("Cleanup model needs attention…"))) }
        if dictionaryError != nil { found.append((.library, .minor("Saved spellings need attention…"))) }
        if phrasesError != nil { found.append((.library, .minor("Phrase replacements need attention…"))) }
        if historyError != nil { found.append((.library, .minor("Recent takes unavailable…"))) }
        if historyNotice != nil { found.append((.library, .minor("History was reset after damage…"))) }
        return found
    }

    var attentionText: String? { attention?.text }

    /// The Health row: "Speed (last 50 takes): speech 0.21 s · cleanup 0.48 s · insert 0.03 s". Stages without a number are left out.
    var latencyReadout: String? {
        guard let latency else { return nil }
        let stages = [("speech", latency.speechMs), ("cleanup", latency.cleanupMs), ("insert", latency.insertMs)]
            .compactMap { name, ms in ms.map { "\(name) \(String(format: "%.2f", $0 / 1000)) s" } }
        guard !stages.isEmpty else { return nil }
        return "Speed (last \(latency.takes) takes): " + stages.joined(separator: " · ")
    }

    var inputDescription: String {
        hotkeyHealth.statusText.replacingOccurrences(of: "Hotkey:", with: "Dictation input:")
            .replacingOccurrences(of: "listening", with: "active") + " · " + (shortcut?.displayName ?? "Fn / Globe")
    }
}
