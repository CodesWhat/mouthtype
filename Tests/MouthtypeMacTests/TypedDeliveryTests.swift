import ApplicationServices
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

// MARK: - Chunking

@Suite struct TypedChunksTests {
    private func units(_ piece: TypedPiece) -> Int {
        if case let .text(chunk) = piece { chunk.utf16.count } else { 0 }
    }

    private func joined(_ pieces: [TypedPiece]) -> String {
        pieces.map { piece -> String in
            switch piece {
            case let .text(chunk): chunk
            case .newline: "\n"
            }
        }.joined()
    }

    @Test func shortTextIsOneChunk() {
        #expect(TypedChunks.pieces("hello") == [.text("hello")])
    }

    @Test func emptyTextHasNoPieces() {
        #expect(TypedChunks.pieces("").isEmpty)
    }

    @Test func eachChunkHoldsAtMostTwentyUnits() {
        let text = String(repeating: "abcdefghij", count: 7)
        let pieces = TypedChunks.pieces(text)
        #expect(pieces.map(units) == [20, 20, 20, 10])
        #expect(joined(pieces) == text)
    }

    @Test func aSurrogatePairIsNeverSplit() {
        // 19 units, then a 2-unit emoji: it can't fit in the 20th slot, so it starts the next chunk.
        let text = String(repeating: "a", count: 19) + "😀" + "b"
        let pieces = TypedChunks.pieces(text)
        #expect(pieces == [.text(String(repeating: "a", count: 19)), .text("😀b")])
        for case let .text(chunk) in pieces { #expect(String(utf16CodeUnits: Array(chunk.utf16), count: chunk.utf16.count) == chunk) }
    }

    @Test func combiningMarksStayWithTheirBase() {
        // "e" plus a combining acute is one grapheme of 2 units.
        let accented = "e\u{0301}"
        let text = String(repeating: "a", count: 19) + accented
        let pieces = TypedChunks.pieces(text)
        #expect(pieces == [.text(String(repeating: "a", count: 19)), .text(accented)])
    }

    @Test func aZeroWidthJoinerEmojiSequenceStaysWhole() {
        let family = "👨‍👩‍👧‍👦"
        #expect(family.utf16.count == 11)
        let text = family + family + family
        let pieces = TypedChunks.pieces(text)
        #expect(pieces == [.text(family), .text(family), .text(family)])
    }

    @Test func aFlagIsOneGrapheme() {
        let flag = "🇺🇸"
        let text = String(repeating: "a", count: 17) + flag
        #expect(TypedChunks.pieces(text) == [.text(String(repeating: "a", count: 17)), .text(flag)])
    }

    @Test func everyChunkRoundTripsAsWholeGraphemes() {
        let text = "Café 😀 naïve 👍🏽 日本語 e\u{0301}e\u{0301}e\u{0301} 🇯🇵🇫🇷 done"
        let pieces = TypedChunks.pieces(text)
        #expect(joined(pieces) == text)
        for piece in pieces {
            guard case let .text(chunk) = piece else { continue }
            #expect(chunk.utf16.count <= 20)
            #expect(String(decoding: Array(chunk.utf16), as: UTF16.self) == chunk)
        }
        // No grapheme was cut: re-splitting the pieces' characters gives the same characters.
        let characters = pieces.flatMap { piece -> [Character] in
            if case let .text(chunk) = piece { Array(chunk) } else { [] }
        }
        #expect(String(characters) == text)
    }

    @Test func aGraphemeLongerThanTheLimitIsCutBetweenScalarsNotSurrogates() {
        let stack = "a" + String(repeating: "\u{0301}", count: 30)
        let pieces = TypedChunks.pieces(stack)
        #expect(joined(pieces) == stack)
        for piece in pieces {
            guard case let .text(chunk) = piece else { continue }
            #expect(chunk.utf16.count <= 20)
        }
        let emoji = String(repeating: "😀\u{200D}", count: 12)
        for piece in TypedChunks.pieces(emoji) {
            guard case let .text(chunk) = piece else { continue }
            #expect(chunk.utf16.count <= 20)
            #expect(String(decoding: Array(chunk.utf16), as: UTF16.self) == chunk)
        }
    }

    @Test func segmentRangesCoverTheOriginalSoEverySuffixIsExact() {
        let text = "Café 😀 one\r\ntwo\rthree 👨‍👩‍👧‍👦 e\u{0301}e\u{0301} " + String(repeating: "x", count: 45) + "\nend"
        let segments = TypedChunks.segments(text)
        #expect(segments.map(\.piece) == TypedChunks.pieces(text))
        var cursor = text.startIndex
        for segment in segments {
            #expect(segment.range.lowerBound == cursor)
            cursor = segment.range.upperBound
            if case let .text(chunk) = segment.piece { #expect(String(text[segment.range]) == chunk) }
            if case .newline = segment.piece { #expect(text[segment.range].allSatisfy { $0.isNewline }) }
        }
        #expect(cursor == text.endIndex)
        #expect(text[segments[0].range.lowerBound...] == text[...])
    }

    @Test func aCRLFRangeIsKeptWhole() {
        let segments = TypedChunks.segments("a\r\nb")
        #expect(segments.count == 3)
        #expect(segments[1].piece == .newline)
        #expect("a\r\nb"[segments[1].range] == "\r\n")
    }

    @Test func newlinesBecomeReturnPieces() {
        #expect(TypedChunks.pieces("one\ntwo") == [.text("one"), .newline, .text("two")])
        #expect(TypedChunks.pieces("one\r\ntwo") == [.text("one"), .newline, .text("two")])
        #expect(TypedChunks.pieces("one\rtwo") == [.text("one"), .newline, .text("two")])
        #expect(TypedChunks.pieces("a\n\nb") == [.text("a"), .newline, .newline, .text("b")])
        #expect(TypedChunks.pieces("\nstart") == [.newline, .text("start")])
        #expect(TypedChunks.pieces("end\n") == [.text("end"), .newline])
    }

    @Test func aNewlineEndsTheChunkBeforeIt() {
        let text = String(repeating: "a", count: 15) + "\n" + String(repeating: "b", count: 15)
        #expect(TypedChunks.pieces(text) == [.text(String(repeating: "a", count: 15)), .newline, .text(String(repeating: "b", count: 15))])
    }
}

// MARK: - The event poster

@MainActor
@Suite struct TypedEventPosterTests {
    @Test func textEventsCarryTheUnicodeStringAndNoModifiers() {
        var events: [(CGEvent, pid_t)] = []
        let poster = SystemPasteEventPoster(stamp: 42, post: { events.append(($0, $1)) })
        #expect(poster.postText("Hi 😀", targetPID: 123))
        #expect(events.count == 2)
        #expect(events.map(\.1) == [123, 123])
        #expect(events.map { $0.0.type } == [.keyDown, .keyUp])
        for (event, _) in events {
            var length = 0
            var buffer = [UniChar](repeating: 0, count: 20)
            event.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &length, unicodeString: &buffer)
            #expect(String(decoding: buffer.prefix(length), as: UTF16.self) == "Hi 😀")
            #expect(event.flags.isEmpty)
            #expect(event.getIntegerValueField(.eventSourceUserData) == 42)
        }
    }

    @Test func everyEventSetsItsFlagsExplicitlyAndUsesKeyCodeZeroForText() throws {
        var events: [(CGEvent, pid_t)] = []
        let poster = SystemPasteEventPoster(stamp: 7, post: { events.append(($0, $1)) })
        #expect(poster.postText("abc", targetPID: 1))
        #expect(poster.postShiftReturn(targetPID: 1))
        #expect(poster.postReturn(targetPID: 1))
        try #require(events.count == 6)
        for (event, _) in events[0..<2] {
            #expect(event.flags.isEmpty)
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 0)
        }
        for (event, _) in events[2..<4] {
            #expect(event.flags == .maskShift)
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 0x24)
        }
        for (event, _) in events[4..<6] { #expect(event.flags.isEmpty) }
        #expect(SystemPasteEventPoster.textKeyCode == 0)
    }

    @Test func noDestinationOrNoTextPostsNothing() {
        var count = 0
        let poster = SystemPasteEventPoster(stamp: 1, post: { _, _ in count += 1 })
        #expect(!poster.postText("x", targetPID: nil))
        #expect(!poster.postText("", targetPID: 5))
        #expect(count == 0)
    }
}

// MARK: - Fakes

@MainActor
private final class RecordingPasteboard: PasteboardAccess {
    var changeCount = 0
    var touches = 0
    func snapshot() -> PasteboardSnapshot { touches += 1; return PasteboardSnapshot(items: []) }
    func snapshot(limits: PasteboardSnapshotLimits) async -> PasteboardSnapshotOutcome {
        touches += 1
        return .snapshot(PasteboardSnapshot(items: []))
    }
    func restore(_ snapshot: PasteboardSnapshot) { touches += 1 }
    func write(_ text: String, markers: [String]) { touches += 1 }
    func writePromise(_ text: String, markers: [String], onRead: @escaping @Sendable () -> Void) { touches += 1 }
    func writePromise(_ formatted: FormattedPaste, markers: [String], onRead: @escaping @Sendable () -> Void) { touches += 1 }
}

@MainActor
private final class TypingPoster: PasteEventPosting {
    enum Event: Equatable { case text(String), returnKey, shiftReturn }
    var events: [Event] = []
    var pastes = 0
    var pids: [pid_t?] = []
    /// Runs after each event, with how many have been posted.
    var afterEvent: ((Int) -> Void)?
    var failFrom: Int?

    func postPaste(keyCode: CGKeyCode, targetPID: pid_t?) -> Bool { pastes += 1; return true }

    func postReturn(chord: SendChord, targetPID: pid_t?) -> Bool {
        if let failFrom, events.count >= failFrom { return false }
        pids.append(targetPID)
        events.append(.returnKey)
        afterEvent?(events.count)
        return true
    }

    func postShiftReturn(targetPID: pid_t?) -> Bool {
        if let failFrom, events.count >= failFrom { return false }
        pids.append(targetPID)
        events.append(.shiftReturn)
        afterEvent?(events.count)
        return true
    }

    func postText(_ text: String, targetPID: pid_t?) -> Bool {
        if let failFrom, events.count >= failFrom { return false }
        pids.append(targetPID)
        events.append(.text(text))
        afterEvent?(events.count)
        return true
    }

    var typed: String {
        events.map { event -> String in
            switch event {
            case let .text(chunk): chunk
            case .returnKey, .shiftReturn: "\n"
            }
        }.joined()
    }
}

@MainActor
private final class FixedKeys: PasteKeyResolving {
    func pasteKeyCode() -> CGKeyCode? { 9 }
}

@MainActor
private final class TypingFocus: FocusReading {
    var current: FocusSnapshot
    var before: TextBeforeCursor = .unknown
    var isSecureInputEnabled = false
    var rechecks = 0
    init(_ current: FocusSnapshot) { self.current = current }
    func snapshot() -> FocusSnapshot {
        onSnapshot?()
        return current
    }

    func recheck() -> FocusSnapshot {
        rechecks += 1
        onRecheck?()
        return recheckQueue.isEmpty ? current : recheckQueue.removeFirst()
    }
    var onSnapshot: (() -> Void)?
    var onRecheck: (() -> Void)?
    var lockScreenElements: [FocusedElement] = []
    func isLockScreenField(_ element: FocusedElement) -> Bool { lockScreenElements.contains(element) }
    /// What the next rechecks answer, first to last, before falling back to `current`.
    var recheckQueue: [FocusSnapshot] = []
    var afterBeforeRead: (() -> Void)?
    func textBeforeCursor(of element: FocusedElement) -> TextBeforeCursor {
        afterBeforeRead?()
        return before
    }
}

@MainActor
private final class Ticker {
    var instant = ContinuousClock.now
    var sleeps: [TimeInterval] = []
}

private func axElement(_ pid: pid_t) -> FocusedElement {
    FocusedElement(AXUIElementCreateApplication(pid))
}

@MainActor private final class AwayBox { var value = false }

private let typedApp = "com.example.remote"

@MainActor
private struct TypingRig {
    let pasteboard = RecordingPasteboard()
    let poster = TypingPoster()
    let focus = TypingFocus(
        FocusSnapshot(pid: 100, bundleID: typedApp, appName: "Remote", role: "AXTextArea", element: axElement(100)))
    let ticker: Ticker
    let inserter: TextInserter

    init(
        listed: Set<String> = [typedApp], ticker: Ticker = Ticker(), input: @escaping @MainActor () -> UInt64? = { 0 }, sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        isTrusted: @escaping @MainActor () -> Bool = { true }
    ) {
        self.ticker = ticker
        inserter = TextInserter(
            focus: focus, pasteboard: pasteboard, poster: poster, keys: FixedKeys(),
            schedule: { _, _ in },
            sleep: sleep ?? { delay in await MainActor.run { ticker.sleeps.append(delay) } },
            now: { ticker.instant }, inputGeneration: input, typesInsteadOfPaste: { listed.contains($0) }, isTrusted: isTrusted)
    }

    /// Another element in the same app, as when focus moves to a different field.
    func moveFocus() {
        focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, appName: "Remote", role: "AXTextArea", element: axElement(200))
    }
}

// MARK: - Delivery

@MainActor
@Suite(.timeLimit(.minutes(1))) struct TypedDeliveryTests {
    @Test func aListedAppIsTypedInChunksOfTwentyUnitsAndNeverPasted() async {
        let rig = TypingRig()
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.method == .typed && result.outcome == .unknown)
        #expect(result.finalText == text)
        #expect(rig.poster.typed == text)
        #expect(rig.poster.events.count == 3)
        for case let .text(chunk) in rig.poster.events { #expect(chunk.utf16.count <= 20) }
        #expect(rig.poster.pastes == 0)
        #expect(rig.poster.pids.allSatisfy { $0 == 100 })
        // A short pause between chunks, none after the last.
        #expect(rig.ticker.sleeps == [TextInserter.typedChunkDelay, TextInserter.typedChunkDelay])
    }

    /// Read 1 is the check before typing, 2 the one before the first chunk and 3 the one before the second.
    @Test(arguments: [1, 2, 3], [false, true])
    func theLockScreensFieldStopsTypingAsTheScreenGoingAway(read: Int, startedInAPasswordField: Bool) async {
        let rig = TypingRig()
        let away = AwayBox()
        rig.inserter.screenAway = { away.value }
        rig.focus.lockScreenElements = [axElement(88)]
        var start = rig.focus.current
        rig.focus.onRecheck = {
            guard rig.focus.rechecks == read else { return }
            away.value = true
            rig.focus.current = FocusSnapshot(
                pid: 100, bundleID: typedApp, appName: "Remote", role: "AXTextField", isSecure: true, element: axElement(88))
        }
        start.isSecure = startedInAPasswordField
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: start)
        if read == 3 {
            #expect(result.outcome == .partialPaste && result.stoppedByScreenAway != startedInAPasswordField)
        } else if startedInAPasswordField {
            #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        } else {
            #expect(result.outcome == .failed(DeliveryResult.screenAwayReason) && result.finalText == text)
        }
        #expect(rig.poster.typed.count < text.count)
    }

    @Test func anUnlistedAppStillPastes() async {
        let rig = TypingRig(listed: [])
        _ = await rig.inserter.deliver("hello", startFocus: nil)
        rig.inserter.cancelVerification()
        #expect(rig.poster.events.isEmpty)
        #expect(rig.poster.pastes == 1)
    }

    @Test func emojiAndCombiningMarksReachTheAppIntact() async {
        let rig = TypingRig()
        let text = "Café 😀 naïve 👍🏽 e\u{0301} 👨‍👩‍👧‍👦 日本語 🇯🇵 done"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .unknown)
        #expect(rig.poster.typed == text)
        for case let .text(chunk) in rig.poster.events { #expect(chunk.utf16.count <= 20) }
    }

    @Test func newlinesGoAsShiftReturnKeyEvents() async {
        let rig = TypingRig()
        let result = await rig.inserter.deliver("one\ntwo\r\nthree", startFocus: nil)
        #expect(result.outcome == .unknown)
        #expect(rig.poster.events == [.text("one"), .shiftReturn, .text("two"), .shiftReturn, .text("three")])
        #expect(!rig.poster.events.contains(.returnKey))
    }

    @Test func theClipboardIsNeverTouched() async {
        let rig = TypingRig()
        _ = await rig.inserter.deliver("hello there, a take long enough for two chunks\nand a second line", startFocus: nil)
        #expect(rig.pasteboard.touches == 0 && rig.pasteboard.changeCount == 0)
        #expect(!rig.inserter.clipboard.holdsPaste(rig.inserter.clipboard.pasteGeneration))
    }

    @Test func typedDeliveryIsUnconfirmedSoNoReturnFollows() async {
        let rig = TypingRig()
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.verificationID == nil)
        rig.inserter.armReturn(after: result, sendRequested: true)
        #expect(rig.poster.events == [.text("hello")])
        #expect(rig.inserter.unconfirmedSend == nil)
    }

    @Test func aSecureFieldIsDiscardedBeforeAnythingIsTyped() async {
        let rig = TypingRig()
        rig.focus.current.isSecure = true
        let result = await rig.inserter.deliver("hunter2", startFocus: nil)
        #expect(result.outcome == .secureDiscard)
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
    }

    @Test func secureInputWithoutAConfirmedFieldIsDiscarded() async {
        let rig = TypingRig()
        rig.focus.current.role = "AXGroup"
        rig.focus.isSecureInputEnabled = true
        let result = await rig.inserter.deliver("secret", startFocus: nil)
        #expect(result.outcome == .secureDiscard && result.secureInputBlocked)
        #expect(rig.poster.events.isEmpty)
    }

    @Test func focusOwnedByAnotherProcessIsRefusedWithoutTheClipboard() async {
        let rig = TypingRig()
        rig.focus.current = FocusSnapshot(
            pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(100), focusedOwnerPID: 200, focusedApplicationPID: 200)
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
        #expect(result.method == .none && result.finalText == "hello")
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
    }

    @Test func aFieldThatCantTakeTextGetsACardNotTypedKeys() async {
        let rig = TypingRig()
        rig.focus.current.role = "AXButton"
        rig.focus.current.isTextSettable = false
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
    }

    @Test func focusThatMovedDuringPreparationTypesNothing() async {
        let rig = TypingRig()
        // The text-before read sits between the start snapshot and the recheck, so focus moves in that gap.
        rig.focus.afterBeforeRead = { rig.moveFocus() }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.method == .none && result.focusMoved)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
    }

    @Test func focusMovingMidTypeStopsAndSendsTheRestToTheCopyCard() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in if count == 2 { rig.moveFocus() } }
        let text = "The quick brown fox jumps over the lazy dog and keeps running"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.method == .typed && result.outcome == .partialPaste && result.focusMoved)
        #expect(!result.stoppedByScreenAway)
        #expect(rig.poster.events.count == 2)
        let rest = String(text.dropFirst(rig.poster.typed.count))
        #expect(!rest.isEmpty)
        #expect(result.untypedText == rest)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
        let card = DeliveryCard.forDelivery(result, transcript: text)
        #expect(card?.transcript == rest && card?.actions == [.copy])
        #expect(rig.pasteboard.touches == 0)
    }

    @Test func theGrantGoingMidTypeStopsAnAppThatNeverExposedAnElement() async {
        var granted = true
        let rig = TypingRig(isTrusted: { granted })
        rig.focus.current.element = nil
        rig.poster.afterEvent = { count in if count == 2 { granted = false } }
        let text = "The quick brown fox jumps over the lazy dog and keeps running"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.method == .typed && result.outcome == .partialPaste)
        #expect(rig.poster.events.count == 2)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
        #expect(DeliveryCard.forDelivery(result, transcript: text)?.header == "Typing stopped\nThe rest is here to copy")
    }

    @Test func aSecureFieldTakingFocusMidTypeStops() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in if count == 1 { rig.focus.current.isSecure = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste)
        #expect(rig.poster.events.count == 1)
        #expect(result.untypedText?.isEmpty == false)
    }

    @Test func secureInputTurningOnMidTypeStops() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in if count == 1 { rig.focus.isSecureInputEnabled = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
    }

    @Test func theScreenGoingAwayMidTypeStopsAndSendsTheRestToTheCopyCard() async {
        let rig = TypingRig()
        let away = AwayBox()
        rig.inserter.screenAway = { away.value }
        rig.poster.afterEvent = { count in if count == 1 { away.value = true } }
        let text = "The quick brown fox jumps over the lazy dog and keeps running"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.method == .typed && result.outcome == .partialPaste)
        #expect(rig.poster.events.count == 1)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
        #expect(result.stoppedByScreenAway)
        #expect(rig.pasteboard.touches == 0)
    }

    @Test func aPasteIsHeldIfTheScreenWentAwayJustBeforeTheChord() async {
        let rig = TypingRig(listed: [])
        var checks = 0
        // Clear at the start of delivery, away by the last look before the chord.
        let result = await rig.inserter.deliver(
            "hello", startFocus: nil, releaseFocus: nil, take: nil,
            hold: {
                checks += 1
                return checks > 1
            })
        #expect(rig.poster.pastes == 0 && rig.poster.events.isEmpty)
        #expect(result.method == .none && result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(result.finalText == "hello")
    }

    @Test func theScreenGoingAwayDuringAChunksFocusReadStopsBeforeTheEvent() async {
        let rig = TypingRig()
        let away = AwayBox()
        rig.inserter.screenAway = { away.value }
        // The first chunk's guard passes on cached state; the screen goes away during its Accessibility read, the second
        // recheck (the first is the preflight).
        rig.focus.onRecheck = { if rig.focus.rechecks == 2 { away.value = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(rig.poster.events.isEmpty)
        #expect(result.method == .none && result.outcome == .failed(DeliveryResult.screenAwayReason))
    }

    @Test func aLockDuringATimedOutFocusReadMidTypeStillReadsAsTheScreenGoingAway() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        let normal = rig.focus.current
        // Rechecks: the preflight, the first chunk, then the second chunk's read, which times out as the screen locks.
        rig.focus.recheckQueue = [normal, normal, FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true)]
        rig.focus.onRecheck = { if rig.focus.rechecks == 3 { live = true } }
        let text = "The quick brown fox jumps over the lazy dog and keeps running"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.method == .typed && result.outcome == .partialPaste)
        #expect(rig.poster.events.count == 1)
        #expect(result.stoppedByScreenAway)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aTimedOutFocusReadWithTheScreenStillOnIsNotTheScreenGoingAway() async {
        let rig = TypingRig()
        let normal = rig.focus.current
        rig.focus.recheckQueue = [normal, normal, FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true)]
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog and keeps running", startFocus: nil)
        #expect(result.method == .typed && result.outcome == .partialPaste)
        #expect(!result.stoppedByScreenAway)
    }

    @Test func aSecureStatusReadThatRanOutAsTheScreenLocksReadsAsTheScreenGoingAway() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        let normal = rig.focus.current
        var unread = normal
        unread.secureUnread = true
        rig.focus.recheckQueue = [normal, normal, unread]
        rig.focus.onRecheck = { if rig.focus.rechecks == 3 { live = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog and keeps running", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(result.stoppedByScreenAway)
    }

    @Test func aConfirmedFieldChangeIsNotReclassifiedWhenTheScreenLocksAfterIt() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.poster.afterEvent = { count in
            if count == 1 {
                rig.moveFocus()
                live = true
            }
        }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog and keeps running", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1 && result.focusMoved)
        #expect(!result.stoppedByScreenAway)
    }

    @Test func aPinnedFieldReplacedByAnotherElementIsNotReclassifiedWhenTheScreenLocksAfterIt() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        // The start's lookup failed, so the first element read mid-type is pinned; a different one then replaces it.
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true)
        rig.poster.afterEvent = { count in
            if count == 1 { rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(100)) }
            if count == 2 {
                rig.moveFocus()
                live = true
            }
        }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 2)
        #expect(!result.stoppedByScreenAway)
    }

    @Test func aNewFieldWithAnIncompleteSecureReadIsNotReclassifiedWhenTheScreenLocksDuringIt() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        let normal = rig.focus.current
        // The second chunk's read finds a different element whose secure status didn't finish, as the screen locks.
        var other = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(200))
        other.secureUnread = true
        rig.focus.recheckQueue = [normal, normal, other]
        rig.focus.onRecheck = { if rig.focus.rechecks == 3 { live = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog and keeps running", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1 && result.focusMoved)
        #expect(!result.stoppedByScreenAway)
    }

    @Test func aSecureFieldTakingFocusIsNotReclassifiedWhenTheScreenLocksAfterIt() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.poster.afterEvent = { count in
            if count == 1 {
                rig.focus.current.isSecure = true
                live = true
            }
        }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog and keeps running", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(!result.stoppedByScreenAway)
    }

    @Test func aCancelledTakeIsNotReclassifiedWhenTheScreenLocksAfterIt() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.poster.afterEvent = { count in
            if count == 1 {
                rig.inserter.cancelPendingReturn()
                live = true
            }
        }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog and keeps running", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(!result.stoppedByScreenAway)
    }

    @Test func aSecureFieldAtTheFirstChunkStillDiscardsWhenTheScreenLocksDuringTheRead() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        let normal = rig.focus.current
        var secure = normal
        secure.isSecure = true
        rig.focus.recheckQueue = [normal, secure]
        rig.focus.onRecheck = { if rig.focus.rechecks == 2 { live = true } }
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: nil, releaseFocus: nil, take: take)
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(!result.stoppedByScreenAway)
        #expect(rig.poster.events.isEmpty && rig.inserter.lastDelivered == nil)
    }

    @Test func theSystemSayingTheScreenIsAwayStopsTypingEvenBeforeTheNotificationRuns() async {
        let rig = TypingRig()
        var live = false
        rig.inserter.liveScreenAway = { live }
        rig.focus.onRecheck = { if rig.focus.rechecks == 2 { live = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(rig.poster.events.isEmpty)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
    }

    @Test func aTypedDeliveryStopsWhenTheTakesGateTurnsTrueMidTake() async {
        let rig = TypingRig()
        var chunks = 0
        rig.poster.afterEvent = { chunks = $0 }
        let text = "The quick brown fox jumps over the lazy dog and keeps running"
        let result = await rig.inserter.deliver(
            text, startFocus: nil, releaseFocus: nil, take: nil, hold: { chunks >= 1 })
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
    }

    @Test func aScreenAlreadyAwayTypesNothing() async {
        let rig = TypingRig()
        rig.inserter.screenAway = { true }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.events.isEmpty)
        #expect(result.untypedText == nil || result.outcome != .unknown)
    }

    @Test func theUserTypingMidTypeStops() async {
        let input = InputBox()
        let ticker = Ticker()
        let poster = TypingPoster()
        let focus = TypingFocus(FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(100)))
        let inserter = TextInserter(
            focus: focus, pasteboard: RecordingPasteboard(), poster: poster, keys: FixedKeys(), schedule: { _, _ in },
            now: { ticker.instant }, inputGeneration: { input.value }, typesInsteadOfPaste: { _ in true }, isTrusted: { true })
        poster.afterEvent = { count in if count == 1 { input.value += 1 } }
        let result = await inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste && poster.events.count == 1)
    }

    @Test func aCancelDuringTypingStopsFurtherChunks() async {
        let rig = TypingRig()
        let box = TaskBox()
        rig.poster.afterEvent = { count in if count == 1 { box.task?.cancel() } }
        box.task = Task { @MainActor in await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil) }
        let result = await box.task!.value
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(result.untypedText == String("The quick brown fox jumps over the lazy dog".dropFirst(rig.poster.typed.count)))
    }

    @Test func aCancelledSleepBetweenChunksStopsTyping() async {
        let rig = TypingRig(sleep: { _ in throw CancellationError() })
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
    }

    @Test func theDeadlineStopsTypingAndKeepsTheRest() async {
        let ticker = Ticker()
        let rig = TypingRig(
            ticker: ticker,
            sleep: { _ in
                await MainActor.run { ticker.instant = ticker.instant + .seconds(TextInserter.typedDeadline + 1) }
            })
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aPostFailureAtTheStartLeavesTheTextForTheCard() async {
        let rig = TypingRig()
        rig.poster.failFrom = 0
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
        #expect(result.method == .none && result.finalText == "hello" && rig.pasteboard.touches == 0)
    }

    @Test func aPostFailureMidwayReportsOnlyTheUntypedRest() async {
        let rig = TypingRig()
        rig.poster.failFrom = 1
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aKeyPressedDuringTheReadsBeforeTheFirstChunkTypesNothing() async {
        let input = InputBox()
        let rig = TypingRig(input: { input.value })
        rig.focus.afterBeforeRead = { input.value += 1 }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
        #expect(result.finalText == "hello")
    }

    @Test func aCancelBeforeTheFirstChunkTypesNothing() async {
        let rig = TypingRig()
        let box = TaskBox()
        rig.focus.afterBeforeRead = { box.task?.cancel() }
        box.task = Task { @MainActor in await rig.inserter.deliver("hello", startFocus: nil) }
        let result = await box.task!.value
        #expect(rig.poster.events.isEmpty)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
    }

    @Test func aFocusLookupThatFailsAfterAChunkStops() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in
            if count == 1 { rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true) }
        }
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aFocusLookupThatAnswersNoElementAfterAChunkStops() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in
            if count == 1 { rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea") }
        }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
    }

    @Test func anUnavailableInputCounterTypesNothingAndKeepsTheWholeText() async {
        let rig = TypingRig(input: { nil })
        let result = await rig.inserter.deliver("hello there", startFocus: nil)
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
        #expect(result.method == .none && result.finalText == "hello there")
        #expect(DeliveryCard.forDelivery(result, transcript: "hello there")?.transcript == "hello there")
    }

    @Test func theInputCounterGoingUnavailableMidTypeStops() async {
        let input = InputBox()
        let flag = FlagBox()
        let rig = TypingRig(input: { flag.off ? nil : input.value })
        rig.poster.afterEvent = { count in if count == 1 { flag.off = true } }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
    }

    @Test func aBatchCancelStopsFurtherChunks() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in if count == 1 { rig.inserter.cancelVerification() } }
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func quittingStopsFurtherChunks() async {
        let rig = TypingRig()
        let box = QuitBox()
        rig.poster.afterEvent = { count in
            if count == 1 { box.quit = Task { @MainActor in await rig.inserter.prepareForTermination() } }
        }
        let result = await rig.inserter.deliver("The quick brown fox jumps over the lazy dog", startFocus: nil)
        await box.quit?.value
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
    }

    @Test func aNewRecordingStartingBetweenChunksStopsTyping() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in if count == 1 { rig.inserter.cancelPendingReturn() } }
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 1)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aLockThatCancelsThePendingReturnFirstStillReadsAsTheScreenGoingAway() async {
        let rig = TypingRig()
        let away = AwayBox()
        rig.inserter.screenAway = { away.value }
        // The controller's order on a lock: the screen is away, then the pending Return is cancelled (bumping the typing epoch).
        rig.poster.afterEvent = { count in
            if count == 1 {
                away.value = true
                rig.inserter.cancelPendingReturn()
            }
        }
        let text = "The quick brown fox jumps over the lazy dog and keeps running"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.method == .typed && result.outcome == .partialPaste)
        #expect(result.stoppedByScreenAway)
        #expect(rig.poster.events.count == 1)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aKeyPressedDuringTheFirstDeliveryReadTypesNothing() async {
        let input = InputBox()
        let rig = TypingRig(input: { input.value })
        rig.focus.onSnapshot = { input.value += 1 }
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.events.isEmpty && rig.pasteboard.touches == 0)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
    }

    @Test func anElementFirstSeenMidTypeIsPinnedAndAChangeStops() async {
        let rig = TypingRig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true)
        rig.poster.afterEvent = { count in
            if count == 1 { rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(100)) }
            if count == 2 { rig.moveFocus() }
        }
        let text = "The quick brown fox jumps over the lazy dog"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events.count == 2)
        #expect(rig.poster.typed + (result.untypedText ?? "") == text)
    }

    @Test func aFirstElementSeenMidTypeThatIsNotTheKeyUpFieldStops() async {
        let rig = TypingRig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true)
        // The preflight read answers nothing; the first chunk's check is the first to see a field, and it isn't the key-up one.
        rig.focus.recheckQueue = [
            FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true),
            FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(200)),
        ]
        let keyUp = FocusSnapshot(pid: 100, bundleID: typedApp, element: axElement(100))
        let result = await rig.inserter.deliver("hello", startFocus: nil, releaseFocus: keyUp, take: nil)
        #expect(rig.poster.events.isEmpty)
        #expect(result.outcome == .failed("Focus moved while typing"))
    }

    @Test func theElementThePreflightIdentifiedMustMatchTheFirstChunkCheck() async {
        let rig = TypingRig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", lookupFailed: true)
        rig.focus.recheckQueue = [
            FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(100)),
            FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(200)),
        ]
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(rig.poster.events.isEmpty)
        guard case .failed = result.outcome else { Issue.record("expected a failure, got \(result.outcome)"); return }
    }

    @Test func aSecureFieldFoundAtTheFirstChunkCheckDiscardsTheTakeInsteadOfRememberingIt() async {
        let rig = TypingRig()
        let normal = rig.focus.current
        var secure = normal
        secure.isSecure = true
        // The preflight sees an ordinary field; the first chunk's check sees the password field.
        rig.focus.recheckQueue = [normal, secure]
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: nil, releaseFocus: nil, take: take)
        #expect(result.outcome == .secureDiscard && !result.secureInputBlocked)
        #expect(result.finalText.isEmpty && rig.poster.events.isEmpty)
        #expect(rig.inserter.lastDelivered == nil)
        // Nothing of the take reaches a card: no text and no Copy.
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aPasswordFieldAtThePasteLastFirstChunkTypesNothingAndKeepsTheRememberedTake() async {
        let rig = TypingRig()
        let text = "The quick brown fox"
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: text)
        _ = await rig.inserter.deliver(text, startFocus: nil, releaseFocus: nil, take: take)
        let before = rig.poster.events.count
        let normal = rig.focus.current
        var secure = normal
        secure.isSecure = true
        rig.focus.recheckQueue = [normal, secure]
        let pasted = await rig.inserter.pasteLast()
        #expect(rig.poster.events.count == before)
        #expect(pasted?.outcome != .secureDiscard)
        guard case .failed? = pasted?.outcome else { Issue.record("expected a failure, got \(String(describing: pasted?.outcome))"); return }
        // The remembered take and its Copy fallback are still there.
        #expect(rig.inserter.lastDelivered == text && rig.inserter.lastDeliveredTakeID == "take-1")
    }

    @Test func secureInputAloneAtTheFirstChunkCheckKeepsTheTakeOnTheCopyCard() async {
        let rig = TypingRig()
        let normal = rig.focus.current
        rig.focus.recheckQueue = [normal]
        rig.focus.onRecheck = { if rig.focus.rechecks == 2 { rig.focus.isSecureInputEnabled = true } }
        let result = await rig.inserter.deliver("hello there", startFocus: nil)
        #expect(rig.poster.events.isEmpty)
        #expect(result.outcome != .secureDiscard)
        #expect(rig.inserter.lastDelivered == "hello there")
    }

    @Test func aTakeDeletedFromHistoryBetweenChunksStopsTheTypedPasteLast() async {
        let rig = TypingRig()
        let text = "The quick brown fox jumps over the lazy dog"
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: text)
        _ = await rig.inserter.deliver(text, startFocus: nil, releaseFocus: nil, take: take)
        let before = rig.poster.events.count
        rig.poster.afterEvent = { count in
            if count == before + 1 { rig.inserter.forgetLast(from: nil, deleted: "take-1") }
        }
        let pasted = await rig.inserter.pasteLast()
        #expect(rig.poster.events.count == before + 1)
        #expect(pasted?.finalText == "" && pasted?.untypedText == nil)
        #expect(pasted.flatMap { DeliveryCard.forDelivery($0, transcript: text) } == nil)
    }

    @Test func aDifferentTakeDeletedBetweenChunksDoesNotStopTheTypedPasteLast() async {
        let rig = TypingRig()
        let text = "The quick brown fox jumps over the lazy dog"
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: text)
        _ = await rig.inserter.deliver(text, startFocus: nil, releaseFocus: nil, take: take)
        let before = rig.poster.events.count
        rig.poster.afterEvent = { count in
            if count == before + 1 { rig.inserter.forgetLast(from: nil, deleted: "another-take") }
        }
        let pasted = await rig.inserter.pasteLast()
        #expect(pasted?.method == .typed && pasted?.outcome == .unknown)
        #expect(rig.poster.events.count == before * 2)
        #expect(pasted?.finalText.hasSuffix(text) == true)
    }

    @Test func aTakeHeldForTheScreenIsDiscardedWhenTheFieldItReturnsToIsASecureOne() async {
        let rig = TypingRig()
        rig.focus.current.isSecure = true
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver("hunter2", startFocus: nil, releaseFocus: nil, take: take, hold: { true })
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(rig.poster.events.isEmpty && rig.inserter.lastDelivered == nil)
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aReleaseFocusMismatchForATakeStartedInAPasswordFieldKeepsNothing() async {
        let rig = TypingRig()
        let moved = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(300))
        rig.focus.current = moved
        let startedSecure = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextField", isSecure: true, element: axElement(200))
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hunter2")
        let result = await rig.inserter.deliver(
            "hunter2", startFocus: startedSecure, releaseFocus: FocusSnapshot(pid: 100, bundleID: typedApp, element: axElement(200)),
            take: take)
        #expect(result.outcome == .secureDiscard && result.finalText.isEmpty)
        #expect(rig.poster.events.isEmpty && rig.inserter.lastDelivered == nil)
        #expect(DeliveryCard.forDelivery(result, transcript: "hunter2") == DeliveryCard.secureDiscarded)
    }

    @Test func aReleaseFocusMismatchForAnOrdinaryTakeStillWaitsOnTheCopyCard() async {
        let rig = TypingRig()
        rig.focus.current = FocusSnapshot(pid: 100, bundleID: typedApp, role: "AXTextArea", element: axElement(300))
        let result = await rig.inserter.deliver(
            "hello", startFocus: nil, releaseFocus: FocusSnapshot(pid: 100, bundleID: typedApp, element: axElement(200)), take: nil)
        #expect(result.outcome == .failed("Focus changed before the text was typed"))
        #expect(rig.inserter.lastDelivered == "hello")
    }

    @Test func aTakeHeldForTheScreenInAnOrdinaryFieldStillWaitsOnTheCopyCard() async {
        let rig = TypingRig()
        let take = LastTranscriptTake(id: "take-1", startedAt: Date(), text: "hello")
        let result = await rig.inserter.deliver("hello", startFocus: nil, releaseFocus: nil, take: take, hold: { true })
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
        #expect(rig.poster.events.isEmpty && rig.inserter.lastDelivered == "hello")
    }

    @Test func aSecureFieldIsNotLookedForWhileTheScreenIsStillAway() async {
        let rig = TypingRig()
        rig.focus.current.isSecure = true
        rig.inserter.screenAway = { true }
        #expect(rig.inserter.secureDestination() == nil)
        let result = await rig.inserter.deliver("hello", startFocus: nil)
        #expect(result.outcome == .failed(DeliveryResult.screenAwayReason))
    }

    @Test func theCopyCardKeepsTheExactUntypedSuffixIncludingCRLF() async {
        let rig = TypingRig()
        rig.poster.afterEvent = { count in if count == 1 { rig.moveFocus() } }
        let text = "abc\r\ndef\rghi"
        let result = await rig.inserter.deliver(text, startFocus: nil)
        #expect(result.outcome == .partialPaste && rig.poster.events == [.text("abc")])
        #expect(result.untypedText == "\r\ndef\rghi")
        #expect(DeliveryCard.forDelivery(result, transcript: text)?.transcript == "\r\ndef\rghi")
    }

    @Test func spacingFollowsTheTextBeforeTheCursor() async {
        let rig = TypingRig()
        rig.focus.before = .character("o")
        let result = await rig.inserter.deliver("world", startFocus: nil)
        #expect(result.finalText == " world" && rig.poster.typed == " world")
    }
}

@MainActor
private final class InputBox {
    var value: UInt64 = 0
}

@MainActor
private final class FlagBox {
    var off = false
}

@MainActor
private final class QuitBox {
    var quit: Task<Void, Never>?
}

@MainActor
private final class TaskBox {
    var task: Task<DeliveryResult, Never>?
}

// MARK: - The setting

@Suite struct TypedDeliverySettingsTests {
    private func isolated(_ body: (UserDefaults) -> Void) {
        let name = TestDefaults.name("TypedDeliverySettingsTests")
        let defaults = TestDefaults.suite(name)!
        body(defaults)
    }

    @Test func theListStartsEmpty() {
        isolated { defaults in
            #expect(TypedDeliverySettings(defaults: defaults).bundleIDs.isEmpty)
            #expect(!TypedDeliverySettings(defaults: defaults).isEnabled(bundleID: "com.example.remote"))
        }
    }

    @Test func appsPersistAcrossInstances() {
        isolated { defaults in
            TypedDeliverySettings(defaults: defaults).add("com.example.remote")
            TypedDeliverySettings(defaults: defaults).add("com.example.vm")
            TypedDeliverySettings(defaults: defaults).add("")
            #expect(TypedDeliverySettings(defaults: defaults).isEnabled(bundleID: "com.example.remote"))
            #expect(defaults.stringArray(forKey: "typedDeliveryBundleIDs") == ["com.example.remote", "com.example.vm"])
            TypedDeliverySettings(defaults: defaults).remove("com.example.remote")
            #expect(!TypedDeliverySettings(defaults: defaults).isEnabled(bundleID: "com.example.remote"))
            #expect(TypedDeliverySettings(defaults: defaults).isEnabled(bundleID: "com.example.vm"))
        }
    }

    @Test func itIsIndependentOfPressReturn() {
        isolated { defaults in
            TypedDeliverySettings(defaults: defaults).add("com.example.remote")
            #expect(!SendAfterInsertSettings(defaults: defaults).isEnabled(bundleID: "com.example.remote"))
        }
    }

    @MainActor @Test func theModelAddsRemovesAndReloads() {
        isolated { defaults in
            let model = SettingsModel(defaults: defaults)
            #expect(model.typedDeliveryBundleIDs.isEmpty)
            model.addTypedDelivery(bundleID: "com.example.vm")
            model.addTypedDelivery(bundleID: "com.example.remote")
            #expect(model.typedDeliveryBundleIDs == ["com.example.remote", "com.example.vm"])
            #expect(SettingsModel(defaults: defaults).typedDeliveryBundleIDs == model.typedDeliveryBundleIDs)
            model.removeTypedDelivery(bundleID: "com.example.vm")
            #expect(SettingsModel(defaults: defaults).typedDeliveryBundleIDs == ["com.example.remote"])
            model.addTypedDeliveryApplication(at: URL(fileURLWithPath: "/tmp/NotAnApp.txt"))
            #expect(model.typedDeliveryError != nil)
            #expect(model.typedDeliveryBundleIDs == ["com.example.remote"])
        }
    }
}
