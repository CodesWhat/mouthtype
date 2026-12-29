import AppKit
import ApplicationServices
import Carbon.HIToolbox
import MouthtypeCore
import Observation

enum VoiceEditTarget: Equatable, Sendable {
    case selection
    case lastTake(String)
    case draft
}

struct SelectedText: Equatable {
    var pid: pid_t
    var element: FocusedElement?
    var range: NSRange
    var text: String
    var voiceTarget: VoiceEditTarget = .selection
    var capturedRange: NSRange? = nil
}

enum SelectionCleanupError: Error { case unavailable, timedOut }

@MainActor protocol SelectionEditing {
    func capture() throws -> SelectedText
    /// A capture that gives up once `budget` seconds have passed, for callers that can't block (the menu).
    func capture(budget: TimeInterval) throws -> SelectedText
    /// The menu-open read, run off the main actor so a slow app can't stall the menu. Gives up after `budget` seconds.
    func captureOffMain(budget: TimeInterval) async throws -> SelectedText
    func captureOffMain(target: VoiceEditTarget, budget: TimeInterval) async throws -> SelectedText
    func replace(_ original: SelectedText, with replacement: String) -> Bool
}

extension SelectionEditing {
    func capture(budget: TimeInterval) throws -> SelectedText { try capture() }
    func captureOffMain(budget: TimeInterval) async throws -> SelectedText { try capture(budget: budget) }
    func captureOffMain(target: VoiceEditTarget, budget: TimeInterval) async throws -> SelectedText {
        guard target == .selection else { throw SelectionCleanupError.unavailable }
        return try await captureOffMain(budget: budget)
    }
}

/// What the menu-open capture found.
enum MenuCapture: Equatable {
    /// The read is still running. The menu shows its items disabled until it lands.
    case reading
    case ready, unavailable, timedOut
    /// Accessibility isn't granted, so nothing can be read. The menu says so instead of just going grey.
    case accessDenied
}

/// The Accessibility reads behind the menu-open capture, free of main-actor state so they can run on a background queue.
/// Same rules as `AccessibilitySelectionEditor.capture`: a plain text role owned by the frontmost app, not secure, with a
/// selection of 1 to 16,000 characters. Each call's timeout shrinks to what's left of the budget.
enum MenuSelectionRead {
    static func read(pid: pid_t, secureInput: Bool, budget: TimeInterval) -> Result<SelectedText, SelectionCleanupError> {
        readTarget(pid: pid, secureInput: secureInput, budget: budget, target: .selection)
    }

    static nonisolated func readTarget(
        pid: pid_t, secureInput: Bool, budget: TimeInterval, target: VoiceEditTarget
    ) -> Result<SelectedText, SelectionCleanupError> {
        guard !secureInput else { return .failure(.unavailable) }
        let deadline = Date().addingTimeInterval(budget)
        func passed() -> Bool { deadline.timeIntervalSinceNow <= 0 }
        func bounded(_ element: AXUIElement) -> AXUIElement {
            let left = Float(deadline.timeIntervalSinceNow)
            AXUIElementSetMessagingTimeout(element, max(0.005, min(AccessibilityFocusReader.messagingTimeout, left)))
            return element
        }
        func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            var out: CFTypeRef?
            return AXUIElementCopyAttributeValue(bounded(element), attribute as CFString, &out) == .success ? out : nil
        }
        func focusedElement(of element: AXUIElement) -> AXUIElement? {
            guard let found = value(element, kAXFocusedUIElementAttribute), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
            return (found as! AXUIElement)
        }
        // The system-wide focus is empty while the status menu tracks, so ask the frontmost app for its own first.
        var focused = focusedElement(of: AXUIElementCreateApplication(pid))
        if focused == nil, !passed() { focused = focusedElement(of: AXUIElementCreateSystemWide()) }
        if passed() { return .failure(.timedOut) }
        guard !secureInput, let element = focused else { return .failure(.unavailable) }
        var owner: pid_t = 0
        guard AXUIElementGetPid(bounded(element), &owner) == .success, owner == pid else { return .failure(.unavailable) }
        let role = value(element, kAXRoleAttribute) as? String
        if passed() { return .failure(.timedOut) }
        let subrole = value(element, kAXSubroleAttribute) as? String
        if passed() { return .failure(.timedOut) }
        let protected = value(element, NSAccessibility.Attribute.containsProtectedContent.rawValue) as? Bool ?? false
        if passed() { return .failure(.timedOut) }
        guard subrole != kAXSecureTextFieldSubrole as String, !protected,
            ["AXTextField", "AXTextArea", "AXComboBox"].contains(role ?? "")
        else { return .failure(.unavailable) }
        let range = AccessibilityFocusReader.selectedRange(bounded(element))
        if target != .selection {
            guard let range, !passed() else { return .failure(passed() ? .timedOut : .unavailable) }
            let field = value(element, kAXValueAttribute) as? String
            if passed() { return .failure(.timedOut) }
            guard let field,
                let match = Self.voiceSelection(in: field, range: range, target: target),
                Self.isSettable(bounded(element), kAXSelectedTextAttribute),
                match.range == range || (!passed() && Self.isSettable(bounded(element), kAXSelectedTextRangeAttribute))
            else { return .failure(passed() ? .timedOut : .unavailable) }
            if passed() { return .failure(.timedOut) }
            return .success(
                SelectedText(
                    pid: pid, element: FocusedElement(element), range: match.range, text: match.text,
                    voiceTarget: target, capturedRange: range))
        }
        if passed() { return .failure(.timedOut) }
        guard let range, range.location >= 0, (1...16_000).contains(range.length),
            let text = value(element, kAXSelectedTextAttribute) as? String, !text.isEmpty,
            text.utf16.count == range.length
        else { return .failure(.unavailable) }
        return .success(SelectedText(pid: pid, element: FocusedElement(element), range: range, text: text))
    }

    nonisolated static func voiceSelection(in field: String, range: NSRange, target: VoiceEditTarget) -> (range: NSRange, text: String)? {
        let count = field.utf16.count
        guard range.location >= 0, range.location <= count, range.length >= 0, range.length <= count - range.location else { return nil }
        switch target {
        case .draft:
            guard field.isEmpty, range == NSRange(location: 0, length: 0) else { return nil }
            return (range, "")
        case let .lastTake(text):
            let length = text.utf16.count
            guard (1...16_000).contains(length) else { return nil }
            let replacementRange: NSRange
            if range.length == 0, range.location >= length {
                replacementRange = NSRange(location: range.location - length, length: length)
            } else if range.length == length {
                replacementRange = range
            } else {
                return nil
            }
            guard let indices = Range(replacementRange, in: field), field[indices].utf16.elementsEqual(text.utf16) else { return nil }
            return (replacementRange, text)
        case .selection:
            return nil
        }
    }

    nonisolated static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }
}

/// Resumes its continuation once, from whichever of the read or the timeout gets there first.
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<SelectedText, SelectionCleanupError>, Never>?
    init(_ continuation: CheckedContinuation<Result<SelectedText, SelectionCleanupError>, Never>) { self.continuation = continuation }
    func resume(_ value: Result<SelectedText, SelectionCleanupError>) {
        let taken = lock.withLock { () -> CheckedContinuation<Result<SelectedText, SelectionCleanupError>, Never>? in
            defer { continuation = nil }
            return continuation
        }
        taken?.resume(returning: value)
    }
}

/// What Accept re-reads about the target before writing. It asks the target app for its own focus rather than the
/// system-wide element, which becomes ours when the user clicks our nonactivating panel. Each read is lazy, so a
/// check that fails early stops the later ones from touching the app.
struct AcceptRecheck {
    var frontmostPID: @MainActor () -> pid_t?
    var secureInputEnabled: @MainActor () -> Bool
    var focusedElement: @MainActor (pid_t) -> FocusedElement?
    var role: @MainActor (FocusedElement) -> String?
    var subrole: @MainActor (FocusedElement) -> String?

    static let live = AcceptRecheck(
        frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        secureInputEnabled: { IsSecureEventInputEnabled() },
        focusedElement: { pid in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, AccessibilityFocusReader.callTimeout())
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
                let value, CFGetTypeID(value) == AXUIElementGetTypeID()
            else { return nil }
            return FocusedElement(value as! AXUIElement)
        },
        role: { string($0, kAXRoleAttribute) },
        subrole: { string($0, kAXSubroleAttribute) })

    /// The same reads over a `FocusReading`, for fakes that model one focus.
    @MainActor static func reading(_ focus: any FocusReading) -> AcceptRecheck {
        AcceptRecheck(
            frontmostPID: { focus.snapshotApplication().pid },
            secureInputEnabled: { focus.isSecureInputEnabled },
            focusedElement: { pid in
                let snapshot = focus.selectionSnapshot()
                return snapshot.focusedOwnerPID == pid ? snapshot.element : nil
            },
            role: { _ in focus.selectionSnapshot().role },
            subrole: { _ in focus.selectionSnapshot().isSecure ? kAXSecureTextFieldSubrole as String : nil })
    }

    @MainActor private static func string(_ element: FocusedElement, _ attribute: String) -> String? {
        AXUIElementSetMessagingTimeout(element.ref, AccessibilityFocusReader.callTimeout())
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element.ref, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}

@MainActor final class AccessibilitySelectionEditor: SelectionEditing {
    private let focus: any FocusReading
    private let readRange: (FocusedElement) -> NSRange?
    private let readText: (FocusedElement) -> String?
    private let writeText: (FocusedElement, String) -> Bool
    private let setTimeout: (FocusedElement, Float) -> Void
    private let offMainRead: @Sendable (pid_t, Bool, TimeInterval) -> Result<SelectedText, SelectionCleanupError>
    private let recheck: AcceptRecheck
    private let readField: (FocusedElement) -> String?
    private let isProtected: (FocusedElement) -> Bool
    private let writeRange: (FocusedElement, NSRange) -> Bool
    private let canWrite: (FocusedElement, Bool) -> Bool
    private let offMainTargetRead: @Sendable (pid_t, Bool, TimeInterval, VoiceEditTarget) -> Result<SelectedText, SelectionCleanupError>

    convenience init() {
        self.init(
            focus: AccessibilityFocusReader(), readRange: Self.selectedRange,
            readText: Self.selectedText, writeText: Self.setSelectedText, recheck: .live,
            readField: { Self.attribute($0, kAXValueAttribute) as? String },
            isProtected: { Self.attribute($0, NSAccessibility.Attribute.containsProtectedContent.rawValue) as? Bool == true },
            writeRange: Self.setSelectedRange,
            canWrite: { element, movingRange in
                MenuSelectionRead.isSettable(element.ref, kAXSelectedTextAttribute)
                    && (!movingRange || MenuSelectionRead.isSettable(element.ref, kAXSelectedTextRangeAttribute))
            })
    }

    init(
        focus: any FocusReading, readRange: @escaping (FocusedElement) -> NSRange?,
        readText: @escaping (FocusedElement) -> String?, writeText: @escaping (FocusedElement, String) -> Bool,
        setTimeout: @escaping (FocusedElement, Float) -> Void = { AXUIElementSetMessagingTimeout($0.ref, $1) },
        offMainRead: @escaping @Sendable (pid_t, Bool, TimeInterval) -> Result<SelectedText, SelectionCleanupError> = MenuSelectionRead.read,
        recheck: AcceptRecheck? = nil,
        readField: @escaping (FocusedElement) -> String? = { _ in nil },
        isProtected: @escaping (FocusedElement) -> Bool = { _ in false },
        writeRange: @escaping (FocusedElement, NSRange) -> Bool = { _, _ in false },
        canWrite: @escaping (FocusedElement, Bool) -> Bool = { _, _ in false },
        offMainTargetRead: @escaping @Sendable (pid_t, Bool, TimeInterval, VoiceEditTarget) -> Result<SelectedText, SelectionCleanupError> = MenuSelectionRead.readTarget
    ) {
        self.recheck = recheck ?? .reading(focus)
        self.setTimeout = setTimeout
        self.offMainRead = offMainRead
        self.focus = focus
        self.readRange = readRange
        self.readText = readText
        self.writeText = writeText
        self.readField = readField
        self.isProtected = isProtected
        self.writeRange = writeRange
        self.canWrite = canWrite
        self.offMainTargetRead = offMainTargetRead
    }

    func capture(budget: TimeInterval) throws -> SelectedText {
        AccessibilityFocusReader.deadline = Date().addingTimeInterval(budget)
        defer { AccessibilityFocusReader.deadline = nil }
        return try capture()
    }

    func captureOffMain(budget: TimeInterval) async throws -> SelectedText {
        try await captureOffMain(target: .selection, budget: budget)
    }

    func captureOffMain(target: VoiceEditTarget, budget: TimeInterval) async throws -> SelectedText {
        guard let pid = focus.snapshotApplication().pid else { throw SelectionCleanupError.unavailable }
        let secureInput = focus.isSecureInputEnabled
        let read = offMainRead
        let readTarget = offMainTargetRead
        // A read that outlives the budget is abandoned, not cancelled; each call inside it has its own timeout.
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<SelectedText, SelectionCleanupError>, Never>) in
            let once = OnceResume(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                once.resume(target == .selection ? read(pid, secureInput, budget) : readTarget(pid, secureInput, budget, target))
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget) { once.resume(.failure(.timedOut)) }
        }
        return try result.get()
    }

    func capture() throws -> SelectedText {
        let snapshot = focus.selectionSnapshot()
        if AccessibilityFocusReader.deadlinePassed { throw SelectionCleanupError.timedOut }
        guard !snapshot.isSecure, !focus.isSecureInputEnabled,
            let pid = snapshot.pid, snapshot.focusedOwnerPID == pid,
            let element = snapshot.element,
            ["AXTextField", "AXTextArea", "AXComboBox"].contains(snapshot.role ?? "")
        else {
            throw SelectionCleanupError.unavailable
        }
        let range = readRange(element)
        if AccessibilityFocusReader.deadlinePassed { throw SelectionCleanupError.timedOut }
        guard let range, range.location >= 0, (1...16_000).contains(range.length),
            let text = readText(element), !text.isEmpty, text.utf16.count == range.length
        else {
            throw SelectionCleanupError.unavailable
        }
        return SelectedText(pid: pid, element: element, range: range, text: text)
    }

    func replace(_ original: SelectedText, with replacement: String) -> Bool {
        guard !replacement.isEmpty, replacement.utf16.count <= 16_000, let element = original.element else {
            Log.capture.info(
                "selection replace refused: replacement length \(replacement.utf16.count, privacy: .public), element \(original.element == nil ? "nil" : "present", privacy: .public)"
            )
            return false
        }
        if original.voiceTarget != .selection {
            return replaceVoiceTarget(original, element: element, replacement: replacement)
        }
        if let failed = recheckFailure(original, element: element) {
            Log.capture.info("selection replace refused: \(failed, privacy: .public)")
            return false
        }
        // The captured reference kept the capture's shortened timeout. 0 restores the system default the insertion path uses.
        setTimeout(element, 0)
        // The user explicitly accepts this edit. No clipboard paste, keyboard events or retry.
        let wrote = writeText(element, replacement)
        Log.capture.info(
            "selection replace \(wrote ? "wrote" : "refused: writeText returned false", privacy: .public); pid \(original.pid, privacy: .public), range \(original.range.location, privacy: .public)+\(original.range.length, privacy: .public), replacement length \(replacement.utf16.count, privacy: .public)"
        )
        return wrote
    }

    private func replaceVoiceTarget(_ original: SelectedText, element: FocusedElement, replacement: String) -> Bool {
        guard let capturedRange = original.capturedRange else { return false }
        AccessibilityFocusReader.deadline = Date().addingTimeInterval(0.5)
        defer { AccessibilityFocusReader.deadline = nil }
        let movingRange = original.range != capturedRange
        guard targetFailure(original, element: element) == nil, !isProtected(element),
            let field = readField(element), readRange(element) == capturedRange,
            let current = MenuSelectionRead.voiceSelection(in: field, range: capturedRange, target: original.voiceTarget),
            current.range == original.range, current.text.utf16.elementsEqual(original.text.utf16),
            canWrite(element, movingRange), targetFailure(original, element: element) == nil,
            !isProtected(element), !AccessibilityFocusReader.deadlinePassed
        else { return false }
        setTimeout(element, AccessibilityFocusReader.callTimeout())
        if movingRange {
            guard writeRange(element, original.range) else { return false }
            if targetFailure(original, element: element) != nil || isProtected(element)
                || readRange(element) != original.range || readText(element)?.utf16.elementsEqual(original.text.utf16) != true
                || AccessibilityFocusReader.deadlinePassed
            {
                restoreRange(capturedRange, in: element, from: original)
                return false
            }
        }
        if writeText(element, replacement) { return true }
        if movingRange { restoreRange(capturedRange, in: element, from: original) }
        return false
    }

    private func restoreRange(_ capturedRange: NSRange, in element: FocusedElement, from original: SelectedText) {
        guard !AccessibilityFocusReader.deadlinePassed, targetFailure(original, element: element) == nil,
            readRange(element) == original.range
        else { return }
        _ = writeRange(element, capturedRange)
    }

    /// Which Accept check failed, or nil when the target still matches. Names, pids, roles and numbers only, never text.
    private func targetFailure(_ original: SelectedText, element: FocusedElement) -> String? {
        let front = recheck.frontmostPID()
        guard front == original.pid else {
            return "frontmost app changed (pid \(original.pid) vs \(front.map(String.init) ?? "nil"))"
        }
        guard !recheck.secureInputEnabled() else { return "secure input is on" }
        guard let focused = recheck.focusedElement(original.pid) else { return "target app has no focused element" }
        guard focused == element else { return "target app's focused element changed" }
        let role = recheck.role(focused)
        guard ["AXTextField", "AXTextArea", "AXComboBox"].contains(role ?? "") else {
            return "role is \(role ?? "nil")"
        }
        let subrole = recheck.subrole(focused)
        guard subrole != kAXSecureTextFieldSubrole as String else { return "subrole is secure" }
        return nil
    }

    private func recheckFailure(_ original: SelectedText, element: FocusedElement) -> String? {
        if let failed = targetFailure(original, element: element) { return failed }
        let range = readRange(element)
        guard range == original.range else {
            return "range changed (\(original.range.location)+\(original.range.length) vs \(range.map { "\($0.location)+\($0.length)" } ?? "nil"))"
        }
        let text = readText(element)
        guard text == original.text else {
            return "text changed (length \(original.text.utf16.count) vs \(text.map { String($0.utf16.count) } ?? "nil"))"
        }
        return nil
    }

    private static func selectedRange(_ element: FocusedElement) -> NSRange? {
        AXUIElementSetMessagingTimeout(element.ref, AccessibilityFocusReader.callTimeout())
        return AccessibilityFocusReader.selectedRange(element.ref)
    }

    private static func selectedText(_ element: FocusedElement) -> String? {
        attribute(element, kAXSelectedTextAttribute) as? String
    }

    private static func attribute(_ element: FocusedElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element.ref, AccessibilityFocusReader.callTimeout())
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element.ref, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func setSelectedRange(_ element: FocusedElement, _ range: NSRange) -> Bool {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(element.ref, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    private static func setSelectedText(_ element: FocusedElement, _ replacement: String) -> Bool {
        AXUIElementSetAttributeValue(element.ref, kAXSelectedTextAttribute as CFString, replacement as CFString) == .success
    }
}

@MainActor enum SelectionCleanupStyle {
    static func resolve(
        _ selection: SelectedText, bundleID: String?, styles: AppCleanupStyles, fallback: StyleOptions,
        focus: any FocusReading, budget: TimeInterval = 0.15
    ) async -> StyleOptions {
        var host: String?
        var snapshot = focus.snapshotApplication()
        if snapshot.pid == selection.pid, snapshot.bundleID == bundleID, !snapshot.isSecure, !focus.isSecureInputEnabled,
            WebsiteContext.supports(bundleID: bundleID), let element = selection.element
        {
            // Selection capture already validated this element's ownership and refused secure fields.
            snapshot.element = element
            snapshot.focusedOwnerPID = selection.pid
            if let read = focus.websiteHostReader(for: snapshot) {
                host = await DictationController.boundedRead(read, budget: budget)
            }
        }
        return styles.resolve(bundleID: bundleID, websiteHost: host, fallback: fallback)
    }
}

@MainActor @Observable final class SelectionCleanupModel {
    private let editor: any SelectionEditing
    private let transformer: (any SelectionTransforming)?
    private let busy: () -> Bool
    private let changed: () -> Void
    private let styleFor: (SelectedText) async -> StyleOptions
    private let appName: (pid_t) -> String?
    private let captureBudget: TimeInterval
    private let languageResolver: LanguageResolver
    private let primaryLanguage: () -> DictationLanguage
    private let customTransformsProvider: () -> [CustomTransform]
    /// The selection's language, settled once at capture and reused when going back to Basic.
    private var language: DictationLanguage = .english
    private var captured: SelectedText?
    /// What the menu read when it opened. The panel's own capture has to match it, or the user clicked on one selection and
    /// would be shown another.
    @ObservationIgnored private var menuSnapshot: SelectedText?
    /// The tone behind the deterministic cleanup of the captured selection.
    @ObservationIgnored private var style = StyleOptions.formal
    @ObservationIgnored private var transformTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    private(set) var original = ""
    var result = ""
    private(set) var message = ""
    private(set) var submitted = false
    /// The name of the app that owns the captured selection.
    private(set) var sourceApp: String?
    /// True once Accept was refused because the selection changed or the app wouldn't take the write.
    private(set) var refused = false
    /// True when the panel opened because the selection differed from the one the menu captured.
    private(set) var selectionChanged = false
    var refusalTitle: String {
        if selectionChanged { return "The selection changed in \(sourceApp ?? "the app")." }
        return "The selection changed, or \(sourceApp ?? "the app") refused the replacement."
    }
    var refusalDetail: String {
        if selectionChanged { return "Select the text again and reopen Transform Selection." }
        return "Select the text again and reopen Transform Selection, or copy the result and paste it yourself."
    }
    /// The AI transform behind the current preview, or nil for Basic cleanup.
    private(set) var transform: TextTransform?
    /// The saved custom transform behind the current preview, when one is chosen. Never set together with `transform`.
    private(set) var customTransform: CustomTransform?
    /// The saved custom transforms the panel offers, read when the panel prepares.
    private(set) var customTransforms: [CustomTransform] = []
    /// True while the preview comes from the model, built-in or custom, rather than from Basic cleanup.
    var isAITransform: Bool { transform != nil || customTransform != nil }
    private(set) var isTransforming = false
    private(set) var transformFailed = false
    var hasPreview: Bool { captured != nil }
    /// Whether queued files wait for this panel. Accept writes before it returns, so a submitted panel only offers copying.
    var holdsFiles: Bool { hasPreview && !submitted }
    var canAccept: Bool {
        captured != nil && !submitted && !refused && !isTransforming && !result.isEmpty && result.utf16.count <= 16_000
    }
    /// The preview can be edited once a result exists and nothing is generating, so a late result can't overwrite edits.
    var isEditable: Bool { captured != nil && !submitted && !isTransforming }
    var canRetry: Bool { captured != nil && isAITransform && !submitted && !isTransforming }
    /// Why the AI transforms are disabled, or nil when they can run.
    var transformUnavailableReason: String? {
        guard let transformer else { return "AI transforms aren’t available in this build." }
        return transformer.transformUnavailableReason
    }
    var canChooseTransform: Bool { captured != nil && !submitted && !isTransforming && transformUnavailableReason == nil }
    var canChooseBasic: Bool { captured != nil && !submitted && !isTransforming && isAITransform }

    init(
        editor: any SelectionEditing, transformer: (any SelectionTransforming)? = nil,
        busy: @escaping () -> Bool = { false }, changed: @escaping () -> Void = {},
        styleFor: @escaping (SelectedText) async -> StyleOptions = { _ in .formal },
        appName: @escaping (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.localizedName },
        captureBudget: TimeInterval = 0.15,
        languageResolver: LanguageResolver = LanguageResolver(detector: nil),
        primaryLanguage: @escaping () -> DictationLanguage = { .english },
        customTransforms: @escaping () -> [CustomTransform] = { [] }
    ) {
        self.customTransformsProvider = customTransforms
        self.languageResolver = languageResolver
        self.primaryLanguage = primaryLanguage
        self.styleFor = styleFor
        self.appName = appName
        self.captureBudget = captureBudget
        self.editor = editor
        self.transformer = transformer
        self.busy = busy
        self.changed = changed
    }

    /// The menu-open read without blocking the main actor. The result is only kept if this task wasn't cancelled, so a read
    /// from an earlier menu open can't land a stale snapshot for the panel to compare against.
    func captureForMenuOffMain(budget: TimeInterval = 0.15) async -> MenuCapture {
        menuSnapshot = nil
        let selection: SelectedText
        do { selection = try await editor.captureOffMain(budget: budget) } catch SelectionCleanupError.timedOut { return .timedOut } catch { return .unavailable }
        if Task.isCancelled { return .unavailable }
        menuSnapshot = selection
        return .ready
    }

    /// Captures the selection (time-boxed like the menu read) and previews either Basic cleanup or, when `requested` is set,
    /// an AI transform. Basic cleanup runs the pipeline with the app or website's tone.
    func prepare(transform requested: TextTransform? = nil, custom requestedCustom: CustomTransform? = nil) async {
        guard !Task.isCancelled else { return }
        cancel()
        customTransforms = customTransformsProvider()
        let id = generation
        let expected = menuSnapshot
        menuSnapshot = nil
        guard !busy() else { message = "Finish the current dictation or file job first."; return }
        if requested != nil || requestedCustom != nil, let reason = transformUnavailableReason {
            message = reason
            return
        }
        do {
            let selection: SelectedText
            selection = try await editor.captureOffMain(budget: captureBudget)
            guard id == generation, !Task.isCancelled else { return }
            if let expected, selection != expected {
                sourceApp = appName(expected.pid)
                selectionChanged = true
                refused = true
                changed()
                return
            }
            guard !selection.text.isEmpty, selection.text.utf16.count <= 16_000 else { throw SelectionCleanupError.unavailable }
            let resolvedStyle = await styleFor(selection)
            guard id == generation, !Task.isCancelled else { return }
            guard !busy() else { message = "Finish the current dictation or file job first."; return }
            style = resolvedStyle
            language = detectLanguage(of: selection.text)
            if let requested {
                captured = selection
                sourceApp = appName(selection.pid)
                original = selection.text
                changed()
                begin(requested)
                return
            }
            if let requestedCustom {
                captured = selection
                sourceApp = appName(selection.pid)
                original = selection.text
                changed()
                begin(custom: requestedCustom)
                return
            }
            let cleaned = Self.basicCleanup(selection.text, style: style, language: language)
            guard !cleaned.isEmpty, cleaned.utf16.count <= 16_000 else { throw SelectionCleanupError.unavailable }
            captured = selection
            sourceApp = appName(selection.pid)
            original = selection.text
            result = Self.restoringBoundaryWhitespace(of: selection.text, in: cleaned)
            message = Self.basicMessage
            changed()
        } catch {
            guard id == generation, !Task.isCancelled else { return }
            if let error = error as? SelectionCleanupError, error == .timedOut {
                message = "Couldn’t read the selection in time. Try again."
                return
            }
            message = "Select up to 16,000 characters in a field you can edit, then try again. Password fields aren’t read."
        }
    }

    /// Runs another transform on the same captured selection. Accept still checks the original selection.
    func choose(_ kind: TextTransform) {
        guard captured != nil, !submitted, !isTransforming else { return }
        if let reason = transformUnavailableReason { message = reason; return }
        begin(kind)
    }

    func choose(custom: CustomTransform) {
        guard captured != nil, !submitted, !isTransforming else { return }
        if let reason = transformUnavailableReason { message = reason; return }
        begin(custom: custom)
    }

    /// Back to the deterministic Basic cleanup of the same captured selection.
    func chooseBasic() {
        guard canChooseBasic else { return }
        generation += 1
        transformTask?.cancel()
        transform = nil
        customTransform = nil
        transformFailed = false
        let cleaned = Self.basicCleanup(original, style: style, language: language)
        result = cleaned.isEmpty ? cleaned : Self.restoringBoundaryWhitespace(of: original, in: cleaned)
        message = cleaned.isEmpty ? "Basic cleanup left nothing. Pick a transform or cancel." : Self.basicMessage
    }

    func retry() {
        guard canRetry else { return }
        if let transform { begin(transform) } else if let customTransform { begin(custom: customTransform) }
    }

    private func begin(_ kind: TextTransform) { start(title: kind.title, builtin: kind, custom: nil) }

    private func begin(custom: CustomTransform) { start(title: custom.name, builtin: nil, custom: custom) }

    private func start(title: String, builtin: TextTransform?, custom: CustomTransform?) {
        guard let transformer, captured != nil else { return }
        transformTask?.cancel()
        generation += 1
        let id = generation
        transform = builtin
        customTransform = custom
        isTransforming = true
        transformFailed = false
        result = ""
        message = "\(title) is running. Nothing leaves this Mac."
        let text = original
        transformTask = Task { [weak self] in
            do {
                let output: String
                if let builtin {
                    output = try await transformer.transform(builtin, text: text)
                } else if let custom {
                    output = try await transformer.transform(custom: custom, text: text)
                } else {
                    return
                }
                self?.finish(id, title, .success(output))
            } catch {
                self?.finish(id, title, .failure(error))
            }
        }
    }

    private func finish(_ id: Int, _ title: String, _ outcome: Result<String, Error>) {
        guard id == generation, captured != nil else { return }
        isTransforming = false
        transformFailed = true
        switch outcome {
        case let .success(output):
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                message = "The model returned nothing. Retry, pick another transform, or cancel."
            } else if text.utf16.count > 16_000 {
                message = "The result is over 16,000 characters. Retry or cancel."
            } else {
                result = Self.restoringBoundaryWhitespace(of: original, in: text)
                transformFailed = false
                message = "\(title) preview from the local model. Review and edit it before accepting."
            }
        case let .failure(error):
            if let cleaner = error as? CleanerError, case let .unavailable(reason) = cleaner {
                message = reason
            } else if let cleaner = error as? CleanerError, cleaner == .outputTruncated || cleaner == .outputTooLong {
                message =
                    cleaner == .outputTruncated
                    ? "\(title) ran past the model's length limit, so the result was cut off and can't be used. Try a shorter selection, or cancel."
                    : "\(title) returned far more text than the selection, so the result can't be used. Retry, or cancel."
            } else {
                message = "\(title) failed. Retry, or cancel."
            }
        }
        changed()
    }

    private static let basicMessage = "Basic cleanup: fillers and spoken commands only. Names and numbers aren’t rewritten."

    /// Cleanup and the model both trim their output, so put the selection's own leading and trailing whitespace back.
    /// Without it a selection ending in a space or newline would run into whatever follows it.
    static func restoringBoundaryWhitespace(of original: String, in result: String) -> String {
        let leading = original.prefix(while: \.isWhitespace)
        let trailing = original.reversed().prefix(while: \.isWhitespace).reversed()
        return leading + result.trimmingCharacters(in: .whitespacesAndNewlines) + String(trailing)
    }

    /// Detects across every language Apple can name, primary first so a short or unsure selection falls back to it.
    /// The others stay out unless one is primary: the first of them would take every selection that isn't clear.
    private func detectLanguage(of text: String) -> DictationLanguage {
        let primary = primaryLanguage()
        let others = DictationLanguage.allCases.filter { $0 != primary && NLLanguageDetector.nameable.contains($0) }
        return languageResolver.detect(text, candidates: [primary] + others)
    }

    /// The deterministic stages plus the tone pass. Formal also softens swearing; the other tones leave it as written.
    private static func basicCleanup(_ text: String, style: StyleOptions, language: DictationLanguage) -> String {
        let options = TextPipelineOptions(
            fillers: true, spokenCommands: true, selfCorrection: false, countedLists: false,
            notation: false, numbers: false, dictionary: false, snippets: false, blend: false, whitespace: true,
            profanity: true, style: style)
        return TextPipeline().run(TextPipelineInput(text: text, options: options, language: language)).text
    }

    func accept() {
        guard let captured, canAccept else { return }
        guard !busy() else {
            message = "Finish the current dictation or file job first."
            return
        }
        guard editor.replace(captured, with: result) else {
            refused = true
            return
        }
        submitted = true
        message =
            !isAITransform
            ? "Replacement requested. Check the original field. You can still copy the result."
            : "Replacement requested. Check the original field. To undo, press Cmd-Z in that app, or copy the original text from here."
    }

    func cancel() {
        generation += 1
        transformTask?.cancel()
        transformTask = nil
        captured = nil
        original = ""
        result = ""
        message = ""
        submitted = false
        transform = nil
        customTransform = nil
        sourceApp = nil
        refused = false
        selectionChanged = false
        isTransforming = false
        transformFailed = false
        changed()
    }
}

extension TextTransform {
    /// The label on the panel's chip and the menu item.
    var chipTitle: String {
        switch self {
        case .fixGrammar: "Fix grammar"
        case .shorter: "Make shorter"
        case .moreFormal: "More formal"
        case .moreCasual: "More casual"
        }
    }
}
