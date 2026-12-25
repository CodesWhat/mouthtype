import AppKit
import ApplicationServices
import Foundation
import MouthtypeCore
import Testing
@testable import MouthtypeMac

/// Drives `AccessibilityFocusReader` over canned Accessibility answers, so the role, secure-field and ownership reads run
/// without Accessibility permission. Elements are application refs for made-up pids, compared by `CFEqual` as in the app.
private final class FakeAccessibility: AccessibilityBackend, @unchecked Sendable {
    struct Key: Hashable {
        let pid: pid_t
        let attribute: String
    }

    var frontmostApplication: (pid: pid_t, bundleID: String?, name: String?)? = (1000, "com.example.Editor", "Editor")
    var isSecureInputEnabled = false
    var values: [Key: CFTypeRef] = [:]
    var errors: [Key: AXError] = [:]
    var ranged: [Key: String] = [:]
    var attributed: [Key: NSAttributedString] = [:]
    var settable: [Key: Bool] = [:]
    var ownerPids: [pid_t: pid_t] = [:]
    /// Elements whose process can't be read.
    var unreadableOwners: Set<pid_t> = []
    var executablePaths: [pid_t: String] = [:]
    func executablePath(of pid: pid_t) -> String? { executablePaths[pid] }
    /// Every attribute asked for, as `pid:attribute`, and every range asked for by `AXStringForRange`.
    private let lock = NSLock()
    private var asked: [String] = []
    private var rangesAsked: [CFRange] = []
    /// How many ranged reads fail before one answers, as in an app that won't read past its text.
    var rangedFailures = 0
    /// How long a read of each attribute takes, as in an app that stalls on it.
    var delays: [String: TimeInterval] = [:]
    var requested: [String] { lock.withLock { asked } }
    var ranges: [CFRange] { lock.withLock { rangesAsked } }
    func requests(_ attribute: String) -> Int { requested.filter { $0.hasSuffix(":\(attribute)") }.count }

    static func element(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    private func key(_ element: AXUIElement, _ attribute: String) -> Key {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return Key(pid: pid, attribute: attribute)
    }

    func set(_ pid: pid_t, _ attribute: String, _ value: CFTypeRef) { values[Key(pid: pid, attribute: attribute)] = value }

    func systemWide() -> AXUIElement { Self.element(1) }
    func application(pid: pid_t) -> AXUIElement { Self.element(pid) }
    private var timeoutSet: [pid_t: Float] = [:]
    /// The timeout in force for each read, as `pid:attribute`, taken from the last `setTimeout` on that element.
    private var timeoutsUsed: [String: Float] = [:]
    func timeout(of read: String) -> Float? { lock.withLock { timeoutsUsed[read] } }
    func setTimeout(_ element: AXUIElement, _ seconds: Float) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        lock.withLock { timeoutSet[pid] = seconds }
    }

    func copyAttribute(_ element: AXUIElement, _ attribute: String) -> (AXError, CFTypeRef?) {
        let key = key(element, attribute)
        lock.withLock {
            asked.append("\(key.pid):\(attribute)")
            timeoutsUsed["\(key.pid):\(attribute)"] = timeoutSet[key.pid]
        }
        if let delay = delays[attribute] { Thread.sleep(forTimeInterval: delay) }
        if let error = errors[key] { return (error, nil) }
        guard let value = values[key] else { return (.noValue, nil) }
        return (.success, value)
    }

    func copyParameterized(_ element: AXUIElement, _ attribute: String, _ parameter: CFTypeRef) -> (AXError, CFTypeRef?) {
        var range = CFRange()
        if AXValueGetValue(parameter as! AXValue, .cfRange, &range) { lock.withLock { rangesAsked.append(range) } }
        let failing = lock.withLock { () -> Bool in
            guard rangedFailures > 0 else { return false }
            rangedFailures -= 1
            return true
        }
        if failing { return (.illegalArgument, nil) }
        if attribute == kAXAttributedStringForRangeParameterizedAttribute, let text = attributed[key(element, attribute)] {
            // As a text view does, a range past the end is refused.
            guard range.location >= 0, range.location + range.length <= text.length else { return (.illegalArgument, nil) }
            return (.success, text.attributedSubstring(from: NSRange(location: range.location, length: range.length)))
        }
        guard let text = ranged[key(element, attribute)] else { return (.attributeUnsupported, nil) }
        return (.success, text as CFString)
    }

    func pid(of element: AXUIElement) -> (AXError, pid_t) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if unreadableOwners.contains(pid) { return (.cannotComplete, 0) }
        return (.success, ownerPids[pid] ?? pid)
    }

    func isSettable(_ element: AXUIElement, _ attribute: String) -> (AXError, Bool) {
        guard let value = settable[key(element, attribute)] else { return (.attributeUnsupported, false) }
        return (.success, value)
    }
}

private func axRange(_ location: Int, _ length: Int = 0) -> CFTypeRef {
    var range = CFRange(location: location, length: length)
    return AXValueCreate(.cfRange, &range)!
}

@MainActor @Suite struct AccessibilityFocusReaderTests {
    private let field: pid_t = 2000
    private let focused = kAXFocusedUIElementAttribute

    private func make() -> (FakeAccessibility, AccessibilityFocusReader) {
        let fake = FakeAccessibility()
        return (fake, AccessibilityFocusReader(backend: fake))
    }

    private func focus(_ fake: FakeAccessibility, role: String = "AXTextField", subrole: String? = nil) {
        fake.set(1, focused, FakeAccessibility.element(field))
        fake.set(field, kAXRoleAttribute, role as CFString)
        if let subrole { fake.set(field, kAXSubroleAttribute, subrole as CFString) }
    }

    @Test func snapshotWithNoFocusedElementKeepsTheFrontmostApp() {
        let (fake, reader) = make()
        fake.set(1000, kAXFocusedWindowAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXTitleAttribute, "Notes" as CFString)
        let snapshot = reader.snapshot()
        #expect(snapshot.pid == 1000)
        #expect(snapshot.bundleID == "com.example.Editor")
        #expect(snapshot.appName == "Editor")
        #expect(snapshot.element == nil)
        #expect(snapshot.windowTitle == "Notes")
    }

    @Test func snapshotReadsRoleSubroleAndWindowTitle() {
        let (fake, reader) = make()
        focus(fake)
        fake.set(field, kAXWindowAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXTitleAttribute, "Draft" as CFString)
        let snapshot = reader.snapshot()
        #expect(snapshot.role == "AXTextField")
        #expect(snapshot.isSecure == false)
        #expect(snapshot.readsFailed == false)
        #expect(snapshot.windowTitle == "Draft")
        #expect(snapshot.element == FocusedElement(FakeAccessibility.element(field)))
        #expect(snapshot.isConfirmedNormalField)
    }

    @Test func secureSubroleMarksTheFieldSecure() {
        let (fake, reader) = make()
        focus(fake, subrole: kAXSecureTextFieldSubrole as String)
        let snapshot = reader.snapshot()
        #expect(snapshot.isSecure)
        #expect(snapshot.isConfirmedNormalField == false)
    }

    @Test func protectedContentMarksTheFieldSecure() {
        let (fake, reader) = make()
        focus(fake)
        fake.set(field, NSAccessibility.Attribute.containsProtectedContent.rawValue, kCFBooleanTrue)
        #expect(reader.snapshot().isSecure)
    }

    @Test func aFailedReadIsNotTreatedAsSecureButIsFlagged() {
        let (fake, reader) = make()
        focus(fake)
        fake.errors[.init(pid: field, attribute: kAXSubroleAttribute)] = .cannotComplete
        let snapshot = reader.snapshot()
        #expect(snapshot.isSecure == false)
        #expect(snapshot.readsFailed)
        #expect(snapshot.isConfirmedNormalField == false)
    }

    @Test func unsupportedAttributesAreAnswersNotFailures() {
        let (fake, reader) = make()
        focus(fake)
        fake.errors[.init(pid: field, attribute: kAXSubroleAttribute)] = .attributeUnsupported
        #expect(reader.snapshot().readsFailed == false)
    }

    @Test func staticTextIsSettableOnlyWhenTheValueOrSelectionCanBeSet() {
        let (fake, reader) = make()
        focus(fake, role: "AXStaticText")
        #expect(reader.snapshot().isTextSettable == nil)
        fake.settable[.init(pid: field, attribute: kAXValueAttribute)] = false
        #expect(reader.snapshot().isTextSettable == false)
        fake.settable[.init(pid: field, attribute: kAXSelectedTextAttribute)] = true
        let snapshot = reader.snapshot()
        #expect(snapshot.isTextSettable == true)
        #expect(snapshot.isConfirmedNormalField)
    }

    @Test func elementOwnedByAnotherProcessResolvesItsApplicationThroughTheWindow() {
        let (fake, reader) = make()
        focus(fake)
        fake.ownerPids[field] = 4000
        fake.set(field, kAXTopLevelUIElementAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXParentAttribute, FakeAccessibility.element(5000))
        fake.set(5000, kAXRoleAttribute, kAXApplicationRole as CFString)
        let snapshot = reader.snapshot()
        #expect(snapshot.focusedOwnerPID == 4000)
        #expect(snapshot.focusedApplicationPID == 5000)
        #expect(snapshot.focusOwnerDiffersFromFrontmost)
    }

    @Test func ownershipWithoutReadableAncestryIsNotAMismatch() {
        let (fake, reader) = make()
        focus(fake)
        fake.ownerPids[field] = 4000
        let snapshot = reader.snapshot()
        #expect(snapshot.focusedOwnerPID == 4000)
        #expect(snapshot.focusedApplicationPID == nil)
        #expect(snapshot.focusOwnerDiffersFromFrontmost == false)
    }

    @Test func selectionSnapshotAsksTheAppWhenTheSystemWideElementIsEmpty() {
        let (fake, reader) = make()
        fake.set(1000, kAXFocusedUIElementAttribute, FakeAccessibility.element(field))
        fake.set(field, kAXRoleAttribute, "AXTextArea" as CFString)
        #expect(reader.snapshot().element == nil)
        let snapshot = reader.selectionSnapshot()
        #expect(snapshot.element == FocusedElement(FakeAccessibility.element(field)))
        #expect(snapshot.role == "AXTextArea")
    }

    @Test func recheckReadsOnlyWhatTheGuardsCompare() {
        let (fake, reader) = make()
        focus(fake, subrole: kAXSecureTextFieldSubrole as String)
        let snapshot = reader.recheck()
        #expect(snapshot.pid == 1000)
        #expect(snapshot.isSecure)
        #expect(snapshot.role == nil)
        #expect(snapshot.element == FocusedElement(FakeAccessibility.element(field)))
    }

    @Test func recheckWithNoFocusedElementReturnsTheApplication() {
        let (_, reader) = make()
        let snapshot = reader.recheck()
        #expect(snapshot.pid == 1000)
        #expect(snapshot.element == nil)
    }

    @Test(arguments: [AXError.cannotComplete, .apiDisabled, .failure])
    func aFailedFocusedElementLookupIsUnknownNotAbsent(error: AXError) {
        let (fake, reader) = make()
        fake.errors[.init(pid: 1, attribute: focused)] = error
        #expect(reader.recheck().elementLookup == .unknown)
        #expect(reader.snapshot().elementLookup == .unknown)
    }

    @Test func anAnsweredNoFocusedElementIsAbsent() {
        let (_, reader) = make()
        #expect(reader.recheck().elementLookup == .absent)
        #expect(reader.snapshot().elementLookup == .absent)
    }

    @Test func aFocusedElementIsFound() {
        let (fake, reader) = make()
        focus(fake)
        #expect(reader.recheck().elementLookup == .element)
    }

    @Test func aStalledAttributeReadEndsTheBoundedSnapshotWithoutFurtherCalls() {
        let (fake, reader) = make()
        focus(fake)
        fake.ownerPids[field] = 1000
        fake.delays[kAXRoleAttribute] = 0.15
        let snapshot = reader.boundedSnapshot(budget: 0.05)
        #expect(snapshot.element != nil && snapshot.readsFailed)
        // The budget ran out inside the role read, so nothing after it is asked.
        #expect(fake.requests(kAXRoleAttribute) == 1)
        #expect(fake.requests(kAXSubroleAttribute) == 0 && fake.requests(kAXWindowAttribute) == 0)
        #expect(AccessibilityFocusReader.deadline == nil)
    }

    @Test func aSecureSubroleStaysSecureWhenTheBudgetRunsOutAfterItsRead() {
        let (fake, reader) = make()
        focus(fake, subrole: kAXSecureTextFieldSubrole as String)
        fake.ownerPids[field] = 1000
        fake.delays[kAXSubroleAttribute] = 0.15
        let snapshot = reader.boundedSnapshot(budget: 0.05)
        #expect(snapshot.isSecure)
        // The protected-content read never started, so the field is still not fully read.
        #expect(snapshot.secureUnknown && fake.requests(NSAccessibility.Attribute.containsProtectedContent.rawValue) == 0)
    }

    @Test func aSnapshotCutOffByTheBudgetIsSecureUnknown() {
        let (fake, reader) = make()
        focus(fake)
        fake.ownerPids[field] = 1000
        fake.delays[kAXRoleAttribute] = 0.15
        #expect(reader.boundedSnapshot(budget: 0.05).secureUnknown)
        #expect(reader.snapshot().secureUnknown == false)
    }

    @Test func noCallStartsPastTheBudgetNotEvenTheWindowFallback() {
        let (fake, reader) = make()
        fake.set(1000, kAXFocusedWindowAttribute, FakeAccessibility.element(3000))
        fake.delays[kAXFocusedUIElementAttribute] = 0.15
        _ = reader.boundedSnapshot(budget: 0.05)
        #expect(fake.requests(kAXFocusedUIElementAttribute) == 1)
        #expect(fake.requests(kAXFocusedWindowAttribute) == 0)
    }

    @Test func noWindowTitleReadStartsWhenTheWindowLookupCrossedTheBudget() {
        let (fake, reader) = make()
        fake.set(1000, kAXFocusedWindowAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXTitleAttribute, "Window" as NSString)
        fake.delays[kAXFocusedWindowAttribute] = 0.15
        let snapshot = reader.boundedSnapshot(budget: 0.05)
        #expect(fake.requests(kAXFocusedWindowAttribute) == 1)
        #expect(fake.requests(kAXTitleAttribute) == 0)
        #expect(snapshot.windowTitle == nil)
    }

    @Test func theSelectionSnapshotReadsNoWindowTitleWhenTheWindowLookupCrossedTheDeadline() {
        let (fake, reader) = make()
        fake.set(1000, kAXFocusedWindowAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXTitleAttribute, "Window" as NSString)
        fake.delays[kAXFocusedWindowAttribute] = 0.15
        AccessibilityFocusReader.deadline = Date().addingTimeInterval(0.05)
        defer { AccessibilityFocusReader.deadline = nil }
        let snapshot = reader.selectionSnapshot()
        #expect(fake.requests(kAXFocusedWindowAttribute) == 1)
        #expect(fake.requests(kAXTitleAttribute) == 0)
        #expect(snapshot.windowTitle == nil)
    }

    @Test(arguments: [kAXSubroleAttribute, NSAccessibility.Attribute.containsProtectedContent.rawValue])
    func aLightReadWhoseSecureStatusFailedIsSecureUnknown(attribute: String) {
        let (fake, reader) = make()
        focus(fake)
        fake.errors[.init(pid: field, attribute: attribute)] = .cannotComplete
        let snapshot = reader.recheck()
        #expect(snapshot.element != nil && snapshot.secureUnknown)
        #expect(snapshot.isSecure == false)
    }

    @Test func aLightReadThatReadSecureStatusIsKnown() {
        let (fake, reader) = make()
        focus(fake)
        #expect(reader.recheck().secureUnknown == false)
    }

    @Test func secureInputComesFromTheBackend() {
        let (fake, reader) = make()
        #expect(reader.isSecureInputEnabled == false)
        fake.isSecureInputEnabled = true
        #expect(reader.isSecureInputEnabled)
    }

    // MARK: Text reads

    private func element() -> FocusedElement { FocusedElement(FakeAccessibility.element(field)) }

    @Test func textBeforeCursorIsUnknownWithoutARange() {
        let (_, reader) = make()
        #expect(reader.textBeforeCursor(of: element()) == .unknown)
    }

    @Test func cursorAtZeroIsTheStartOnlyInAnEmptyField() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(0))
        fake.set(field, kAXNumberOfCharactersAttribute, 0 as CFNumber)
        #expect(reader.textBeforeCursor(of: element()) == .start)
        fake.set(field, kAXNumberOfCharactersAttribute, 12 as CFNumber)
        #expect(reader.textBeforeCursor(of: element()) == .unknown)
    }

    @Test func textBeforeCursorUsesTheRangeStringWhenTheAppAnswersIt() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(5))
        fake.ranged[.init(pid: field, attribute: kAXStringForRangeParameterizedAttribute)] = "lo"
        #expect(reader.textBeforeCursor(of: element()) == .character("o"))
    }

    @Test func textBeforeCursorFallsBackToTheWholeValue() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(5))
        fake.set(field, kAXValueAttribute, "hello world" as CFString)
        #expect(reader.textBeforeCursor(of: element()) == .character("o"))
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(99))
        #expect(reader.textBeforeCursor(of: element()) == .unknown)
    }

    @Test func insertionContextCutsTextAroundTheCursor() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(5))
        fake.set(field, kAXNumberOfCharactersAttribute, 11 as CFNumber)
        fake.set(field, kAXValueAttribute, "hello world" as CFString)
        #expect(reader.insertionContext(of: element()) == InsertionContext(before: "hello", after: " world"))
    }

    @Test func insertionContextIsEmptyInAnEmptyFieldAndNilWhenTheStartIsUntrustworthy() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(0))
        fake.set(field, kAXNumberOfCharactersAttribute, 0 as CFNumber)
        #expect(reader.insertionContext(of: element()) == InsertionContext(before: "", after: ""))
        fake.set(field, kAXNumberOfCharactersAttribute, 4 as CFNumber)
        #expect(reader.insertionContext(of: element()) == nil)
    }

    @Test func readFieldReportsValueLengthAndSelection() {
        let (fake, reader) = make()
        fake.set(field, kAXValueAttribute, "hello" as CFString)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(1, 2))
        let reading = reader.readField(of: element())
        #expect(reading.value == "hello")
        #expect(reading.length == 5)
        #expect(reading.selection == NSRange(location: 1, length: 2))
        #expect(reading.isComplete)
    }

    @Test func anOutOfBoundsSelectionFromTheAppIsRejectedWithoutOverflow() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(Int.max - 1, 0))
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading.value == nil)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(Int.max / 2 + 1, Int.max / 2 + 1))
        #expect(reader.insertionContext(of: element()) == nil)
    }

    @Test func aNormalSelectionInALargeFieldStillReadsItsWindow() {
        let (fake, reader) = make()
        fake.set(field, kAXNumberOfCharactersAttribute, 5000 as CFNumber)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(10, 0))
        fake.ranged[.init(pid: field, attribute: kAXStringForRangeParameterizedAttribute)] = "window text"
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading.windowed && reading.value == "window text")
    }

    /// Two reads now, not one: the key-up snapshot also reads the element's subrole so `isSecure` is real, which is what lets
    /// a held take released in a password field get the secure discard. A secure subrole answers without the protected-content read.
    @Test func identityReadsOnlyTheAppTheFocusedElementAndItsSecureSubrole() {
        let (fake, reader) = make()
        focus(fake, subrole: kAXSecureTextFieldSubrole as String)
        fake.set(field, kAXWindowAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXTitleAttribute, "Draft" as CFString)
        let identity = reader.identitySnapshot()
        #expect(identity.pid == 1000 && identity.element == FocusedElement(FakeAccessibility.element(field)))
        #expect(identity.role == nil && identity.windowTitle == nil && identity.focusedOwnerPID == nil)
        #expect(identity.isSecure && !identity.secureUnknown)
        #expect(fake.requested == ["1:\(focused)", "\(field):\(kAXSubroleAttribute)"])
    }

    /// Three reads for a field that isn't a secure subrole: the protected-content read is the one that can still say secure.
    @Test func identityReadsProtectedContentWhenTheSubroleIsNotSecure() {
        let (fake, reader) = make()
        focus(fake, subrole: "AXSearchField")
        fake.set(field, NSAccessibility.Attribute.containsProtectedContent.rawValue, kCFBooleanTrue)
        let identity = reader.identitySnapshot()
        #expect(identity.isSecure && identity.subrole == "AXSearchField")
        #expect(
            fake.requested == [
                "1:\(focused)", "\(field):\(kAXSubroleAttribute)",
                "\(field):\(NSAccessibility.Attribute.containsProtectedContent.rawValue)",
            ])
    }

    @Test func identityOfAnOrdinaryFieldIsNotSecure() {
        let (fake, reader) = make()
        focus(fake)
        let identity = reader.identitySnapshot()
        #expect(!identity.isSecure && !identity.secureUnknown)
    }

    @Test func identityStopsReadingOnceItsBudgetIsSpentAndLeavesSecureUnread() {
        let fake = FakeAccessibility()
        let reader = AccessibilityFocusReader(
            backend: fake,
            timeouts: .init(
                call: AccessibilityFocusReader.Timeouts.main.call,
                expired: {
                    MainActor.assumeIsolated {
                        #expect(AccessibilityFocusReader.deadline != nil)
                        return fake.requests(kAXSubroleAttribute) > 0
                    }
                }))
        focus(fake, subrole: "AXTextField")
        fake.set(field, NSAccessibility.Attribute.containsProtectedContent.rawValue, kCFBooleanTrue)
        let identity = reader.identitySnapshot()
        #expect(identity.element != nil && !identity.isSecure && identity.secureUnknown)
        #expect(fake.requests(NSAccessibility.Attribute.containsProtectedContent.rawValue) == 0)
        #expect(fake.requested == ["1:\(focused)", "\(field):\(kAXSubroleAttribute)"])
        // The shared deadline is put back for the next read.
        #expect(AccessibilityFocusReader.deadline == nil)
    }

    /// The lookup is the read that decides whether the element is known at all, so it keeps the plain 0.25 s timeout; only
    /// the secure reads that follow run under the 0.1 s pre-paste cap.
    @Test func identityLooksUpTheFocusedElementAtTheMessagingTimeoutAndReadsSubroleUnderThePrePasteCap() {
        let (fake, reader) = make()
        focus(fake, subrole: "AXTextField")
        _ = reader.identitySnapshot()
        #expect(fake.timeout(of: "1:\(focused)") == AccessibilityFocusReader.messagingTimeout)
        let subroleTimeout = fake.timeout(of: "\(field):\(kAXSubroleAttribute)")
        #expect(subroleTimeout != nil && subroleTimeout! <= AccessibilityFocusReader.prePasteTimeout)
        #expect(AccessibilityFocusReader.cap == nil && AccessibilityFocusReader.deadline == nil)
    }

    @Test func aSlowFocusedElementLookupStillYieldsTheElementAndReadsTheSecureStatus() {
        let (fake, reader) = make()
        focus(fake, subrole: kAXSecureTextFieldSubrole as String)
        fake.delays[focused] = AccessibilityFocusReader.identityBudget + 0.05
        let identity = reader.identitySnapshot()
        #expect(identity.element != nil && identity.isSecure && !identity.secureUnknown)
    }

    @Test func identityWithAFailedSecureReadIsUnreadNotSecure() {
        let (fake, reader) = make()
        focus(fake)
        fake.errors[.init(pid: field, attribute: kAXSubroleAttribute)] = .cannotComplete
        let identity = reader.identitySnapshot()
        #expect(!identity.isSecure && identity.secureUnknown)
    }

    @Test(arguments: [(AXError.cannotComplete, true), (AXError.noValue, false)])
    func identitySaysWhetherAMissingElementWasAnAnswer(error: AXError, failed: Bool) {
        let (fake, reader) = make()
        fake.errors[.init(pid: 1, attribute: focused)] = error
        let identity = reader.identitySnapshot()
        #expect(identity.element == nil && identity.lookupFailed == failed)
    }

    @Test func probeAsksForNoRoleOwnerOrWindowTitle() {
        let (fake, reader) = make()
        focus(fake)
        fake.set(field, kAXWindowAttribute, FakeAccessibility.element(3000))
        let probe = reader.probe()
        #expect(probe.pid == 1000 && probe.element == FocusedElement(FakeAccessibility.element(field)) && !probe.isSecure)
        #expect(fake.requests(kAXRoleAttribute) == 0 && fake.requests(kAXWindowAttribute) == 0 && fake.requests(kAXTitleAttribute) == 0)
    }

    @Test func theDetailedReaderRunsOffTheMainActorAndReadsWhatSnapshotReads() async throws {
        let (fake, reader) = make()
        focus(fake, subrole: "AXSearchField")
        fake.set(field, kAXWindowAttribute, FakeAccessibility.element(3000))
        fake.set(3000, kAXTitleAttribute, "Draft" as CFString)
        let expected = reader.snapshot()
        let read = try #require(reader.detailedSnapshotReader(for: reader.snapshotApplication(), budget: 5))
        let detailed = try #require(await Task.detached { read() }.value)
        #expect(detailed.pid == expected.pid && detailed.element == expected.element)
        #expect(detailed.role == "AXTextField" && detailed.subrole == "AXSearchField" && detailed.windowTitle == "Draft")
        #expect(detailed.readsFailed == false && detailed.isSecure == false && detailed.focusedOwnerPID == expected.focusedOwnerPID)
    }

    @Test func theDetailedReaderIssuesNoCallOncePastItsBudget() async throws {
        let (fake, reader) = make()
        focus(fake)
        let read = try #require(reader.detailedSnapshotReader(for: reader.snapshotApplication(), budget: 0))
        let detailed = try #require(await Task.detached { read() }.value)
        #expect(detailed.pid == 1000 && detailed.readsFailed)
        #expect(detailed.role == nil && detailed.windowTitle == nil)
        #expect(fake.requests(kAXRoleAttribute) == 0 && fake.requests(kAXSubroleAttribute) == 0 && fake.requests(kAXTitleAttribute) == 0)
    }

    @Test func aSmallFieldIsReadWholeWithOneValueRequest() {
        let (fake, reader) = make()
        fake.set(field, kAXValueAttribute, "hello world" as CFString)
        fake.set(field, kAXNumberOfCharactersAttribute, 11 as CFNumber)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(5))
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading == FieldReading(value: "hello world", length: 11, selection: NSRange(location: 5, length: 0)))
        #expect(!reading.windowed && fake.requests(kAXValueAttribute) == 1)
    }

    @Test func aLargeFieldIsReadByRangeAroundTheCaretAndNeverWhole() {
        let (fake, reader) = make()
        fake.set(field, kAXValueAttribute, "never read" as CFString)
        fake.set(field, kAXNumberOfCharactersAttribute, 1_000_000 as CFNumber)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(5000, 3))
        fake.ranged[.init(pid: field, attribute: kAXStringForRangeParameterizedAttribute)] = "window text"
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading.windowed && reading.origin == 4800 && reading.value == "window text")
        #expect(reading.length == 1_000_000 && reading.selection == NSRange(location: 5000, length: 3))
        #expect(fake.ranges.map { NSRange(location: $0.location, length: $0.length) } == [NSRange(location: 4800, length: 403)])
        #expect(fake.requests(kAXValueAttribute) == 0)
        // The read after the paste starts where that one did and is as long as the paste leaves the window.
        let after = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: reading))
        #expect(after.windowed && after.origin == 4800)
        #expect(fake.ranges.last.map { NSRange(location: $0.location, length: $0.length) } == NSRange(location: 4800, length: 11 - 3 + 6))
        #expect(fake.requests(kAXValueAttribute) == 0)
    }

    @Test func aFieldWithNoCountIsReadByRangeAndRetriesWithoutTheTailWhenTheReadReachesPastTheEnd() {
        let (fake, reader) = make()
        fake.set(field, kAXValueAttribute, "never read" as CFString)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(300))
        fake.ranged[.init(pid: field, attribute: kAXStringForRangeParameterizedAttribute)] = "head"
        fake.rangedFailures = 1
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading.windowed && reading.length == nil && reading.value == "head" && reading.origin == 100)
        let asked = fake.ranges.map { NSRange(location: $0.location, length: $0.length) }
        #expect(asked == [NSRange(location: 100, length: 400), NSRange(location: 100, length: 200)])
        #expect(fake.requests(kAXValueAttribute) == 0)
    }

    @Test func aFieldThatCannotBeReadByRangeGivesNoTextAndNoWholeValueRead() {
        let (fake, reader) = make()
        fake.set(field, kAXValueAttribute, "never read" as CFString)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(10))
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading.windowed && reading.value == nil && reading.length == nil)
        #expect(fake.requests(kAXValueAttribute) == 0)
    }

    @Test func aSelectionTooLongToWindowGivesNoText() {
        let (fake, reader) = make()
        fake.set(field, kAXNumberOfCharactersAttribute, 100_000 as CFNumber)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(10, 50_000))
        let reading = reader.readField(of: element(), plan: FieldReadPlan(pasteUnits: 6, baseline: nil))
        #expect(reading.windowed && reading.value == nil && reading.length == 100_000)
        #expect(fake.ranges.isEmpty)
    }

    @Test func websiteHostReaderStandsDownUnderSecureInput() {
        let (fake, reader) = make()
        focus(fake)
        var snapshot = reader.snapshot()
        snapshot.pid = 2000
        snapshot.bundleID = "com.apple.Safari"
        fake.isSecureInputEnabled = true
        #expect(reader.websiteHostReader(for: snapshot) == nil)
    }

    // MARK: The font at the insertion point

    /// Each run is its words and the family and size they are in.
    private static func document(_ runs: [(String, String, Double)]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (words, family, size) in runs {
            let font: [String: Any] = ["AXFontName": family, "AXFontFamily": family, "AXFontSize": size]
            out.append(NSAttributedString(string: words, attributes: [.init("AXFont"): font]))
        }
        return out
    }

    private func style(
        _ runs: [(String, String, Double)], at location: Int, selected: Int = 0, length: Int? = nil, knowsLength: Bool = true,
        latin: Bool = true
    ) -> (PasteStyle?, [CFRange]) {
        let (fake, reader) = make()
        let text = Self.document(runs)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(location, selected))
        fake.attributed[.init(pid: field, attribute: kAXAttributedStringForRangeParameterizedAttribute)] = text
        let style = reader.pasteStyle(
            of: FocusedElement(FakeAccessibility.element(field)), length: knowsLength ? (length ?? text.length) : nil, latin: latin)
        return (style, fake.ranges)
    }

    private static func expected(_ family: String, _ size: Double) -> PasteStyle? {
        PasteStyle(name: family, family: family, size: size)
    }

    @Test func aSelectionGivesItsFirstCharactersFont() {
        let (style, ranges) = style([("ab", "Menlo", 15), ("cd", "Georgia", 13)], at: 2, selected: 2)
        #expect(style == Self.expected("Georgia", 13))
        #expect(ranges.map(\.location) == [2] && ranges.map(\.length) == [1])
    }

    @Test(arguments: [("世界", "STSongti-SC-Regular"), ("✓", "ZapfDingbatsITC"), (" 한", "AppleMyungjo"), ("🎉", "Georgia")])
    func midLineTheLastLatinLetterOrDigitGivesTheFont(tail: String, family: String) {
        let runs = [("Room 4", "Menlo", 15.0), (tail, family, 15.0)]
        let end = 6 + (tail as NSString).length
        #expect(style(runs, at: end).0 == Self.expected("Menlo", 15))
        // Text that is mostly not Latin takes the character before the caret.
        #expect(style(runs, at: end, latin: false).0 == Self.expected(family, 15))
    }

    /// An ASCII character before the caret is in the font that was being typed in, the space after inline code included.
    @Test(arguments: [("ls", " "), ("ls", ", "), ("x", ".")])
    func anASCIICharacterBeforeTheCaretGivesItsOwnFont(code: String, tail: String) {
        let runs = [("run ", "Georgia", 14.0), (code, "Menlo", 14.0), (tail, "Georgia", 14.0)]
        #expect(style(runs, at: 4 + (code + tail).utf16.count).0 == Self.expected("Georgia", 14))
    }

    @Test func theLookBackStaysOnTheCurrentLineAndInTheWindow() {
        #expect(style([("abc\n", "Menlo", 15), ("✓", "Georgia", 14)], at: 5).0 == Self.expected("Georgia", 14))
        let (far, ranges) = style([("a", "Menlo", 15), (String(repeating: "·", count: 40), "Georgia", 14)], at: 41)
        #expect(far == Self.expected("Georgia", 14))
        #expect(ranges.map(\.location) == [9] && ranges.map(\.length) == [32])
    }

    @Test(arguments: [0, 6]) func atTheStartOfALineTheNextCharacterGivesTheFont(location: Int) {
        let runs = location == 0 ? [("body", "Georgia", 14.0)] : [("Title\n", "Menlo", 28.0), ("body", "Georgia", 14.0)]
        let (style, ranges) = style(runs, at: location)
        #expect(style == Self.expected("Georgia", 14))
        #expect(ranges.map { $0.location + $0.length } == [location + 1])
    }

    /// A 28 point title, Return, then a paste.
    @Test func anEmptyLineAfterAHeadingHasNoStyle() {
        #expect(style([("Title\n", "Menlo", 28)], at: 6).0 == nil)
        // In the middle of the note, the empty line has its own newline after the caret.
        #expect(style([("Title\n", "Menlo", 28), ("\n", "Menlo", 28), ("body", "Georgia", 14)], at: 6).0 == nil)
    }

    @Test func anEmptyLineTakesItsNewlinesFont() {
        #expect(style([("body\n", "Georgia", 18)], at: 5).0 == Self.expected("Georgia", 18))
        #expect(style([("Title\n", "Menlo", 28), ("\n", "Georgia", 14), ("x", "Menlo", 12)], at: 6).0 == Self.expected("Georgia", 14))
    }

    /// Nothing past the caret is asked for without a length that shows it is there, so the end of the text is never refused.
    @Test func withoutALengthNothingPastTheCaretIsAsked() {
        let runs = [("one\n", "Menlo", 15.0), ("two", "Georgia", 14.0)]
        for location in [4, 7] {
            let (_, ranges) = style(runs, at: location, knowsLength: false)
            #expect(ranges.map { $0.location + $0.length } == [location])
        }
        #expect(style(runs, at: 4, knowsLength: false).0 == Self.expected("Menlo", 15))
    }

    /// An app whose count runs past what it will read gets one refused call and no second try.
    @Test func aRefusedRangeIsNoStyleAndIsNotRetried() {
        let (style, ranges) = style([("abc", "Menlo", 15)], at: 3, length: 4)
        #expect(style == nil && ranges.count == 1)
    }

    @Test func noRangeNoAttributedStringOrNoFontIsNoStyle() {
        let element = FocusedElement(FakeAccessibility.element(field))
        let key = FakeAccessibility.Key(pid: field, attribute: kAXAttributedStringForRangeParameterizedAttribute)
        let (fake, reader) = make()
        fake.attributed[key] = Self.document([("x", "Menlo", 15)])
        #expect(reader.pasteStyle(of: element, length: 1, latin: true) == nil)
        #expect(fake.ranges.isEmpty)
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(0))
        fake.attributed[key] = nil
        #expect(reader.pasteStyle(of: element, length: 0, latin: true) == nil)
        fake.attributed[key] = NSAttributedString()
        #expect(reader.pasteStyle(of: element, length: 0, latin: true) == nil)
        fake.attributed[key] = NSAttributedString(string: "x")
        #expect(reader.pasteStyle(of: element, length: 1, latin: true) == nil)
    }

    @Test func aSlowFieldGetsNoFurtherCallOnceTheBudgetHasPassed() {
        let (fake, reader) = make()
        fake.set(field, kAXSelectedTextRangeAttribute, axRange(1))
        fake.attributed[.init(pid: field, attribute: kAXAttributedStringForRangeParameterizedAttribute)] =
            Self.document([("x", "Menlo", 15)])
        fake.delays[kAXSelectedTextRangeAttribute] = AccessibilityFocusReader.prePasteBudget + 0.05
        let element = FocusedElement(FakeAccessibility.element(field))
        #expect(reader.prePaste { reader.pasteStyle(of: element, length: 1, latin: true) } == nil)
        #expect(fake.ranges.isEmpty)
        #expect(
            (fake.timeout(of: "\(field):\(kAXSelectedTextRangeAttribute)") ?? .infinity) <= AccessibilityFocusReader.prePasteTimeout)
        #expect(AccessibilityFocusReader.deadline == nil)
    }
}

@MainActor @Suite struct LockScreenFieldTests {
    private static let element: pid_t = 42
    private static let owner: pid_t = 77

    private func answer(_ fake: FakeAccessibility) -> Bool {
        AccessibilityFocusReader(backend: fake).isLockScreenField(FocusedElement(FakeAccessibility.element(Self.element)))
    }

    /// The element's own process decides, whatever is frontmost, and by where it runs from, not by its bundle ID.
    @Test(
        arguments: [
            ("/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow", true),
            ("/Applications/loginwindow.app/Contents/MacOS/loginwindow", false),
            ("/Users/x/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow", false),
            ("/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent", false),
            (nil, false),
        ] as [(String?, Bool)])
    func onlyTheLockScreensOwnExecutableCounts(path: String?, isLockScreen: Bool) {
        let fake = FakeAccessibility()
        fake.ownerPids[Self.element] = Self.owner
        fake.executablePaths[Self.owner] = path
        #expect(answer(fake) == isLockScreen)
    }

    @Test func anElementWhoseOwnerCantBeReadIsNotTheLockScreens() {
        let fake = FakeAccessibility()
        fake.executablePaths[Self.element] = AccessibilityFocusReader.lockScreenExecutable
        fake.unreadableOwners = [Self.element]
        #expect(!answer(fake))
    }

    @Test func theSystemReadsAProcessesExecutable() throws {
        let backend = LiveAccessibilityBackend()
        let own = try #require(backend.executablePath(of: getpid()))
        #expect(own.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: own))
        #expect(backend.executablePath(of: -1) == nil)
    }
}
