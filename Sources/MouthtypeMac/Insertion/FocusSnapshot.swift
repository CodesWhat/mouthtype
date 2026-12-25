// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import MouthtypeCore

/// What had keyboard focus at one moment: the frontmost app, its focused element, and whether that element is a
/// secure (password) field. Taken at dictation start and again right before delivery, over Accessibility.
struct FocusSnapshot: Sendable {
    var pid: pid_t?
    var bundleID: String?
    var appName: String?
    var windowTitle: String?
    var role: String?
    var subrole: String?
    var focusedOwnerPID: pid_t?
    /// The pid of the application that owns the focused element's window, read through Accessibility ancestry. Only read
    /// when `focusedOwnerPID` differs from `pid`. Browsers host web content in renderer processes, so the owner pid
    /// alone says nothing about which app the field is in.
    var focusedApplicationPID: pid_t?
    var isSecure: Bool
    /// A role, subrole or protected-content read timed out or failed, as opposed to returning no value. Under Secure
    /// Input an unreadable field can't be ruled out as a password field.
    var readsFailed: Bool
    /// For static text only: whether its value or selection can be set. Nil for every other role, or when unread.
    var isTextSettable: Bool?
    /// The focused element, if the app exposes one over Accessibility.
    var element: FocusedElement?
    /// The focused-element lookup itself timed out or errored, as opposed to Accessibility answering that nothing has focus.
    /// Only meaningful while `element` is nil.
    var lookupFailed: Bool
    /// An element was found but its secure status (subrole and protected content) wasn't read completely, because a read
    /// failed or the budget ran out first. Such a read can't rule out a password field.
    var secureUnread: Bool
    var secureUnknown: Bool { element != nil && secureUnread }
    /// This read with everything about focus below the app dropped, as if the element lookup had never answered.
    var unread: FocusSnapshot { FocusSnapshot(pid: pid, bundleID: bundleID, appName: appName, lookupFailed: true) }

    /// What the focused-element lookup established: an element, an answer that there is none, or no answer.
    enum ElementLookup: Sendable { case element, absent, unknown }
    var elementLookup: ElementLookup {
        if element != nil { return .element }
        return lookupFailed ? .unknown : .absent
    }

    init(
        pid: pid_t? = nil, bundleID: String? = nil, appName: String? = nil, windowTitle: String? = nil,
        role: String? = nil, subrole: String? = nil, isSecure: Bool = false, readsFailed: Bool = false, isTextSettable: Bool? = nil,
        element: FocusedElement? = nil, focusedOwnerPID: pid_t? = nil, focusedApplicationPID: pid_t? = nil,
        lookupFailed: Bool = false, secureUnread: Bool = false
    ) {
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.role = role
        self.subrole = subrole
        self.isSecure = isSecure
        self.readsFailed = readsFailed
        self.isTextSettable = isTextSettable
        self.element = element
        self.lookupFailed = lookupFailed
        self.secureUnread = secureUnread
        self.focusedOwnerPID = focusedOwnerPID
        self.focusedApplicationPID = focusedApplicationPID
    }

    static let secureInputPasteRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXStaticText"]

    /// Positive evidence that the focused element is an ordinary text field. Secure Input on means some field in the
    /// system is a password field, so a paste needs this and not just the absence of a secure marker.
    var isConfirmedNormalField: Bool {
        guard element != nil, !readsFailed, !isSecure, let role, Self.secureInputPasteRoles.contains(role) else { return false }
        if role == "AXStaticText", isTextSettable != true { return false }
        return subrole != kAXSecureTextFieldSubrole as String
    }

    var target: DictationTarget {
        DictationTarget(bundleID: bundleID, appName: appName, windowTitle: windowTitle, fieldRole: role, isSecure: isSecure)
    }

    /// Whether focus moved from `self` to `now`. The app must match. The element must match when both snapshots saw
    /// one; an element seen only once is not a change, because Chromium and Electron apps build their Accessibility
    /// tree lazily and may expose nothing at dictation start.
    func hasChanged(to now: FocusSnapshot) -> Bool {
        if pid != now.pid { return true }
        if let element, let other = now.element, element != other { return true }
        return false
    }

    /// The focused element sits in a different application than the frontmost one, as with a non-activating panel.
    /// A differing owner pid is not enough, because a browser's renderer process owns its page elements. Unknown
    /// ownership or unreadable ancestry is not a mismatch: Chromium and Electron may expose no focused element yet.
    var focusOwnerDiffersFromFrontmost: Bool {
        guard let pid, let focusedOwnerPID, focusedOwnerPID != pid, let focusedApplicationPID else { return false }
        return focusedApplicationPID != pid
    }
}

/// An Accessibility element compared by identity (`CFEqual`).
struct FocusedElement: Equatable, @unchecked Sendable {
    let ref: AXUIElement

    init(_ ref: AXUIElement) {
        self.ref = ref
    }

    static func == (lhs: FocusedElement, rhs: FocusedElement) -> Bool {
        CFEqual(lhs.ref, rhs.ref)
    }
}

/// What a correction watch checks on each poll.
struct FocusProbe: Sendable {
    var pid: pid_t?
    var element: FocusedElement?
    var isSecure: Bool
}

/// How a paste's read-back reads the field. A small field is read whole; a large one, or one that won't say how long it is,
/// only by UTF-16 range around the paste, so no read ever copies the whole text.
struct FieldReadPlan: Sendable {
    /// The length of the pasted text in UTF-16 units: how far past the paste site the window has to reach.
    var pasteUnits: Int
    /// The reading taken before the paste. Nil for that first reading itself.
    var baseline: FieldReading?
}

/// The Accessibility and secure-input reads delivery needs. The system in the app, a fake in tests.
@MainActor
protocol FocusReading: AnyObject {
    func snapshotApplication() -> FocusSnapshot
    func snapshot() -> FocusSnapshot
    /// Like `snapshot()`, for reading the user's selection while a status menu is tracking. Defaults to `snapshot()`.
    func selectionSnapshot() -> FocusSnapshot
    /// A read of the browser's page URL that is safe to run off the main actor, or nil when the focus rules out reading it.
    /// The cheap checks happen here, on the main actor; the Accessibility calls happen inside the returned closure.
    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)?
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor
    /// The font at the insertion point, for a formatted paste. Nil when the app doesn't say. Never call on a secure field.
    /// `length` is the field's UTF-16 length when a read already made gave it. With `latin`, the text being pasted is mostly
    /// Latin, so a Latin letter's font is preferred.
    func pasteStyle(of element: FocusedElement, length: Int?, latin: Bool) -> PasteStyle?
    /// A bounded window of text around the cursor, for the cleanup pass. Nil when the app doesn't say.
    func insertionContext(of element: FocusedElement) -> InsertionContext?
    /// The value, length and selection a paste is verified against. Never call on a secure field.
    func readField(of element: FocusedElement) -> FieldReading
    /// Like `readField(of:)`, bounded by `plan` so a large field is never copied whole. Never call on a secure field.
    func readField(of element: FocusedElement, plan: FieldReadPlan) -> FieldReading
    /// The frontmost app and its focused element, nothing more: what a key-up compares against delivery's focus.
    func identitySnapshot() -> FocusSnapshot
    /// The frontmost app, its focused element and whether that is secure, without role, ownership or window title.
    func probe() -> FocusProbe
    /// The detailed read of `snapshot()` for the app `base` names, as a closure to run off the main actor, with no
    /// Accessibility call started once `budget` seconds have passed. Nil when the reader can't read off the main actor.
    func detailedSnapshotReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)?
    var isSecureInputEnabled: Bool { get }
    /// Whether `element` belongs to the process that draws the lock screen. False when its owner can't be read.
    func isLockScreenField(_ element: FocusedElement) -> Bool
    /// The cheap read right before the paste: only what the focus guards compare (app, element, owner, secure).
    /// Skips role, settable and window title, which the guards never look at.
    func recheck() -> FocusSnapshot
    /// `snapshot()` under one aggregate time budget, for the fallback read between the last guard and the paste.
    func boundedSnapshot(budget: TimeInterval) -> FocusSnapshot
    /// Runs `body` with a shorter bound on each Accessibility call, for reads that sit between the last guard and the paste.
    func prePaste<T>(_ body: () -> T) -> T
}

extension FocusReading {
    func recheck() -> FocusSnapshot { snapshot() }
    func boundedSnapshot(budget: TimeInterval) -> FocusSnapshot { snapshot() }
    func isLockScreenField(_ element: FocusedElement) -> Bool { false }
    func prePaste<T>(_ body: () -> T) -> T { body() }
    func snapshotApplication() -> FocusSnapshot { snapshot() }
    func selectionSnapshot() -> FocusSnapshot { snapshot() }
    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)? { nil }
    func insertionContext(of element: FocusedElement) -> InsertionContext? { nil }
    func pasteStyle(of element: FocusedElement, length: Int?, latin: Bool) -> PasteStyle? { nil }
    func readField(of element: FocusedElement) -> FieldReading { FieldReading() }
    func readField(of element: FocusedElement, plan: FieldReadPlan) -> FieldReading { readField(of: element) }
    func identitySnapshot() -> FocusSnapshot { snapshot() }
    func probe() -> FocusProbe {
        let current = snapshot()
        return FocusProbe(pid: current.pid, element: current.element, isSecure: current.isSecure)
    }
    func detailedSnapshotReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)? { nil }
}

@MainActor
final class AccessibilityFocusReader: FocusReading {
    private let backend: any AccessibilityBackend
    private let timeouts: Timeouts

    /// Where each Accessibility call's timeout, and the end of a time-boxed read, come from. The main-actor reader follows
    /// `deadline` and `cap`; a reader made for a read off the main actor carries its own, so it never touches them.
    struct Timeouts: Sendable {
        var call: @Sendable () -> Float
        var expired: @Sendable () -> Bool

        static let main = Timeouts(
            call: { MainActor.assumeIsolated { AccessibilityFocusReader.callTimeout() } },
            expired: { MainActor.assumeIsolated { AccessibilityFocusReader.deadlinePassed } })

        static func offMain(until end: ContinuousClock.Instant, call: Float) -> Timeouts {
            Timeouts(
                call: { max(0.005, min(call, Float(Self.seconds(ContinuousClock.now.duration(to: end))))) },
                expired: { ContinuousClock.now >= end })
        }

        private static func seconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        }
    }

    init(backend: any AccessibilityBackend = LiveAccessibilityBackend()) {
        self.backend = backend
        self.timeouts = .main
    }

    init(backend: any AccessibilityBackend, timeouts: Timeouts) {
        self.backend = backend
        self.timeouts = timeouts
    }

    /// Upper bound on each Accessibility call, so a hung app cannot stall the main thread (and with it the hotkey tap).
    nonisolated static let messagingTimeout: Float = 0.25
    /// Set while a time-boxed read runs (the menu capture). Each call's timeout shrinks to what's left, so the reads together stay near the budget.
    static var deadline: Date?
    static var deadlinePassed: Bool { deadline.map { $0.timeIntervalSinceNow <= 0 } ?? false }
    /// The bound for reads between the last focus guard and the paste. A slow app costs this much per call, not 250 ms.
    nonisolated static let prePasteTimeout: Float = 0.1
    /// Set inside `prePaste`; tightens `callTimeout()` without ever loosening it.
    static var cap: Float?
    static func callTimeout() -> Float {
        let limit = min(messagingTimeout, cap ?? messagingTimeout)
        guard let deadline else { return limit }
        return max(0.005, min(limit, Float(deadline.timeIntervalSinceNow)))
    }

    func prePaste<T>(_ body: () -> T) -> T {
        let previous = Self.cap
        Self.cap = Self.prePasteTimeout
        defer { Self.cap = previous }
        return body()
    }

    func recheck() -> FocusSnapshot {
        var snapshot = snapshotApplication()
        let lookup = focusedElementLookup(bounded(backend.systemWide()))
        guard let element = lookup.element else {
            snapshot.lookupFailed = lookup.failed
            return snapshot
        }
        let focused = FocusedElement(element)
        snapshot.element = focused
        snapshot.focusedOwnerPID = ownerPID(of: focused)
        if let owner = snapshot.focusedOwnerPID, owner != snapshot.pid {
            snapshot.focusedApplicationPID = applicationPID(ofElement: element)
        }
        let subrole = readString(bounded(element), kAXSubroleAttribute)
        snapshot.subrole = subrole.value
        let secure = secureStatus(bounded(element), subrole: subrole.value)
        snapshot.isSecure = secure.isSecure
        snapshot.secureUnread = !(subrole.ok && secure.readable)
        return snapshot
    }

    /// The whole budget for the fallback read. Each call is also capped by `prePaste`, and none starts once it has passed.
    static let prePasteBudget: TimeInterval = 0.2

    func boundedSnapshot(budget: TimeInterval) -> FocusSnapshot {
        let previous = Self.deadline
        let end = Date().addingTimeInterval(budget)
        Self.deadline = previous.map { min($0, end) } ?? end
        defer { Self.deadline = previous }
        return prePaste { snapshot() }
    }

    var isSecureInputEnabled: Bool { backend.isSecureInputEnabled }

    func snapshotApplication() -> FocusSnapshot {
        let app = backend.frontmostApplication
        return FocusSnapshot(pid: app?.pid, bundleID: app?.bundleID, appName: app?.name)
    }

    func snapshot() -> FocusSnapshot {
        detailedSnapshot(from: snapshotApplication())
    }

    /// The budget for the secure reads of the key-up identity read, which runs on the main actor as the hotkey comes up. It
    /// starts once the focused-element lookup has answered. Each call is also capped by `prePaste`, and none starts once it has passed.
    static let identityBudget: TimeInterval = 0.2

    /// The frontmost app, the focused element and whether it is a secure field: the lookup plus the subrole (and, for a
    /// field that isn't one, the protected-content) read. Not the role, ownership and window title the paste path never
    /// compares. The secure read is what lets a held take released in a password field be recognised as one.
    ///
    /// The lookup runs first at the plain messaging timeout, outside the budget, so a slow app still yields an element.
    /// The secure reads then share one deadline and the tighter per-call bound of `prePaste`. The hotkey release is held
    /// for about 0.25 s plus the budget and one call. A read the budget cut off leaves the status unread, never secure,
    /// so an ordinary take isn't discarded for it.
    func identitySnapshot() -> FocusSnapshot {
        var snapshot = snapshotApplication()
        let lookup = focusedElementLookup(bounded(backend.systemWide()))
        guard let element = lookup.element else {
            snapshot.lookupFailed = lookup.failed
            return snapshot
        }
        snapshot.element = FocusedElement(element)
        snapshot.secureUnread = true
        let previous = Self.deadline
        let end = Date().addingTimeInterval(Self.identityBudget)
        Self.deadline = previous.map { min($0, end) } ?? end
        defer { Self.deadline = previous }
        return prePaste { readSecureStatus(of: element, into: snapshot) }
    }

    private func readSecureStatus(of element: AXUIElement, into base: FocusSnapshot) -> FocusSnapshot {
        var snapshot = base
        if timeouts.expired() { return snapshot }
        let subrole = readString(bounded(element), kAXSubroleAttribute)
        snapshot.subrole = subrole.value
        // An explicit secure subrole is a positive answer whatever else the budget cuts off.
        if subrole.value == kAXSecureTextFieldSubrole as String {
            snapshot.isSecure = true
            snapshot.secureUnread = !subrole.ok
            return snapshot
        }
        if timeouts.expired() { return snapshot }
        let secure = secureStatus(bounded(element), subrole: subrole.value)
        snapshot.isSecure = secure.isSecure
        snapshot.secureUnread = !(subrole.ok && secure.readable)
        return snapshot
    }

    func detailedSnapshotReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)? {
        guard base.pid != nil else { return nil }
        let end = ContinuousClock.now + .seconds(budget)
        let reader = AccessibilityFocusReader(backend: backend, timeouts: .offMain(until: end, call: BrowserURLRead.callTimeout))
        return { reader.detailedSnapshot(from: base) }
    }

    /// `snapshot()` for an already read frontmost app. Touches only the backend and the timeouts, so a reader made for it
    /// can run it off the main actor.
    nonisolated private func detailedSnapshot(from base: FocusSnapshot) -> FocusSnapshot {
        var snapshot = base

        let systemWide = bounded(backend.systemWide())
        let lookup = focusedElementLookup(systemWide)
        guard let element = lookup.element else {
            snapshot.lookupFailed = lookup.failed
            // Once the budget has passed no further call starts, the window title included.
            if let pid = snapshot.pid, !timeouts.expired() {
                let appElement = bounded(backend.application(pid: pid))
                // The window lookup can cross the deadline; its title is then not read.
                if let window = elementValue(appElement, kAXFocusedWindowAttribute), !timeouts.expired() {
                    snapshot.windowTitle = title(of: window)
                }
            }
            return snapshot
        }
        return fill(snapshot, with: element)
    }

    /// The system-wide focused element, saying whether a missing one is an answer (nothing has focus) or a failed lookup.
    nonisolated private func focusedElementLookup(_ systemWide: AXUIElement) -> (element: AXUIElement?, failed: Bool) {
        let (status, value) = backend.copyAttribute(systemWide, kAXFocusedUIElementAttribute)
        switch status {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return (nil, true) }
            return (bounded(value as! AXUIElement), false)
        case .noValue, .attributeUnsupported: return (nil, false)
        default: return (nil, true)
        }
    }

    /// The same read as `snapshot()`, except that when the system-wide focused element is empty it asks the frontmost app
    /// directly. The system-wide element is empty while a status menu tracks, but the app still knows its own focus.
    func selectionSnapshot() -> FocusSnapshot {
        var snapshot = snapshotApplication()
        let systemWide = bounded(backend.systemWide())
        var focused = elementValue(systemWide, kAXFocusedUIElementAttribute)
        if focused == nil, !Self.deadlinePassed, let pid = snapshot.pid {
            focused = elementValue(bounded(backend.application(pid: pid)), kAXFocusedUIElementAttribute)
        }
        guard let element = focused else {
            if !Self.deadlinePassed, let pid = snapshot.pid {
                let appElement = bounded(backend.application(pid: pid))
                if let window = elementValue(appElement, kAXFocusedWindowAttribute), !Self.deadlinePassed {
                    snapshot.windowTitle = title(of: window)
                }
            }
            return snapshot
        }
        return fill(snapshot, with: element)
    }

    nonisolated private func fill(_ base: FocusSnapshot, with element: AXUIElement) -> FocusSnapshot {
        var snapshot = base
        snapshot.element = FocusedElement(element)
        // Unread until the subrole and the protected-content read have both answered. A deadline that passes first leaves
        // it set, and the caller must treat the field as possibly secure. An in-flight call is bounded only by its own
        // per-call messaging timeout; the deadline stops the next one from starting.
        snapshot.secureUnread = true
        snapshot.readsFailed = true
        if timeouts.expired() { return snapshot }
        snapshot.focusedOwnerPID = ownerPID(of: FocusedElement(element))
        if let owner = snapshot.focusedOwnerPID, owner != snapshot.pid, !timeouts.expired() {
            snapshot.focusedApplicationPID = applicationPID(ofElement: element)
        }
        // Each read below re-derives its timeout from what's left of the deadline, and none is issued once it has passed.
        // The caller sees the expired deadline and treats the whole capture as timed out.
        if timeouts.expired() { return snapshot }
        let role = readString(bounded(element), kAXRoleAttribute)
        snapshot.role = role.value
        if timeouts.expired() { return snapshot }
        let subrole = readString(bounded(element), kAXSubroleAttribute)
        snapshot.subrole = subrole.value
        // An explicit secure subrole is a positive answer whatever else the deadline cuts off.
        if subrole.value == kAXSecureTextFieldSubrole as String { snapshot.isSecure = true }
        if timeouts.expired() { return snapshot }
        let secure = secureStatus(bounded(element), subrole: snapshot.subrole)
        snapshot.isSecure = secure.isSecure
        snapshot.readsFailed = !(role.ok && subrole.ok && secure.readable)
        snapshot.secureUnread = !(subrole.ok && secure.readable)
        if timeouts.expired() { return snapshot }
        if snapshot.role == "AXStaticText" { snapshot.isTextSettable = isTextSettable(bounded(element)) }
        if timeouts.expired() { return snapshot }
        snapshot.windowTitle = elementValue(bounded(element), kAXWindowAttribute).flatMap { title(of: bounded($0)) }
        return snapshot
    }

    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)? {
        guard !snapshot.isSecure, !isSecureInputEnabled, WebsiteContext.supports(bundleID: snapshot.bundleID),
            let element = snapshot.element, let pid = snapshot.pid, snapshot.focusedOwnerPID == pid,
            backend.frontmostApplication?.pid == pid
        else { return nil }
        let bundleID = snapshot.bundleID
        return { BrowserURLRead.host(of: element, bundleID: bundleID, timeout: BrowserURLRead.callTimeout) }
    }

    /// The pid of the application whose window holds `element`: its top-level window's parent when that is the
    /// application element, else the window itself. Nil when the ancestry can't be read.
    nonisolated func applicationPID(ofElement element: AXUIElement) -> pid_t? {
        let top = elementValue(bounded(element), kAXTopLevelUIElementAttribute)
        guard let window = top ?? (timeouts.expired() ? nil : elementValue(bounded(element), kAXWindowAttribute)),
            !timeouts.expired()
        else { return nil }
        let owner =
            elementValue(bounded(window), kAXParentAttribute).flatMap {
                stringValue(bounded($0), kAXRoleAttribute) == kAXApplicationRole ? $0 : nil
            } ?? window
        let (status, pid) = backend.pid(of: bounded(owner))
        guard status == .success, pid > 0 else { return nil }
        return pid
    }

    /// Where the process that draws the lock screen runs from. /System is sealed, so no other app can run from there,
    /// whatever bundle ID it takes. `com.apple.SecurityAgent` isn't counted: it also shows ordinary admin prompts.
    nonisolated static let lockScreenExecutable = "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"

    /// By the element's own process: the frontmost app can be a different one.
    func isLockScreenField(_ element: FocusedElement) -> Bool {
        guard let owner = ownerPID(of: element) else { return false }
        return backend.executablePath(of: owner) == Self.lockScreenExecutable
    }

    /// Diagnostic ownership and `isLockScreenField`. Event delivery still uses the frontmost application.
    nonisolated func ownerPID(of element: FocusedElement) -> pid_t? {
        let (status, pid) = backend.pid(of: bounded(element.ref))
        guard status == .success, pid > 0 else { return nil }
        return pid
    }

    /// The character before the insertion point, for `Spacing`. Reads the selected range, then the text just before
    /// it. Ranges count UTF-16 units, so two are read and the last character kept: one alone could be half an emoji.
    /// Falls back to the whole value for apps without `AXStringForRange`. Never call on a secure field.
    /// The selected range, or nil when the element reports none or a negative one. Callers bound the element first.
    nonisolated static func selectedRange(_ ref: AXUIElement) -> NSRange? {
        selectedRange(ref, backend: LiveAccessibilityBackend())
    }

    nonisolated static func selectedRange(_ ref: AXUIElement, backend: any AccessibilityBackend) -> NSRange? {
        let (status, value) = backend.copyAttribute(ref, kAXSelectedTextRangeAttribute)
        guard status == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0,
            range.location <= Self.maxAXOffset, range.length <= Self.maxAXOffset - range.location
        else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor {
        let ref = bounded(element.ref)
        guard let range = Self.selectedRange(ref, backend: backend) else { return .unknown }
        // Terminals such as Ghostty report position 0 wherever the cursor is, so 0 is the start only in an empty field.
        if range.location == 0 { return characterCount(ref) == 0 ? .start : .unknown }

        let length = min(range.location, 2)
        var before = CFRange(location: range.location - length, length: length)
        if let query = AXValueCreate(.cfRange, &before),
            case let (status, text) = backend.copyParameterized(ref, kAXStringForRangeParameterizedAttribute, query),
            status == .success,
            let character = (text as? String)?.last
        {
            return .character(character)
        }

        guard case let (status, raw) = backend.copyAttribute(ref, kAXValueAttribute), status == .success,
            let value = raw as? String
        else { return .unknown }
        let units = value.utf16
        guard range.location <= units.count else { return .unknown }
        let end = units.index(units.startIndex, offsetBy: range.location)
        let start = units.index(end, offsetBy: -length)
        return String(units[start..<end]).flatMap { $0.last }.map(TextBeforeCursor.character) ?? .unknown
    }

    /// How far before the caret the font read looks.
    static let styleWindow = 32
    /// An empty line in a larger size than this is taken for one after a heading, which apps follow with body text.
    static let largestEmptyLineSize = 18.0

    /// A selection gives its first character's font. A caret gives that of the character before it. When that one isn't ASCII,
    /// the last ASCII letter or digit on the line goes first, so a substitute font for a symbol or another script doesn't
    /// take over. At the start of a line it gives the next character's, and on an empty line the newline's. One ranged read, and none past the caret unless
    /// `length` shows a character there, since an app refuses a range past its end. A few characters of the user's text are
    /// held for this call only, never logged or kept: only the font leaves here.
    func pasteStyle(of element: FocusedElement, length: Int?, latin: Bool) -> PasteStyle? {
        let previous = Self.deadline
        let end = Date().addingTimeInterval(Self.prePasteBudget)
        Self.deadline = previous.map { min($0, end) } ?? end
        defer { Self.deadline = previous }
        guard let selection = Self.selectedRange(bounded(element.ref), backend: backend), !timeouts.expired() else { return nil }
        let start = selection.length > 0 ? selection.location : max(0, selection.location - Self.styleWindow)
        let caret = selection.location - start
        let after = selection.length == 0 && (length.map { selection.location < $0 } ?? false)
        var range = CFRange(location: start, length: caret + (after || selection.length > 0 || selection.location == 0 ? 1 : 0))
        guard let query = AXValueCreate(.cfRange, &range),
            case let (status, value) = backend.copyParameterized(
                bounded(element.ref), kAXAttributedStringForRangeParameterizedAttribute, query),
            status == .success, let text = value as? NSAttributedString, text.length == range.length, text.length > 0
        else { return nil }
        let (index, emptyLine) = selection.length > 0 ? (0, false) : Self.styleSource(text.string as NSString, caret: caret, latin: latin)
        guard let font = text.attribute(NSAttributedString.Key("AXFont"), at: index, effectiveRange: nil) as? [String: Any],
            let size = (font["AXFontSize"] as? NSNumber)?.doubleValue, !(emptyLine && size > Self.largestEmptyLineSize)
        else { return nil }
        return PasteStyle(name: font["AXFontName"] as? String, family: font["AXFontFamily"] as? String, size: size)
    }

    /// Which character of `text`, read around a caret at `caret`, the paste takes its font from.
    nonisolated private static func styleSource(_ text: NSString, caret: Int, latin: Bool) -> (index: Int, emptyLine: Bool) {
        func scalar(_ index: Int) -> Unicode.Scalar? { Unicode.Scalar(text.character(at: index)) }
        func isNewline(_ index: Int) -> Bool { scalar(index).map(CharacterSet.newlines.contains) ?? false }
        if caret > 0, !isNewline(caret - 1) {
            var index = caret - 1
            // Substitute fonts only land on what isn't ASCII, and a space after inline code is already in the body font.
            while latin, scalar(caret - 1)?.isASCII != true, index >= 0, !isNewline(index) {
                if let found = scalar(index), found.isASCII, CharacterSet.alphanumerics.contains(found) { return (index, false) }
                index -= 1
            }
            return (caret - 1, false)
        }
        if caret < text.length { return (caret, isNewline(caret)) }
        return (caret - 1, true)
    }

    /// Characters read before and after the cursor. Held only for the one cleanup run; never stored or logged.
    static let contextBefore = 300
    static let contextAfter = 40

    /// Never call on a secure field. A terminal that reports position 0 wherever the cursor is gives nil.
    func insertionContext(of element: FocusedElement) -> InsertionContext? {
        let ref = bounded(element.ref)
        guard let range = Self.selectedRange(ref, backend: backend) else { return nil }
        let count = characterCount(ref)
        if range.location == 0 {
            return count == 0 ? InsertionContext(before: "", after: "") : nil
        }

        let beforeStart = max(0, range.location - Self.contextBefore)
        guard let before = text(of: ref, CFRange(location: beforeStart, length: range.location - beforeStart)) else { return nil }
        var after = ""
        let afterStart = range.location + range.length
        if let count, afterStart < count {
            after = text(of: ref, CFRange(location: afterStart, length: min(Self.contextAfter, count - afterStart))) ?? ""
        }
        return InsertionContext(before: before, after: after)
    }

    func readField(of element: FocusedElement) -> FieldReading {
        let ref = bounded(element.ref)
        return FieldReading(value: stringValue(ref, kAXValueAttribute), length: characterCount(ref), selection: Self.selectedRange(ref, backend: backend))
    }

    /// A field this long or shorter is read whole by the read-back; a longer one only by range.
    static let wholeFieldLimit = 4096
    /// How much text a window keeps either side of the paste site.
    static let windowContext = 200
    /// Largest offset or span read from another app. Anything past it is not a real position, and it keeps the sums below from overflowing.
    nonisolated static let maxAXOffset = Int(Int32.max)
    /// A selection longer than this, being replaced by the paste, leaves no window worth reading.
    static let windowSelectionLimit = 2048

    /// The read-back's field read. The count comes from `AXNumberOfCharacters` alone: copying the value to measure it is
    /// the whole-text read this exists to avoid. A field of known, small length is read whole; a long one or one of
    /// unknown length only by `AXStringForRange` around the paste, and when that can't be had the reading carries no text.
    func readField(of element: FocusedElement, plan: FieldReadPlan) -> FieldReading {
        let ref = bounded(element.ref)
        let selection = Self.selectedRange(ref, backend: backend)
        let count = reportedCharacterCount(ref)
        let windowed: Bool
        if let baseline = plan.baseline {
            windowed = baseline.windowed
        } else {
            windowed = count.map { $0 > Self.wholeFieldLimit } ?? true
        }
        guard windowed else {
            let value = stringValue(ref, kAXValueAttribute)
            return FieldReading(value: value, length: count ?? value?.utf16.count, selection: selection)
        }
        var reading = FieldReading(value: nil, length: count, selection: selection, windowed: true)
        if let baseline = plan.baseline {
            reading.origin = baseline.origin
            guard let was = baseline.selection, was.location != NSNotFound, let before = baseline.value else { return reading }
            let units = (before as NSString).length
            let length = max(0, units - was.length + plan.pasteUnits)
            let range = NSRange(location: baseline.origin, length: length)
            // Short of the end of the field a read that reaches past it fails; without a count the tail is given up.
            let fallback = NSRange(location: baseline.origin, length: max(0, was.location - baseline.origin + plan.pasteUnits))
            reading.value = window(of: ref, range, within: count, fallback: fallback)
            return reading
        }
        guard let selection, selection.location != NSNotFound, selection.length <= Self.windowSelectionLimit else { return reading }
        let start = max(0, selection.location - Self.windowContext)
        let end = selection.location + selection.length + Self.windowContext
        reading.origin = start
        reading.value = window(
            of: ref, NSRange(location: start, length: end - start), within: count,
            fallback: NSRange(location: start, length: selection.location + selection.length - start))
        return reading
    }

    /// The frontmost app, its focused element and whether that is secure: the few reads a correction watch repeats.
    func probe() -> FocusProbe {
        let pid = backend.frontmostApplication?.pid
        guard let element = elementValue(bounded(backend.systemWide()), kAXFocusedUIElementAttribute) else {
            return FocusProbe(pid: pid, element: nil, isSecure: false)
        }
        return FocusProbe(
            pid: pid, element: FocusedElement(element), isSecure: isSecure(element, subrole: stringValue(element, kAXSubroleAttribute))
        )
    }

    /// The element's whole text, or nil when the app doesn't give it as a string. Never call on a secure field.
    func fieldValue(of element: FocusedElement) -> String? {
        stringValue(bounded(element.ref), kAXValueAttribute)
    }

    /// A slice by UTF-16 range from `AXStringForRange` alone, never the whole value. `range` is cut to the field's length
    /// when that is known; when it isn't, a read that fails is tried again as `fallback`.
    private func window(of element: AXUIElement, _ range: NSRange, within count: Int?, fallback: NSRange) -> String? {
        var wanted = range
        if let count { wanted.length = max(0, min(range.length, count - range.location)) }
        if let string = rangedText(of: element, wanted) { return string }
        guard count == nil, fallback != wanted else { return nil }
        return rangedText(of: element, fallback)
    }

    private func rangedText(of element: AXUIElement, _ range: NSRange) -> String? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let query = AXValueCreate(.cfRange, &cfRange),
            case let (status, text) = backend.copyParameterized(element, kAXStringForRangeParameterizedAttribute, query),
            status == .success
        else { return nil }
        return text as? String
    }

    /// A slice by UTF-16 range, from `AXStringForRange` or else the whole value.
    private func text(of element: AXUIElement, _ range: CFRange) -> String? {
        var range = range
        if let query = AXValueCreate(.cfRange, &range),
            case let (status, text) = backend.copyParameterized(element, kAXStringForRangeParameterizedAttribute, query),
            status == .success,
            let string = text as? String
        {
            return string
        }
        guard case let (status, raw) = backend.copyAttribute(element, kAXValueAttribute), status == .success,
            let value = raw as? String
        else { return nil }
        let units = value.utf16
        guard range.location + range.length <= units.count else { return nil }
        let start = units.index(units.startIndex, offsetBy: range.location)
        let end = units.index(start, offsetBy: range.length)
        return String(units[start..<end])
    }

    @discardableResult
    nonisolated private func bounded(_ element: AXUIElement) -> AXUIElement {
        backend.setTimeout(element, timeouts.call())
        return element
    }

    nonisolated private func elementValue(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        let (status, value) = backend.copyAttribute(element, attribute)
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return bounded(value as! AXUIElement)
    }

    /// Like `stringValue`, but says whether the read worked. An app with no value or no such attribute answered; a timeout
    /// or any other error did not.
    nonisolated private func readString(_ element: AXUIElement, _ attribute: String) -> (value: String?, ok: Bool) {
        let (status, value) = backend.copyAttribute(element, attribute)
        switch status {
        case .success: return (value as? String, true)
        case .noValue, .attributeUnsupported: return (nil, true)
        default: return (nil, false)
        }
    }

    nonisolated private func stringValue(_ element: AXUIElement, _ attribute: String) -> String? {
        let (status, value) = backend.copyAttribute(element, attribute)
        guard status == .success else { return nil }
        return value as? String
    }

    nonisolated private func title(of window: AXUIElement) -> String? {
        stringValue(window, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Secure only when the element says so. An element that cannot be read is not treated as secure, or every app
    /// without Accessibility support would lose its dictation.
    func isSecure(_ element: AXUIElement, subrole: String?) -> Bool {
        secureStatus(element, subrole: subrole).isSecure
    }

    /// `readable` is false when the protected-content read failed rather than answering.
    nonisolated func secureStatus(_ element: AXUIElement, subrole: String?) -> (isSecure: Bool, readable: Bool) {
        if subrole == kAXSecureTextFieldSubrole as String { return (true, true) }
        let (status, protected) = backend.copyAttribute(element, NSAccessibility.Attribute.containsProtectedContent.rawValue)
        switch status {
        case .success: return (protected as? Bool ?? false, true)
        case .noValue, .attributeUnsupported: return (false, true)
        default: return (false, false)
        }
    }

    /// Whether the element's value or selected text can be set, which static text never can unless it is a field.
    nonisolated private func isTextSettable(_ element: AXUIElement) -> Bool? {
        var answered = false
        for attribute in [kAXValueAttribute, kAXSelectedTextAttribute] {
            let (status, settable) = backend.isSettable(element, attribute)
            guard status == .success else { continue }
            answered = true
            if settable { return true }
        }
        return answered ? false : nil
    }

    /// The length `AXNumberOfCharacters` reports, in UTF-16 units; nil when the app doesn't.
    private func reportedCharacterCount(_ element: AXUIElement) -> Int? {
        guard case let (status, count) = backend.copyAttribute(element, kAXNumberOfCharactersAttribute), status == .success else {
            return nil
        }
        return count as? Int
    }

    /// The field's length in UTF-16 units, from `AXNumberOfCharacters` or else the value; nil when the app says neither.
    private func characterCount(_ element: AXUIElement) -> Int? {
        if let count = reportedCharacterCount(element) { return count }
        if case let (status, value) = backend.copyAttribute(element, kAXValueAttribute), status == .success,
            let value = value as? String
        {
            return value.utf16.count
        }
        return nil
    }
}

/// The raw Accessibility and workspace calls `AccessibilityFocusReader` makes. The system in the app, a fake in tests,
/// so the reader's role, secure-field and ownership logic runs without Accessibility permission or a real focused app.
protocol AccessibilityBackend: Sendable {
    var frontmostApplication: (pid: pid_t, bundleID: String?, name: String?)? { get }
    var isSecureInputEnabled: Bool { get }
    func systemWide() -> AXUIElement
    func application(pid: pid_t) -> AXUIElement
    func setTimeout(_ element: AXUIElement, _ seconds: Float)
    func copyAttribute(_ element: AXUIElement, _ attribute: String) -> (AXError, CFTypeRef?)
    func copyParameterized(_ element: AXUIElement, _ attribute: String, _ parameter: CFTypeRef) -> (AXError, CFTypeRef?)
    func pid(of element: AXUIElement) -> (AXError, pid_t)
    func isSettable(_ element: AXUIElement, _ attribute: String) -> (AXError, Bool)
    /// The file a process is running from, nil when that can't be read.
    func executablePath(of pid: pid_t) -> String?
}

extension AccessibilityBackend {
    func executablePath(of pid: pid_t) -> String? { nil }
}

struct LiveAccessibilityBackend: AccessibilityBackend {
    var frontmostApplication: (pid: pid_t, bundleID: String?, name: String?)? {
        NSWorkspace.shared.frontmostApplication.map { ($0.processIdentifier, $0.bundleIdentifier, $0.localizedName) }
    }

    var isSecureInputEnabled: Bool { IsSecureEventInputEnabled() }

    func systemWide() -> AXUIElement { AXUIElementCreateSystemWide() }

    func application(pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    func setTimeout(_ element: AXUIElement, _ seconds: Float) { AXUIElementSetMessagingTimeout(element, seconds) }

    func copyAttribute(_ element: AXUIElement, _ attribute: String) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (status, value)
    }

    func copyParameterized(_ element: AXUIElement, _ attribute: String, _ parameter: CFTypeRef) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(element, attribute as CFString, parameter, &value)
        return (status, value)
    }

    func pid(of element: AXUIElement) -> (AXError, pid_t) {
        var pid: pid_t = 0
        let status = AXUIElementGetPid(element, &pid)
        return (status, pid)
    }

    func executablePath(of pid: pid_t) -> String? {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        return length > 0 ? String(decoding: path.prefix(Int(length)), as: UTF8.self) : nil
    }

    func isSettable(_ element: AXUIElement, _ attribute: String) -> (AXError, Bool) {
        var settable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
        return (status, settable.boolValue)
    }
}

/// The page URL read from a browser window's document attribute. Blocking, so callers run it off the main actor under their own
/// budget; every Accessibility call carries its own messaging timeout so a hung browser cannot hold the thread for long.
enum BrowserURLRead {
    /// Per-call Accessibility timeout, in seconds.
    static let callTimeout: Float = 0.15

    static func host(of element: FocusedElement, bundleID: String?, timeout: Float) -> String? {
        AXUIElementSetMessagingTimeout(element.ref, timeout)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element.ref, kAXWindowAttribute as CFString, &window) == .success,
            let window, CFGetTypeID(window) == AXUIElementGetTypeID()
        else { return nil }
        let windowRef = window as! AXUIElement
        AXUIElementSetMessagingTimeout(windowRef, timeout)
        var document: CFTypeRef?
        guard AXUIElementCopyAttributeValue(windowRef, kAXDocumentAttribute as CFString, &document) == .success else { return nil }
        // Apple's AXDocument attribute is a URL string. Missing browser support is a fallback, never a guess.
        return WebsiteContext.host(document: document as? String, bundleID: bundleID)
    }
}
