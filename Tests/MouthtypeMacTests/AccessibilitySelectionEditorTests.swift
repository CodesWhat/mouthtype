import ApplicationServices
import Foundation
import Testing
@testable import MouthtypeMac

@MainActor private final class SelectionFocus: FocusReading {
    var current = FocusSnapshot(
        pid: 100, role: "AXTextArea",
        element: FocusedElement(AXUIElementCreateApplication(100)), focusedOwnerPID: 100)
    var isSecureInputEnabled = false
    func snapshot() -> FocusSnapshot { current }
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor { .unknown }
}

@MainActor private final class MenuTrackingFocus: FocusReading {
    var isSecureInputEnabled = false
    func snapshot() -> FocusSnapshot { FocusSnapshot(pid: 100) }
    func selectionSnapshot() -> FocusSnapshot {
        FocusSnapshot(pid: 100, role: "AXTextArea", element: FocusedElement(AXUIElementCreateApplication(100)), focusedOwnerPID: 100)
    }
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor { .unknown }
}

@MainActor private final class SelectionBoundary {
    let focus = SelectionFocus()
    var range: NSRange? = NSRange(location: 4, length: 9)
    var text: String? = "hi 👩🏽‍💻"
    var rangeReads = 0
    var textReads = 0
    var writes: [(FocusedElement, String)] = []
    var acceptsWrite = true
    var supportsVoiceWrite = false
    var protected = false
    var field: String?
    var movedRanges: [NSRange] = []
    var followsRangeWrites = true
    var events: [String] = []

    func editor() -> AccessibilitySelectionEditor {
        AccessibilitySelectionEditor(
            focus: focus,
            readRange: { element in
                self.rangeReads += 1
                return self.range
            },
            readText: { element in
                self.textReads += 1
                return self.text
            },
            writeText: { element, text in
                self.events.append("write")
                self.writes.append((element, text))
                return self.acceptsWrite
            },
            setTimeout: { _, seconds in
                self.events.append("timeout=\(seconds)")
            },
            readField: { _ in self.field },
            isProtected: { _ in self.protected },
            writeRange: { _, range in
                self.movedRanges.append(range)
                if self.followsRangeWrites { self.range = range }
                return true
            },
            canWrite: { _, _ in self.supportsVoiceWrite })
    }
}

@MainActor @Suite struct AccessibilitySelectionEditorTests {
    @Test func captureReadsTheAppFocusWhenTheSystemWideElementIsEmpty() throws {
        let editor = AccessibilitySelectionEditor(
            focus: MenuTrackingFocus(), readRange: { _ in NSRange(location: 0, length: 5) },
            readText: { _ in "hello" }, writeText: { _, _ in true }, setTimeout: { _, _ in })
        let selected = try editor.capture()
        #expect(selected.text == "hello")
        #expect(selected.pid == 100)
    }

    @Test func unchangedUnicodeSelectionWritesExactlyOnceThroughTheRealAdapter() throws {
        let fixture = SelectionBoundary()
        fixture.range?.length = fixture.text!.utf16.count
        let editor = fixture.editor()
        let selected = try editor.capture()
        #expect(fixture.writes.isEmpty)
        #expect(editor.replace(selected, with: "Hello 👩🏽‍💻"))
        #expect(fixture.writes.count == 1)
        #expect(fixture.writes.first?.0 == selected.element)
        #expect(fixture.writes.first?.1 == "Hello 👩🏽‍💻")
    }

    @Test(arguments: ["field", "app", "range", "text"])
    func changedSelectionAtAcceptNeverCallsTheSetter(change: String) throws {
        let fixture = SelectionBoundary()
        fixture.range?.length = fixture.text!.utf16.count
        let editor = fixture.editor()
        let original = try editor.capture()
        switch change {
        case "field": fixture.focus.current.element = FocusedElement(AXUIElementCreateApplication(101))
        case "app": fixture.focus.current.pid = 101; fixture.focus.current.focusedOwnerPID = 101
        case "range": fixture.range?.location += 1
        default: fixture.text = "Hi 👩🏽‍💻"
        }
        #expect(!editor.replace(original, with: "result"))
        #expect(fixture.writes.isEmpty)
    }

    @Test(arguments: ["secure", "secureInput", "owner", "role", "missingPID", "missingElement"])
    func forbiddenTargetsNeverReadSelectedTextOrCallTheSetter(change: String) throws {
        let fixture = SelectionBoundary()
        fixture.range?.length = fixture.text!.utf16.count
        let editor = fixture.editor()
        let original = try editor.capture()
        let priorRanges = fixture.rangeReads, priorTexts = fixture.textReads
        switch change {
        case "secure": fixture.focus.current.isSecure = true
        case "secureInput": fixture.focus.isSecureInputEnabled = true
        case "owner": fixture.focus.current.focusedOwnerPID = 101
        case "role": fixture.focus.current.role = "AXButton"
        case "missingPID": fixture.focus.current.pid = nil
        default: fixture.focus.current.element = nil
        }
        #expect(!editor.replace(original, with: "result"))
        #expect(fixture.rangeReads == priorRanges && fixture.textReads == priorTexts)
        #expect(fixture.writes.isEmpty)
    }

    @Test(arguments: ["missingRange", "negativeLocation", "emptyRange", "oversizedRange", "missingText", "emptyText", "wrongUTF16"])
    func invalidSelectionDataNeverCallsTheSetter(change: String) {
        let fixture = SelectionBoundary()
        switch change {
        case "missingRange": fixture.range = nil
        case "negativeLocation": fixture.range?.location = -1
        case "emptyRange": fixture.range?.length = 0
        case "oversizedRange": fixture.range?.length = 16_001
        case "missingText": fixture.text = nil
        case "emptyText": fixture.text = ""
        default: fixture.range?.length = fixture.text!.count
        }
        #expect(throws: SelectionCleanupError.self) { try fixture.editor().capture() }
        #expect(fixture.writes.isEmpty)
    }

    @Test func invalidReplacementIsRejectedBeforeReadingAndSetterFailureIsReturned() throws {
        let fixture = SelectionBoundary()
        fixture.range?.length = fixture.text!.utf16.count
        let editor = fixture.editor()
        let original = try editor.capture()
        let reads = fixture.rangeReads
        #expect(!editor.replace(original, with: ""))
        #expect(!editor.replace(original, with: String(repeating: "x", count: 16_001)))
        #expect(fixture.rangeReads == reads && fixture.writes.isEmpty)
        fixture.acceptsWrite = false
        #expect(!editor.replace(original, with: "result"))
        #expect(fixture.writes.count == 1)
    }

    @Test func writeResetsTheShortenedTimeoutBeforeWritingThroughTheOriginalReference() throws {
        let fixture = SelectionBoundary()
        fixture.range?.length = fixture.text!.utf16.count
        let editor = fixture.editor()
        let original = try editor.capture()
        fixture.events = []
        #expect(editor.replace(original, with: "result"))
        #expect(fixture.events == ["timeout=0.0", "write"])
    }

    @Test func aBudgetedCaptureLeavesNoDeadlineBehind() throws {
        let fixture = SelectionBoundary()
        fixture.range?.length = fixture.text!.utf16.count
        let editor = fixture.editor()
        _ = try editor.capture(budget: 5)
        #expect(AccessibilityFocusReader.deadline == nil)
        fixture.range = nil
        #expect(throws: SelectionCleanupError.self) { try editor.capture(budget: 5) }
        #expect(AccessibilityFocusReader.deadline == nil)
        #expect(throws: SelectionCleanupError.timedOut) { try editor.capture(budget: -1) }
        #expect(AccessibilityFocusReader.deadline == nil)
    }
}

@MainActor @Suite struct VoiceEditTargetTests {
    @Test func lastTakeMatchesOnlyAtCaretOrSelectionUsingUTF16() throws {
        let last = "Hi 👩🏽‍💻"
        let field = "Before " + last + " after"
        let expected = NSRange(location: 7, length: last.utf16.count)
        let caret = NSRange(location: NSMaxRange(expected), length: 0)
        let target = VoiceEditTarget.lastTake(last)
        let match = try #require(MenuSelectionRead.voiceSelection(in: field, range: caret, target: target))
        #expect(match.range == expected)
        #expect(match.text == last)
        #expect(MenuSelectionRead.voiceSelection(in: field, range: expected, target: target)?.range == expected)
        #expect(MenuSelectionRead.voiceSelection(in: field, range: NSRange(location: caret.location + 1, length: 0), target: target) == nil)
        #expect(MenuSelectionRead.voiceSelection(in: field, range: NSRange(location: Int.max, length: 1), target: target) == nil)
        #expect(MenuSelectionRead.voiceSelection(in: "Hello", range: NSRange(location: 5, length: 0), target: .lastTake("hello")) == nil)
    }

    @Test func draftRequiresAnEmptyFieldAndZeroCaret() {
        let start = NSRange(location: 0, length: 0)
        #expect(MenuSelectionRead.voiceSelection(in: "", range: start, target: .draft)?.range == start)
        #expect(MenuSelectionRead.voiceSelection(in: " ", range: start, target: .draft) == nil)
        #expect(MenuSelectionRead.voiceSelection(in: "Existing text", range: start, target: .draft) == nil)
        #expect(MenuSelectionRead.voiceSelection(in: "", range: NSRange(location: 1, length: 0), target: .draft) == nil)
    }

    @Test(arguments: ["accepted", "typed", "moved", "protected", "unknown", "readOnly"])
    func draftAtAcceptRequiresTheSameEmptyEditableField(change: String) throws {
        let fixture = SelectionBoundary()
        let caret = NSRange(location: 0, length: 0)
        fixture.range = caret
        fixture.field = ""
        fixture.supportsVoiceWrite = true
        let original = SelectedText(
            pid: 100, element: fixture.focus.current.element, range: caret, text: "", voiceTarget: .draft, capturedRange: caret)
        switch change {
        case "typed": fixture.field = "Other text"
        case "moved": fixture.range?.location = 1
        case "protected": fixture.protected = true
        case "unknown": fixture.field = nil
        case "readOnly": fixture.supportsVoiceWrite = false
        default: break
        }
        let result = fixture.editor().replace(original, with: "New draft")
        #expect(result == (change == "accepted"))
        #expect(fixture.writes.map { $0.1 } == (change == "accepted" ? ["New draft"] : []))
        #expect(fixture.movedRanges.isEmpty)
    }

    @Test(arguments: ["accepted", "stale", "ignoredRange", "failedWrite", "wrongSelection"])
    func lastTakeAtAcceptWritesOnlyTheRecheckedRange(change: String) throws {
        let fixture = SelectionBoundary()
        let expected = NSRange(location: 7, length: 5)
        let caret = NSRange(location: NSMaxRange(expected), length: 0)
        fixture.range = caret
        fixture.field = "Before hello after"
        fixture.text = "hello"
        fixture.supportsVoiceWrite = true
        let original = SelectedText(
            pid: 100, element: fixture.focus.current.element, range: expected, text: "hello",
            voiceTarget: .lastTake("hello"), capturedRange: caret)
        switch change {
        case "stale": fixture.field = "Before HELLO after"
        case "ignoredRange": fixture.followsRangeWrites = false
        case "failedWrite": fixture.acceptsWrite = false
        case "wrongSelection": fixture.text = "HELLO"
        default: break
        }
        let accepted = fixture.editor().replace(original, with: "revised")
        #expect(accepted == (change == "accepted"))
        switch change {
        case "accepted":
            #expect(fixture.writes.map { $0.1 } == ["revised"])
            #expect(fixture.movedRanges == [expected])
        case "failedWrite", "wrongSelection":
            #expect(fixture.writes.count == (change == "failedWrite" ? 1 : 0))
            #expect(fixture.movedRanges == [expected, caret])
        case "ignoredRange":
            #expect(fixture.writes.isEmpty)
            #expect(fixture.movedRanges == [expected])
        default:
            #expect(fixture.writes.isEmpty && fixture.movedRanges.isEmpty)
        }
    }

    @Test func captureRoutesDraftThroughTheOffMainReaderWithoutWriting() async throws {
        let fixture = SelectionBoundary()
        let original = SelectedText(
            pid: 100, element: fixture.focus.current.element, range: NSRange(location: 0, length: 0), text: "",
            voiceTarget: .draft, capturedRange: NSRange(location: 0, length: 0))
        let editor = AccessibilitySelectionEditor(
            focus: fixture.focus, readRange: { _ in nil }, readText: { _ in nil },
            writeText: { _, _ in
                Issue.record("Capture attempted a write")
                return false
            },
            offMainTargetRead: { pid, secureInput, budget, target in
                #expect(pid == 100 && !secureInput && budget == 0.5 && target == .draft)
                return .success(original)
            })
        let captured = try await editor.captureOffMain(target: .draft, budget: 0.5)
        #expect(captured == original)
    }
}
