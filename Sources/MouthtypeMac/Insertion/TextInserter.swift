// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import AppKit
import CoreGraphics
import Foundation
import MouthtypeCore

/// Inserts a transcript at the cursor by borrowing the clipboard: write it, post Cmd+V, restore the user's clipboard.
///
/// Call everything on the main actor. `snapshotFocus()` at dictation start, `deliver` when the text is ready.
@MainActor
final class TextInserter {
    /// When the paste is re-read, from the moment the chord was posted. The third read catches a slow target (an IDE, a
    /// remote desktop) well inside the clipboard's field hold, so its clipboard goes back as soon as the text shows.
    static let verifyOffsets: [TimeInterval] = [0.15, 0.35, 0.65, 1.0]

    /// How long after a paste its last character still stands in for an unreadable text-before-cursor.
    static let continuationWindow: TimeInterval = 5 * 60

    private let chunkedPaste: @MainActor (String?) -> Bool
    private let focus: FocusReading
    let clipboard: PasteboardSession
    private let keys: PasteKeyResolving
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// Monotonic, so a wall-clock jump (sleep/wake, NTP) can neither expire nor stretch a deadline.
    private let now: @MainActor () -> ContinuousClock.Instant
    /// How many real key presses and clicks have happened, or nil when that isn't known.
    private let inputGeneration: @MainActor () -> UInt64?
    private let observeBoundary: @MainActor (PasteBoundaryDiagnostic) -> Void
    private let restrictedToPID: pid_t?
    /// Whether the user opted this app (by bundle ID) into "Send after inserting".
    private let sendsReturn: @MainActor (String) -> Bool
    private let sendChord: @MainActor () -> SendChord
    /// Whether the user opted this app (by bundle ID) into "Type instead of paste".
    private let typesInsteadOfPaste: @MainActor (String) -> Bool
    /// Whether the user opted this app (by bundle ID) into "Paste with formatting".
    private let formatsPaste: @MainActor (String) -> Bool
    /// Whether macOS lets us post keys (the Accessibility grant). Asked for each delivery, as it can change while running.
    private let isTrusted: @MainActor () -> Bool
    /// True while the screen is locked or asleep. Typing stops before the next chunk.
    var screenAway: @MainActor () -> Bool = { false }
    /// Bumped on every lock or sleep, so a Return armed before one can tell it happened.
    var screenEpoch: @MainActor () -> Int = { 0 }
    /// The running delivery's own hold check, set while it owns `deliveryActive`.
    private var activeHold: (@MainActor () -> Bool)?
    private func screenHeld() -> Bool { screenAway() || activeHold?() == true }
    /// The running delivery's own ban on pasting and typing, asked right before each.
    private var activeKeepOut: (@MainActor (pid_t?) -> Bool)?
    /// `pid` is where the keys would go, chosen already; the frontmost app can have changed since.
    private func keptOut(_ pid: pid_t?) -> Bool { activeKeepOut?(pid) == true }
    /// The system's own answer, read now: locked or the display asleep. The notification-driven state above can lag a
    /// blocking read on the main actor, so only the last step before an event asks this.
    var liveScreenAway: @MainActor () -> Bool = { false }
    private func screenHeldLive() -> Bool { screenHeld() || liveScreenAway() }

    /// With `meantSecure`, the take started or was released in a password field: the hold doesn't outrank the secure discard,
    /// so nothing is remembered and the card carries no text.
    ///
    /// `text` is what the card would carry, which on the paste path is the field-formatted string (a leading space or newline
    /// added). `raw` is the transcript as `setLast` remembered it, which is what the secure clear has to match.
    private func heldResult(
        _ text: String, raw: String? = nil, take: LastTranscriptTake?, moved: Bool, target: FocusSnapshot?, meantSecure: Bool = false
    ) -> DeliveryResult {
        if meantSecure {
            // An earlier check in this delivery may already have remembered the take; keyed on the take, so an earlier take
            // with identical text stays.
            discardRemembered(raw ?? text, take: take)
            return DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: moved, target: target, finalText: "", withholdsTranscript: true)
        }
        setLast(text, take: take)
        return DeliveryResult(
            method: .none, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: moved, target: target, finalText: text)
    }
    /// Forgets `text` as the last transcript when it is this take's, so a take meant for a password field can't be left to
    /// Copy Last or Paste Last. Keyed on the take, so an earlier take with identical text stays.
    private func discardRemembered(_ text: String, take: LastTranscriptTake?) {
        let takeID = take?.text == text ? take?.id : nil
        if lastText == text, lastTake?.id == takeID { adopt(nil) }
    }

    /// A Return waiting on the read-back's verdict for one delivery.
    private struct ArmedReturn {
        var generation: Int
        var awayEpoch = 0
        var pid: pid_t
        var bundleID: String
        var chord: SendChord
        var element: FocusedElement
        /// The real key and click count right after the paste, and when the paste went out.
        var input: UInt64
        var pastedAt: ContinuousClock.Instant
        /// The clipboard lease of this paste. A receipt counts for this Return only while the lease is still current.
        var lease: Int
    }
    /// The pause between typed chunks, so the target can keep up.
    static let typedChunkDelay: TimeInterval = 0.004
    /// The longest a typed delivery may run. Whatever is left then goes to the Copy card.
    static let typedDeadline: TimeInterval = 30
    /// How long after the paste chord a Return may still go out.
    static let returnWindow: TimeInterval = 2
    /// The least an unconfirmed send (a terminal) waits after the paste before its Return.
    static let unconfirmedSendDelay: TimeInterval = 0.25
    /// How often an unconfirmed send checks whether the terminal has read the paste.
    static let unconfirmedSendPoll: TimeInterval = 0.025
    /// The pending unconfirmed send, so a new recording or delivery can cancel it. Tests await it.
    private(set) var unconfirmedSend: Task<Void, Never>?
    private var pasteStamp: (generation: Int, lease: Int, input: UInt64?, at: ContinuousClock.Instant)?
    private var armedReturn: ArmedReturn?
    /// The newest read-back verdict, so a send armed after it arrived still sees it.
    private var lastVerdict: PasteVerification?
    private var deliveryActive = false
    private var closing = false
    private var termination: Task<Void, Never>?
    private var batchGeneration = 0
    /// Bumped when a new recording starts (`cancelPendingReturn`), so typing in flight stops. Apart from `batchGeneration`
    /// on purpose: a split paste isn't meant to end when a recording starts.
    private var typingEpoch = 0
    /// The element the last typed preflight recheck identified, for `typeDelivery` to pin.
    private var typedPreflightElement: FocusedElement?
    private var lastText: String?
    /// The dictation `lastText` came from. Only trusted while its text is still `lastText`, so a transcript that
    /// arrived any other way (a transform, a restored line) never counts as a take.
    private var lastTake: LastTranscriptTake?
    /// What `forgetLast` dropped and what replaced it, with a counter a delivery can compare against.
    /// Every take forgotten while a delivery was in flight, so a second delete can't hide the first from a waiting paste.
    /// Emptied once no delivery is pending. Not capped: a delivery that began before a forget can need any entry made
    /// since, so evicting one by count would let a deleted take be pasted or remembered.
    private struct Forgotten {
        let text: String
        let takeID: String?
        let fallback: LastTranscriptTake?
        let epoch: Int
    }
    private var forgottenTakes: [Forgotten] = []
    private var deliveriesInFlight = 0
    private var forgetEpoch = 0
    private var lastPaste: LastPaste?
    /// Bumped by every delivery. A verification that finds it moved on is stale and says nothing.
    private var deliveryGeneration = 0
    private var verification: Task<Void, Never>?
    /// The delivery whose read-back is still running. Cancelling it reports `unknown` so the listener drops its entry.
    private var readingBack: Int?
    private var onVerified: (@MainActor (PasteVerification) -> Void)?
    /// What the last successful paste put in the field and where.
    private struct LastPaste {
        var pid: pid_t
        var bundleID: String?
        var element: FocusedElement?
        var finalCharacter: Character
        var date: ContinuousClock.Instant
        /// The input count right after the paste; nil when unknown.
        var inputGeneration: UInt64?
    }

    /// `syntheticStamp` goes on every event we post (`eventSourceUserData`), so the app's own taps can recognise them.
    init(
        syntheticStamp: Int64, inputGeneration: @escaping @MainActor () -> UInt64?, restrictedToPID: pid_t? = nil, focus: FocusReading? = nil,
        isTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() }
    ) {
        self.observeBoundary = { Log.app.info("paste boundary: \($0.metadata, privacy: .public)") }
        self.sendsReturn = { SendAfterInsertSettings().isEnabled(bundleID: $0) }
        self.sendChord = { SendAfterInsertSettings().chord }
        self.typesInsteadOfPaste = { TypedDeliverySettings().isEnabled(bundleID: $0) }
        self.formatsPaste = { FormattedPasteSettings().isEnabled(bundleID: $0) }
        self.chunkedPaste = { PasteSettings.chunksEnabled($0) }
        self.isTrusted = isTrusted
        self.now = { ContinuousClock.now }
        self.inputGeneration = inputGeneration
        self.restrictedToPID = restrictedToPID
        self.focus = focus ?? AccessibilityFocusReader()
        self.keys = SystemPasteKeyResolver()
        self.sleep = { try await Task.sleep(for: .seconds($0)) }
        self.clipboard = PasteboardSession(
            pasteboard: SystemPasteboard(.general),
            poster: SystemPasteEventPoster(stamp: syntheticStamp, targetPID: restrictedToPID)
        )
    }

    init(
        focus: FocusReading, pasteboard: PasteboardAccess, poster: PasteEventPosting, keys: PasteKeyResolving,
        schedule: @escaping PasteboardSession.Schedule, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }, inputGeneration: @escaping @MainActor () -> UInt64? = { 0 },
        restrictedToPID: pid_t? = nil, chunkedPaste: @escaping @MainActor (String?) -> Bool = { _ in false },
        sendsReturn: @escaping @MainActor (String) -> Bool = { _ in false },
        sendChord: @escaping @MainActor () -> SendChord = { .returnKey },
        typesInsteadOfPaste: @escaping @MainActor (String) -> Bool = { _ in false },
        formatsPaste: @escaping @MainActor (String) -> Bool = { _ in false },
        observeBoundary: @escaping @MainActor (PasteBoundaryDiagnostic) -> Void = { Log.app.info("paste boundary: \($0.metadata, privacy: .public)") },
        snapshotLimits: PasteboardSnapshotLimits = .standard,
        isTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() }
    ) {
        self.isTrusted = isTrusted
        self.observeBoundary = observeBoundary
        self.sendsReturn = sendsReturn
        self.sendChord = sendChord
        self.typesInsteadOfPaste = typesInsteadOfPaste
        self.formatsPaste = formatsPaste
        self.chunkedPaste = chunkedPaste
        self.now = now
        self.inputGeneration = inputGeneration
        self.restrictedToPID = restrictedToPID
        self.focus = focus
        self.keys = keys
        self.sleep = sleep
        self.clipboard = PasteboardSession(pasteboard: pasteboard, poster: poster, schedule: schedule, snapshotLimits: snapshotLimits)
    }

    /// Who hears how each paste's read-back ended. One listener; the controller.
    func observeVerification(_ handler: @escaping @MainActor (PasteVerification) -> Void) {
        onVerified = handler
    }

    /// A new dictation or paste ends the last paste's read-back. Its row keeps "unknown", and the listener hears an
    /// `unknown` verdict so it can drop the entry it holds for that paste.
    func cancelVerification() {
        batchGeneration += 1
        armedReturn = nil
        cancelUnconfirmedSend()
        verification?.cancel()
        verification = nil
        if let id = readingBack {
            readingBack = nil
            onVerified?(PasteVerification(id: id, verdict: .unknown, receiptMs: nil))
        }
    }

    /// Returns when the current read-back has ended. For tests and the self-test.
    func waitForVerification() async {
        await verification?.value
    }

    /// Whether the user's clipboard is still waiting to be put back.
    var isRestorePending: Bool { clipboard.isRestorePending }

    /// The last transcript handed to `deliver`, whether or not it landed.
    var lastDelivered: String? { lastText }

    /// The dictation `lastDelivered` came from, while it is still the last transcript.
    var lastDeliveredTakeID: String? { currentTake?.id }

    /// A take that was never handed to `deliver` (typed late into a different field, so it waits on a Copy card) is still the
    /// last transcript: Paste Last and Copy Last must offer it rather than an earlier take.
    func remember(_ text: String) {
        lastText = text
    }

    /// Like `remember(_:)`, tying the text to its take the way a delivery does.
    func remember(_ text: String, take: LastTranscriptTake?) {
        setLast(text, take: take)
    }

    func restoreLast(from store: TranscriptStore) throws {
        adopt(try store.lastTranscriptTake())
    }

    /// Makes `text` the last transcript, with the dictation it came from (nil for text that isn't a take, which also drops
    /// the previous take so identical text from elsewhere can't inherit its id).
    private func setLast(_ text: String, take: LastTranscriptTake?) {
        lastText = text
        lastTake = take?.text == text ? take : nil
    }

    /// The remembered dictation, while it is still the one Paste Last holds.
    var currentTake: LastTranscriptTake? {
        guard let lastTake, lastTake.text == lastText else { return nil }
        return lastTake
    }

    private func adopt(_ take: LastTranscriptTake?) {
        lastText = take?.text
        lastTake = take
    }

    /// After the whole history is cleared: Paste Last falls back to the newest transcript left in the store, or to nothing
    /// when the store can't say. A Paste Last already waiting on the clipboard can't bring the old text back either.
    func forgetLast(from store: TranscriptStore?) {
        replaceLast(from: store)
    }

    /// After one take is deleted. Paste Last only changes if it was holding that take.
    func forgetLast(from store: TranscriptStore?, deleted id: String) {
        guard currentTake?.id == id else { return }
        replaceLast(from: store)
    }

    /// After text retention scrubbed every take that started before `cutoff`. Paste Last only changes if it was holding one.
    func forgetLast(from store: TranscriptStore?, startedBefore cutoff: Date) {
        guard let take = currentTake, take.startedAt < cutoff else { return }
        replaceLast(from: store)
    }

    private func replaceLast(from store: TranscriptStore?) {
        let fallback: LastTranscriptTake?
        do { fallback = try store?.lastTranscriptTake() } catch {
            Log.app.error("last transcript unavailable: \(error.localizedDescription, privacy: .public)")
            fallback = nil
        }
        let forgottenID = currentTake?.id
        forgetEpoch += 1
        if let text = lastText, deliveriesInFlight > 0 {
            forgottenTakes.append(Forgotten(text: text, takeID: forgottenID, fallback: fallback, epoch: forgetEpoch))
        }
        adopt(fallback)
    }

    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)? { focus.websiteHostReader(for: snapshot) }

    func snapshotApplication() -> FocusSnapshot {
        focus.snapshotApplication()
    }

    func snapshotFocus() -> FocusSnapshot {
        focus.snapshot()
    }

    func snapshotField() -> FocusSnapshot {
        focus.boundedSnapshot(budget: AccessibilityFocusReader.prePasteBudget)
    }

    /// The focused field when it is positively a secure (password) field. A failed read, or Secure Input alone, is not that.
    /// Nil while the screen is away: the read would be of the lock screen, not of a field.
    func secureDestination() -> FocusSnapshot? { secureDestination(lockScreen: .whenAway) }

    func secureDestination(lockScreen: LockScreenRule) -> FocusSnapshot? {
        guard !screenAway() else { return nil }
        let now = counted(focus.recheck(), lockScreen: lockScreen, awayBefore: false)
        return now.isSecure ? now : nil
    }

    func isConfirmedOrdinary(_ read: FocusSnapshot) -> Bool {
        guard read.isConfirmedNormalField, let element = read.element else { return false }
        return !focus.isLockScreenField(element)
    }

    func isLockScreenStart(_ read: FocusSnapshot, awaySince: Bool) -> Bool { isLockScreenRead(read, awayBefore: awaySince) }

    /// The app and focused element only, for the key-up note of where the take was meant to go.
    func snapshotIdentity() -> FocusSnapshot { snapshotIdentity(lockScreen: .whenAway) }

    func snapshotIdentity(lockScreen: LockScreenRule) -> FocusSnapshot {
        // `screenAway` asks the system nothing unless a notification already says away, so this costs an ordinary read nothing.
        let awayBefore = lockScreen == .whenAway && screenAway()
        return counted(focus.identitySnapshot(), lockScreen: lockScreen, awayBefore: awayBefore)
    }

    /// `read` as it counts for a take. With the screen away, the lock screen's own password field says nothing about where
    /// the take was meant to go, so a read of it is no answer at all. Any other secure field, or one whose owner can't be
    /// read, stays secure.
    private func counted(_ read: FocusSnapshot, lockScreen: LockScreenRule, awayBefore: Bool) -> FocusSnapshot {
        guard lockScreen != .counts, isLockScreenRead(read, awayBefore: awayBefore || lockScreen == .away) else { return read }
        return read.unread
    }

    /// Away counts before the read or after it: an unlock can land inside one. Only a secure field is worth asking about.
    private func isLockScreenRead(_ read: FocusSnapshot, awayBefore: Bool) -> Bool {
        guard read.isSecure, let element = read.element, awayBefore || screenAway() || liveScreenAway() else { return false }
        return focus.isLockScreenField(element)
    }

    /// Whether the lock landed in these reads: they saw the lock screen's field and no other secure one.
    private func sawOnlyLockScreen(_ reads: [FocusSnapshot], awayBefore: Bool = false) -> Bool {
        let secure = reads.filter(\.isSecure)
        return !secure.isEmpty && secure.allSatisfy { isLockScreenRead($0, awayBefore: awayBefore) }
    }

    var isSecureInputEnabled: Bool { focus.isSecureInputEnabled }

    /// The detailed start read for `base`, to run off the main actor within `budget`. Nil when the reader can't.
    func detailedFocusReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)? {
        focus.detailedSnapshotReader(for: base, budget: budget)
    }

    /// The text around the cursor in the focused field, for the cleanup pass. Nil for a secure field or when the app
    /// won't say. The text is used for one cleanup run and neither stored nor logged.
    func insertionContext() -> InsertionContext? {
        let now = focus.recheck()
        guard !now.isSecure, !focus.isSecureInputEnabled, let element = now.element else { return nil }
        return focus.insertionContext(of: element)
    }

    func clipboardReader() -> @Sendable () -> String? {
        clipboard.currentStringReader()
    }

    var clipboardQueue: DispatchQueue? { clipboard.serialQueue }

    func prepareForTermination() async {
        if let termination { await termination.value; return }
        closing = true
        batchGeneration += 1
        cancelVerification()
        let work = Task {
            let deadline = now() + .seconds(PasteboardSession.receiptCap)
            for _ in 0..<400 {
                guard deliveryActive, now() < deadline else { break }
                do { try await sleep(0.02) } catch { break }
            }
            if !deliveryActive, clipboard.holdsPaste(clipboard.pasteGeneration) {
                _ = await waitForPreviousPaste(clipboard.pasteGeneration, deadline: deadline)
            }
            clipboard.restoreForTermination()
        }
        termination = work
        await work.value
    }

    /// Pastes `text` into whatever has focus now. `startFocus` only decides `focusMoved`.
    ///
    /// Automatic pastes wait for the preceding clipboard lease; long pastes also wait between parts.
    /// The read-back runs after this returns and never posts a paste again.
    func deliver(_ text: String, startFocus: FocusSnapshot?) async -> DeliveryResult {
        await deliver(text, startFocus: startFocus, releaseFocus: nil)
    }

    /// With `releaseFocus`, what had focus when the key came up: delivery's own first read is compared against it, and a
    /// take typed after the user went elsewhere is held back for a Copy card without a second full read of the focus.
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?) async -> DeliveryResult {
        await deliver(text, startFocus: startFocus, releaseFocus: releaseFocus, take: nil)
    }

    /// With `take`, the dictation `text` came from: it becomes the last transcript's take at the moment the text does, so a
    /// later delivery of identical text can't borrow or lose the id.
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?) async -> DeliveryResult {
        await deliver(text, startFocus: startFocus, releaseFocus: releaseFocus, take: take, sawSecureInput: false, hold: nil)
    }

    /// With `sawSecureInput`, Secure Input was on at the take's start or release. Without the Accessibility grant that is the
    /// only sign of a password field, so such a take never reaches the clipboard.
    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool = false, hold: (@MainActor () -> Bool)?
    ) async -> DeliveryResult {
        await deliver(
            text, startFocus: startFocus, releaseFocus: releaseFocus, take: take, sawSecureInput: sawSecureInput, hold: hold,
            keepOut: nil)
    }

    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool, hold: (@MainActor () -> Bool)?, keepOut: (@MainActor (pid_t?) -> Bool)?
    ) async -> DeliveryResult {
        await deliver(
            text, startFocus: startFocus, releaseFocus: releaseFocus, take: take, droppedIfForgotten: false,
            sawSecureInput: sawSecureInput, hold: hold, keepOut: keepOut)
    }

    /// With `droppedIfForgotten`, text that Clear History, a delete or text retention forgot while this waited for the
    /// clipboard lease is dropped without a paste, a clipboard write or a card: the result is empty, like an empty delivery.
    private func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?, droppedIfForgotten: Bool,
        sawSecureInput: Bool = false, hold: (@MainActor () -> Bool)? = nil, keepOut: (@MainActor (pid_t?) -> Bool)? = nil
    ) async -> DeliveryResult {
        // Whether the take started or was released in a positively identified password field.
        let meantSecure = startFocus?.isSecure == true || releaseFocus?.isSecure == true
        let epoch = forgetEpoch
        deliveriesInFlight += 1
        defer {
            deliveriesInFlight -= 1
            if deliveriesInFlight == 0 { forgottenTakes.removeAll() }
        }
        var result = await performDelivery(
            text, startFocus: startFocus, releaseFocus: releaseFocus, take: take, forgetEpochToHonor: droppedIfForgotten ? epoch : nil,
            hold: hold, keepOut: keepOut, meantSecure: meantSecure, sawSecureInput: sawSecureInput)
        // Such a take that didn't go into a field keeps nothing: not Copy Last, and no card with its words.
        if meantSecure, !result.wentIn {
            discardRemembered(text, take: take)
            result = DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: result.focusMoved, target: result.target, finalText: "",
                withholdsTranscript: true)
        }
        // Ids, not text: a newly recorded take with identical text must keep its own id.
        if lastText == text, let forgotten = forgottenMatch(text, takeID: currentTake?.id, since: epoch) {
            adopt(forgotten.fallback)
        }
        result.startTargetKnown = startFocus?.element != nil
        return result
    }

    /// The newest forget after `epoch` that took this text and take id.
    private func forgottenMatch(_ text: String, takeID: String?, since epoch: Int) -> Forgotten? {
        forgottenTakes.last { $0.epoch > epoch && $0.text == text && $0.takeID == takeID }
    }

    private func performDelivery(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?, forgetEpochToHonor: Int? = nil,
        hold: (@MainActor () -> Bool)? = nil, keepOut: (@MainActor (pid_t?) -> Bool)? = nil, meantSecure: Bool, sawSecureInput: Bool
    ) async -> DeliveryResult {
        guard !text.isEmpty else {
            return DeliveryResult(method: .none, outcome: .unknown, focusMoved: false, target: nil, finalText: "")
        }
        // Before delivery starts: a screen that is away, or went away since the take was released, gets nothing.
        if screenAway() || hold?() == true {
            // A password field outranks the hold: nothing of the take is remembered for it.
            let lockScreen: LockScreenRule = hold?() == true ? .away : .whenAway
            if let secure = meantSecure ? (startFocus ?? releaseFocus) : secureDestination(lockScreen: lockScreen) {
                return DeliveryResult(
                    method: .none, outcome: .secureDiscard, focusMoved: false, target: secure, finalText: "", withholdsTranscript: true)
            }
            return heldResult(text, take: take, moved: false, target: nil)
        }
        // Without the grant macOS drops every key we post, so the take is left on the clipboard instead.
        var trusted = isTrusted()
        // Before the first Accessibility read, which can block: a key pressed during it must still count against typing.
        let inputAtStart = inputGeneration()
        let typingEpochAtStart = typingEpoch
        var now = focus.snapshot()
        // The lock can land inside that read, which then answers for the lock screen. The take is held, as above.
        if sawOnlyLockScreen([now], awayBefore: hold?() == true) {
            return heldResult(text, take: take, moved: false, target: nil, meantSecure: meantSecure)
        }
        if let releaseFocus, releaseFocus.hasChanged(to: now) {
            // A take meant for a password field keeps nothing, wherever focus went.
            if meantSecure {
                return DeliveryResult(
                    method: .none, outcome: .secureDiscard, focusMoved: true, target: nil, finalText: "", withholdsTranscript: true)
            }
            // The take is typed after the user went elsewhere: nothing is pasted, and the transcript waits on a Copy card.
            // With no grant nothing is typed anywhere, so it goes to the clipboard like any other.
            if trusted {
                setLast(text, take: take)
                return DeliveryResult(
                    method: .none, outcome: .failed(DeliveryResult.focusChangedReason), focusMoved: true, target: nil,
                    finalText: text)
            }
        }
        // Released in a password field and unreadable now: this can't be told from that field, and `hasChanged` passes a read
        // that found no element.
        if releaseFocus?.isSecure == true, now.element == nil || now.secureUnread {
            return DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: false, target: now, finalText: "", withholdsTranscript: true)
        }
        var secureInput = focus.isSecureInputEnabled
        var moved = startFocus?.hasChanged(to: now) ?? false
        // A first read that found no element can't tell field A from B: every later read still answers to the key-up element.
        let keyUpElement = now.element == nil ? releaseFocus?.element : nil
        // Whether the start counts as moved once the key-up field is adopted: a start in another field of the app does.
        let movedOnceAdopted: Bool = {
            guard let keyUpElement, let startFocus else { return false }
            var adopted = now
            adopted.element = keyUpElement
            return startFocus.hasChanged(to: adopted)
        }()
        if DeliveryDecision.decide(now: now, secureInput: secureInput) == .discardSecure {
            let blockedBySecureInput = secureInput && !now.isSecure
            return DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: moved, target: now, finalText: "",
                secureInputBlocked: blockedBySecureInput)
        }
        if !trusted, sawSecureInput { return secureInputRefusal(moved: moved, target: now) }
        guard !closing else {
            return DeliveryResult(
                method: .none, outcome: .failed("Mouthtype is quitting"),
                focusMoved: false, target: nil, finalText: text)
        }
        guard !deliveryActive else {
            return DeliveryResult(
                method: .none, outcome: .failed("Another paste is still in progress"),
                focusMoved: false, target: nil, finalText: text)
        }
        deliveryActive = true
        activeHold = hold
        activeKeepOut = keepOut
        defer {
            deliveryActive = false
            activeHold = nil
            activeKeepOut = nil
        }
        if let restrictedToPID, now.pid != restrictedToPID {
            Log.app.error("self-test focus moved; no paste or clipboard write")
            return DeliveryResult(method: .none, outcome: .failed("self-test focus moved"), focusMoved: true, target: nil, finalText: "")
        }
        let previous = clipboard.pasteGeneration
        if DeliveryDecision.decide(now: now, secureInput: secureInput) != .discardSecure,
            clipboard.holdsPaste(previous)
        {
            let settled = await waitForPreviousPaste(previous)
            // The history was cleared (or this take deleted or pruned) while waiting: nothing may paste, be written to the
            // clipboard, or reach a card, and the last transcript stays what the forget left it as.
            if let forgetEpochToHonor, forgottenMatch(text, takeID: take?.id, since: forgetEpochToHonor) != nil {
                return DeliveryResult(method: .none, outcome: .unknown, focusMoved: false, target: nil, finalText: "")
            }
            // The grant can go during that wait. Before the take is remembered below.
            trusted = trusted && isTrusted()
            if !trusted, sawSecureInput { return secureInputRefusal(moved: moved, target: now) }
            if Task.isCancelled {
                setLast(text, take: take)
                return DeliveryResult(
                    method: .none, outcome: .failed("Paste canceled"),
                    focusMoved: moved, target: now, finalText: text)
            }
            let awayBefore = screenAway()
            let checked = focus.snapshot()
            let checkedSecureInput = focus.isSecureInputEnabled
            if sawOnlyLockScreen([checked], awayBefore: awayBefore || activeHold?() == true) {
                return heldResult(text, take: take, moved: moved, target: now, meantSecure: meantSecure)
            }
            // The lookup that found no element has answered by now: the key-up field it finds is the one to hold to.
            if now.element == nil, let keyUpElement, checked.element == keyUpElement {
                now.element = keyUpElement
                moved = moved || movedOnceAdopted
            }
            if DeliveryDecision.decide(now: checked, secureInput: checkedSecureInput) == .discardSecure {
                let blockedBySecureInput = checkedSecureInput && !checked.isSecure
                return DeliveryResult(
                    method: .none, outcome: .secureDiscard,
                    focusMoved: moved || now.hasChanged(to: checked), target: checked, finalText: "",
                    secureInputBlocked: blockedBySecureInput)
            }
            setLast(text, take: take)
            guard !trusted || (checked.pid == now.pid && checked.bundleID == now.bundleID && checked.element == now.element) else {
                return DeliveryResult(
                    method: .none, outcome: .failed("Focus changed before paste"),
                    focusMoved: true, target: checked, finalText: text)
            }
            // The copy drops the unsettled lease, so it can't restore over the text.
            guard !trusted || settled else {
                return DeliveryResult(
                    method: .none, outcome: .failed("The previous paste has not settled. Copy this result after the app responds."),
                    focusMoved: moved, target: checked, finalText: text)
            }
            now = checked
            secureInput = checkedSecureInput
        }
        deliveryGeneration += 1
        let generation = deliveryGeneration
        lastVerdict = nil
        cancelVerification()

        if !trusted {
            return leaveForCommandV(
                text, take: take, moved: moved, now: now, meantSecure: meantSecure, sawSecureInput: sawSecureInput,
                forgetEpochToHonor: forgetEpochToHonor)
        }

        switch DeliveryDecision.decide(now: now, secureInput: secureInput) {
        case .discardSecure:
            let blockedBySecureInput = secureInput && !now.isSecure
            Log.app.info("secure field focused; transcript discarded")
            return DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: moved, target: now, finalText: "",
                secureInputBlocked: blockedBySecureInput)
        case .clipboardOnly:
            setLast(text, take: take)
            if !meantSecure { clipboard.copy(text) }
            Log.app.info("nothing frontmost; transcript left on the clipboard")
            return DeliveryResult(method: .clipboardOnly, outcome: .unknown, focusMoved: moved, target: now, finalText: text)
        case .paste:
            // A listed app gets key events and never the clipboard, so every refusal below is a Copy card, not a clipboard write.
            if let bundleID = now.bundleID, typesInsteadOfPaste(bundleID) {
                return await typeDelivery(
                    text, take: take, meantSecure: meantSecure, moved: moved, target: now, startInput: inputAtStart, epoch: typingEpochAtStart,
                    forgetEpochToHonor: forgetEpochToHonor, keyUpElement: keyUpElement, movedOnceAdopted: movedOnceAdopted,
                    sawSecureInput: sawSecureInput)
            }
            if now.focusOwnerDiffersFromFrontmost {
                return leaveOnClipboard(
                    text, because: "focus belongs to another process than the frontmost app", moved: moved, target: now, take: take,
                    meantSecure: meantSecure)
            }
            if PasteTargetPolicy.refuses(role: now.role, textSettable: now.isTextSettable) {
                setLast(text, take: take)
                if !meantSecure { clipboard.copy(text) }
                Log.app.info("focused \(now.role ?? "element", privacy: .public) can't take text; transcript left on the clipboard")
                return DeliveryResult(method: .clipboardOnly, outcome: .unknown, focusMoved: moved, target: now, finalText: text)
            }
            /// The pre-paste recheck. A key-up field it adopts also settles whether the start counts as moved, which is what
            /// keeps Return from firing into a field the take didn't start in.
            func recheckAdopting() -> DeliveryResult? {
                let blind = now.element == nil
                let failed = recheckBeforePaste(
                    text: text, take: take, meantSecure: meantSecure, moved: moved, now: &now, keyUpElement: keyUpElement)
                if blind, now.element != nil { moved = moved || movedOnceAdopted }
                return failed
            }
            // Saving the user's clipboard can wait on the app that copied it, so it is read off the main actor, under a time and
            // size budget, before anything below. Nothing has been written yet: a clipboard that can't be saved in time or
            // whole is left exactly as it is, and the transcript goes to the Copy card.
            /// The copy path, when the grant went while the clipboard was read. A password field's discard stands,
            /// and a canceled or quitting delivery writes nothing over the clipboard.
            func copiedIfTrustLost(_ failed: DeliveryResult?) -> DeliveryResult? {
                guard !isTrusted(), failed?.outcome != .secureDiscard, !Task.isCancelled, !closing else { return failed }
                return leaveForCommandV(
                    text, take: take, moved: moved, now: now, meantSecure: meantSecure, sawSecureInput: sawSecureInput,
                    forgetEpochToHonor: forgetEpochToHonor)
            }
            let unsaved = await prepareClipboard(
                text: text, take: take, moved: moved, now: now, forgetEpochToHonor: forgetEpochToHonor, meantSecure: meantSecure)
            if let failed = copiedIfTrustLost(unsaved) { return failed }
            let reliableReadBack = PasteTargetPolicy.unchangedProvesFailure(bundleID: now.bundleID)
            // Read fresh here: the cleanup pass awaited since its read, and the field can change without any key or click.
            var before = now.element.map { element in focus.prePaste { focus.textBeforeCursor(of: element) } } ?? .unknown
            var continuation = PasteBoundaryDiagnostic.Continuation.notNeeded
            if !reliableReadBack || before == .unknown {
                continuation = continuationCheck(for: now)
                if let preceding = continuation.character { before = .character(preceding) }
            }
            let spaced = Spacing.spaced(text, before: before)
            observeBoundary(
                PasteBoundaryDiagnostic(
                    before: before, continuation: continuation, original: text, spaced: spaced, target: now
                ))
            // Terminals stay plain: they would show the text either way, and a Return after one rests on the clipboard read.
            var formatted: FormattedPaste? = now.bundleID.flatMap { bundleID in
                formatsPaste(bundleID) && !PasteTargetPolicy.unconfirmedSendBundleIDs.contains(bundleID)
                    ? FormattedPaste.make(original: text, before: before) : nil
            }
            let keyCode = keys.pasteKeyCode()
            // Accessibility reads can wait on another app. Recheck before borrowing the clipboard or posting keys.
            // The baseline only feeds the read-back, so it is read only when someone is listening for the verdict.
            let fieldBefore =
                onVerified != nil && PasteTargetPolicy.supportsReadBack(bundleID: now.bundleID)
                ? now.element.map { element in
                    focus.prePaste {
                        focus.readField(
                            of: element, plan: FieldReadPlan(pasteUnits: (formatted?.plain ?? spaced).utf16.count, baseline: nil))
                    }
                } : nil
            // With the field's text in hand the read-back can tell when the target has taken the paste, so the
            // clipboard waits for that instead of trusting the first read of the promise, which may be a sync's.
            let holdForField = fieldBefore?.value != nil
            // After the baseline, whose length says whether there is text past the caret. A split paste stays plain.
            if let words = formatted?.plain, !(chunkedPaste(now.bundleID) && spaced.utf8.count > PasteChunks.byteLimit) {
                formatted?.style = pasteStyle(for: now, secure: meantSecure, pasting: words, length: fieldBefore?.length)
            }
            if let failed = recheckAdopting() { return failed }
            // Before any clipboard write: the no-paste-key fallback below puts the transcript on the clipboard.
            if keyCode == nil, screenHeld() { return heldResult(spaced, raw: text, take: take, moved: moved, target: now, meantSecure: meantSecure) }
            guard let keyCode else {
                if !meantSecure { clipboard.copy(spaced) }
                Log.app.error("no key types v in this keyboard layout; transcript left on the clipboard")
                return DeliveryResult(
                    method: .clipboardOnly, outcome: .failed("no paste key in this keyboard layout"),
                    focusMoved: moved, target: now, finalText: spaced
                )
            }
            // The clipboard can change between the read above and the chord (another app copying lazily provided data). The
            // fresh read goes through the same bounded off-main path, never a synchronous one on the main actor.
            if clipboard.needsFreshSnapshot {
                let unsaved = await prepareClipboard(
                    text: text, take: take, moved: moved, now: now, forgetEpochToHonor: forgetEpochToHonor, meantSecure: meantSecure)
                if let failed = copiedIfTrustLost(unsaved) { return failed }
                // The read suspended: the field and Secure Input checks above are stale, so they run again.
                if let failed = recheckAdopting() { return failed }
            }
            // Every await above has returned: the last look before the chord.
            if screenHeld() { return heldResult(spaced, raw: text, take: take, moved: moved, target: now, meantSecure: meantSecure) }
            if keptOut(now.pid) { return keptOutResult(text, take: take, moved: moved, target: now) }
            let split = chunkedPaste(now.bundleID) && spaced.utf8.count > PasteChunks.byteLimit
            // A split paste stays plain. `pasted` is what the field should end up holding.
            let rich = split ? nil : formatted
            let pasted = rich?.plain ?? spaced
            if split {
                guard let parts = PasteChunks.parts(spaced), inputGeneration() != nil else {
                    if !meantSecure { clipboard.copy(spaced) }
                    return DeliveryResult(
                        method: .clipboardOnly, outcome: .failed("Long paste cannot be split safely"),
                        focusMoved: moved, target: now, finalText: spaced)
                }
                switch await pasteInParts(parts, transcript: spaced, keyCode: keyCode, target: now, secure: meantSecure) {
                case .complete: break
                case let .notLanded(reason):
                    Log.app.info("clipboard not borrowed: \(reason, privacy: .public)")
                    return DeliveryResult(
                        method: .none, outcome: .failed("\(reason). Copy this result to paste it."),
                        focusMoved: moved, target: now, finalText: spaced)
                case let .held(rest):
                    lastPaste = nil
                    // Some chunks may already be in the field: only the unpasted rest goes to the Copy card.
                    // Chunks already in the field can't be taken back, so only a hold before the first one is a discard.
                    var held = heldResult(
                        spaced, raw: text, take: take, moved: moved, target: now, meantSecure: meantSecure && rest.utf8.count == spaced.utf8.count)
                    if rest.utf8.count < spaced.utf8.count {
                        held.method = .paste
                        held.untypedText = rest
                    }
                    return held
                case let .partial(rest):
                    lastPaste = nil
                    var partial = DeliveryResult(
                        method: .paste, outcome: .partialPaste,
                        focusMoved: moved, target: now, finalText: spaced)
                    // Only what was never sent: the chunks already in the field aren't offered again.
                    partial.untypedText = rest
                    return partial
                }
            } else if !clipboard.paste(
                pasted, keyCode: keyCode, targetPID: now.pid, holdForField: holdForField, transcript: rich == nil ? nil : spaced,
                secure: meantSecure, formatted: rich,
                proceed: { [unowned self] in !screenHeldLive() })
            {
                if let reason = clipboard.takeRefusal() {
                    if reason == PasteboardSession.heldRefusal {
                        return heldResult(spaced, raw: text, take: take, moved: moved, target: now, meantSecure: meantSecure)
                    }
                    Log.app.info("clipboard not borrowed: \(reason, privacy: .public)")
                    return DeliveryResult(
                        method: .none, outcome: .failed("\(reason). Copy this result to paste it."),
                        focusMoved: moved, target: now, finalText: spaced)
                }
                if !meantSecure { clipboard.copy(spaced) }
                Log.app.error("could not post the paste event; transcript left on the clipboard")
                return DeliveryResult(
                    method: .clipboardOnly, outcome: .failed("paste event could not be posted"),
                    focusMoved: moved, target: now, finalText: spaced
                )
            }
            let afterInput = inputGeneration()
            let lease = clipboard.pasteGeneration
            pasteStamp = (generation, lease, afterInput, self.now())
            if let pid = now.pid, let last = pasted.last {
                lastPaste = LastPaste(
                    pid: pid, bundleID: now.bundleID, element: now.element, finalCharacter: last, date: self.now(),
                    inputGeneration: afterInput
                )
            }
            startVerification(
                generation: generation, pasted: pasted, unmarked: rich?.unmarked, target: now, lease: lease,
                baseline: fieldBefore.map {
                    PasteVerifier.Baseline(
                        reading: $0, input: afterInput,
                        unchangedProvesFailure: reliableReadBack && !split && !$0.windowed)
                },
                secureTake: meantSecure ? (text, take) : nil
            )
            return DeliveryResult(
                method: .paste, outcome: .unknown, focusMoved: moved, target: now, finalText: spaced,
                verificationID: generation, transcriptStaysOnClipboard: clipboard.transcriptStays, fieldText: rich?.plain,
                fieldMayDropNumbers: rich?.numbered == true
            )
        }
    }

    /// The font a formatted paste takes on. Read only from a field whose security is known and ordinary, and before the
    /// rechecks, so nothing comes between the last of them and the key press.
    private func pasteStyle(for target: FocusSnapshot, secure: Bool, pasting words: String, length: Int?) -> PasteStyle? {
        guard !secure, !target.isSecure, !target.secureUnread, !focus.isSecureInputEnabled, let element = target.element else {
            return nil
        }
        let letters = words.unicodeScalars.filter(\.properties.isAlphabetic)
        let latin = letters.filter { $0.value < 0x250 }.count * 2 >= letters.count
        return focus.prePaste { focus.pasteStyle(of: element, length: length, latin: latin) }
    }

    /// The focused-field, secure-field and Secure Input checks that run right before the chord, and again after a second
    /// clipboard read suspended. Nil means the paste may go ahead; otherwise the delivery ends with the returned result.
    ///
    /// The start and each read say whether an element was found, there is none, or the lookup failed. A failed lookup is
    /// never taken for "none", and a transition or secure field seen by any read stands even if a later read fails.
    ///
    /// A start with no element that a read then finds in the key-up field takes that element on as its own, so every
    /// later guard compares against the field and not against the lookup that timed out.
    private func recheckBeforePaste(
        text: String, take: LastTranscriptTake?, meantSecure: Bool, moved: Bool, now: inout FocusSnapshot, typed: Bool = false,
        keyUpElement: FocusedElement? = nil
    ) -> DeliveryResult? {
        var checked = now
        // An element other than the key-up one is a move when the start saw none. No element at all is not: that read just timed out.
        func leftKeyUpField(_ read: FocusSnapshot) -> Bool {
            guard now.element == nil, let keyUpElement, let found = read.element else { return false }
            return found != keyUpElement
        }
        // Read even when the first snapshot had no element: an app that exposes none at the start can expose one by now.
        let awayBefore = screenAway()
        let light = focus.prePaste { focus.recheck() }
        // Secure Input is read after the lookups, never before or from the start: it can turn on while they wait.
        var secureInput = focus.isSecureInputEnabled
        // Every read is compared to the last one that answered, not only to the start, so a change between two reads in
        // the chain can't hide behind a start that never knew the element.
        var anchor = now
        var transitioned = Self.focusTransition(from: now, to: light) || leftKeyUpField(light)
        if light.elementLookup != .unknown { anchor = light }
        // Any read that found an element without finishing its secure-status reads can't rule out a password field.
        var secureUnknown = light.secureUnknown
        var reads = [light]
        let steady =
            !transitioned && !secureUnknown && (now.elementLookup != .element || light.element == now.element)
            && !light.isSecure && !light.focusOwnerDiffersFromFrontmost && !secureInput
        // Anything unsteady gets the full read, so the guards and the reported target see the whole snapshot. It runs under
        // one aggregate budget, so an app that exposes an element and then stalls on its attributes can't hold the main actor.
        if !steady {
            checked = focus.boundedSnapshot(budget: AccessibilityFocusReader.prePasteBudget)
            reads.append(checked)
            secureInput = focus.isSecureInputEnabled
            transitioned =
                transitioned || Self.focusTransition(from: now, to: checked) || Self.focusTransition(from: anchor, to: checked)
                || leftKeyUpField(checked)
            secureUnknown = secureUnknown || checked.secureUnknown
            // The full read can only add detail. A secure field or owner mismatch the light read saw stands
            // even if the full read's secure or ancestry lookups fail.
            checked.isSecure = checked.isSecure || light.isSecure
            if light.focusOwnerDiffersFromFrontmost {
                checked.focusedOwnerPID = light.focusedOwnerPID
                checked.focusedApplicationPID = light.focusedApplicationPID
            }
        }
        if sawOnlyLockScreen(reads, awayBefore: awayBefore || activeHold?() == true) {
            return heldResult(text, take: take, moved: moved, target: now, meantSecure: meantSecure)
        }
        if DeliveryDecision.decide(now: checked, secureInput: secureInput) == .discardSecure {
            let blockedBySecureInput = secureInput && !checked.isSecure
            // A first recheck that passed already remembered this take; a discard on the second must not leave it to Copy
            // Last or Paste Last. Keyed on the take, so an earlier take with identical text stays.
            let takeID = take?.text == text ? take?.id : nil
            if lastText == text, lastTake?.id == takeID { adopt(nil) }
            return DeliveryResult(
                method: .none, outcome: .secureDiscard,
                focusMoved: moved || transitioned || now.hasChanged(to: checked), target: checked, finalText: "",
                secureInputBlocked: blockedBySecureInput)
        }
        setLast(text, take: take)
        if secureUnknown {
            Log.app.info("secure status unconfirmed during paste preparation; no paste or clipboard write")
            return DeliveryResult(
                method: .none, outcome: .failed("Couldn't confirm the field is safe to paste into"),
                focusMoved: moved || transitioned, target: checked, finalText: text)
        }
        // Checked after the secure-unknown guard: a field whose secure status is unread must not get the transcript on the
        // system clipboard just because another process owns focus.
        if checked.focusOwnerDiffersFromFrontmost {
            if typed {
                return DeliveryResult(
                    method: .none, outcome: .failed("Focus moved to another process before typing"),
                    focusMoved: true, target: checked, finalText: text)
            }
            return leaveOnClipboard(
                text, because: "focus moved to another process during paste preparation",
                moved: moved || now.hasChanged(to: checked), target: checked, take: take, meantSecure: meantSecure)
        }
        // An element the start had must still be the one in focus, as before the lookup could tell none from failed.
        let lostElement = now.elementLookup == .element && checked.element != now.element
        guard !transitioned, !lostElement, checked.pid == now.pid, checked.bundleID == now.bundleID else {
            Log.app.info("focus changed during paste preparation; no paste or clipboard write")
            return DeliveryResult(
                method: .none, outcome: .failed("Focus changed before paste"),
                focusMoved: true, target: checked, finalText: text)
        }
        if now.element == nil, let keyUpElement, let found = checked.element ?? light.element, found == keyUpElement {
            now.element = found
        }
        if typed { typedPreflightElement = checked.element ?? light.element }
        return nil
    }

    /// Types `text` into the focused field as Unicode key events, never touching the clipboard.
    ///
    /// Every guard the paste runs runs here: the secure-field and Secure Input checks, the focus and owner recheck, and the
    /// monotonic deadline. The same recheck then runs before every chunk, the first included, plus the cancel, batch and
    /// user-input checks, so typing stops the moment focus leaves the field and the rest goes to the Copy card
    /// (`untypedText`, the exact suffix of the delivered string).
    ///
    /// Line breaks go as Shift+Return, so a chat composer gets a new line instead of a send.
    ///
    /// The read-back verdict is built on a paste's clipboard lease and receipt, so it does not apply here. A typed delivery
    /// is unconfirmed: no verification starts and `armReturn` sends nothing after it.
    private func typeDelivery(
        _ text: String, take: LastTranscriptTake?, meantSecure: Bool, moved: Bool, target: FocusSnapshot, startInput: UInt64?, epoch: Int,
        forgetEpochToHonor: Int? = nil, keyUpElement: FocusedElement? = nil, movedOnceAdopted: Bool = false, sawSecureInput: Bool
    ) async -> DeliveryResult {
        var target = target
        var moved = moved
        // The baseline came from the very start of the delivery, before any Accessibility read.
        guard let startInput else {
            Log.app.info("typed delivery skipped: the real-input count is unavailable")
            setLast(text, take: take)
            return DeliveryResult(
                method: .none, outcome: .failed("Mouthtype can't watch for your typing here, so it didn't type"),
                focusMoved: moved, target: target, finalText: text)
        }
        let batch = batchGeneration
        if PasteTargetPolicy.refuses(role: target.role, textSettable: target.isTextSettable) {
            setLast(text, take: take)
            return DeliveryResult(
                method: .none, outcome: .failed("The focused \(target.role ?? "element") can't take text"),
                focusMoved: moved, target: target, finalText: text)
        }
        var before = target.element.map { element in focus.prePaste { focus.textBeforeCursor(of: element) } } ?? .unknown
        var continuation = PasteBoundaryDiagnostic.Continuation.notNeeded
        if before == .unknown {
            continuation = continuationCheck(for: target)
            if let preceding = continuation.character { before = .character(preceding) }
        }
        let spaced = Spacing.spaced(text, before: before)
        observeBoundary(PasteBoundaryDiagnostic(before: before, continuation: continuation, original: text, spaced: spaced, target: target))
        // The text-before read can wait on another app, so the guards run after it.
        typedPreflightElement = nil
        let blind = target.element == nil
        if let failed = recheckBeforePaste(
            text: text, take: take, meantSecure: meantSecure, moved: moved, now: &target, typed: true, keyUpElement: keyUpElement)
        {
            return failed
        }
        if blind, target.element != nil { moved = moved || movedOnceAdopted }
        // The first element any check identifies is the one every later chunk must match.
        var pinned = target.element ?? typedPreflightElement
        typedPreflightElement = nil
        guard let pid = target.pid, pid > 0 else {
            return DeliveryResult(
                method: .none, outcome: .failed("No app to type into"), focusMoved: moved, target: target, finalText: spaced)
        }

        // The last look before the first key, while nothing has been typed.
        if !isTrusted() {
            return leaveForCommandV(
                text, take: take, moved: moved, now: target, meantSecure: meantSecure, sawSecureInput: sawSecureInput,
                forgetEpochToHonor: forgetEpochToHonor)
        }
        if keptOut(pid) { return keptOutResult(text, take: take, moved: moved, target: target) }
        let segments = TypedChunks.segments(spaced)
        let deadline = self.now().advanced(by: .seconds(Self.typedDeadline))
        var typed = 0
        var stop: (reason: String, focusMoved: Bool)?
        while typed < segments.count {
            // A take that History deleted (or Clear History or retention forgot) since this began is typed no further, and
            // nothing of it is offered back. Matched on the take, so identical text from another take still types.
            if let forgetEpochToHonor, forgottenMatch(text, takeID: take?.id, since: forgetEpochToHonor) != nil {
                Log.app.info("typed delivery stopped: the take was forgotten")
                lastPaste = nil
                return DeliveryResult(method: typed > 0 ? .typed : .none, outcome: .unknown, focusMoved: moved, target: target, finalText: "")
            }
            if let blocked = typingBlocker(
                target, meantSecure: meantSecure, pinned: &pinned, keyUpElement: keyUpElement, startInput: startInput, batch: batch,
                epoch: epoch, deadline: deadline
            ) {
                stop = blocked
                break
            }
            let posted: Bool
            switch segments[typed].piece {
            case let .text(chunk): posted = clipboard.postText(chunk, targetPID: pid)
            case .newline: posted = clipboard.postShiftReturn(targetPID: pid)
            }
            guard posted else { stop = ("A key event could not be posted", false); break }
            typed += 1
            if typed < segments.count {
                do { try await sleep(Self.typedChunkDelay) } catch { stop = ("Typing was canceled", false); break }
            }
        }

        guard let stop else {
            if let last = spaced.last {
                lastPaste = LastPaste(
                    pid: pid, bundleID: target.bundleID, element: target.element, finalCharacter: last, date: now(),
                    inputGeneration: inputGeneration())
            }
            return DeliveryResult(method: .typed, outcome: .unknown, focusMoved: moved, target: target, finalText: spaced)
        }
        Log.app.info("typed delivery stopped: \(stop.reason, privacy: .public)")
        lastPaste = nil
        guard typed > 0 else {
            // Paste Last re-delivers a take that is already remembered and in History: it stops with nothing typed and leaves
            // that take, and its Copy fallback, alone.
            if stop.reason == Self.secureStopReason, forgetEpochToHonor == nil {
                // A field confirmed secure took focus before anything was typed: like a secure field at the start, the take
                // is dropped, not left to Copy Last or Paste Last, and its History row is scrubbed.
                let takeID = take?.text == text ? take?.id : nil
                if lastText == text, lastTake?.id == takeID { adopt(nil) }
                return DeliveryResult(
                    method: .none, outcome: .secureDiscard, focusMoved: moved || stop.focusMoved, target: target, finalText: "",
                    withholdsTranscript: true)
            }
            return DeliveryResult(
                method: .none, outcome: .failed(stop.reason), focusMoved: moved || stop.focusMoved, target: target, finalText: spaced)
        }
        var result = DeliveryResult(
            method: .typed, outcome: .partialPaste, focusMoved: moved || stop.focusMoved, target: target, finalText: spaced)
        // The exact rest of the delivered string, so a \r\n that wasn't reached is still \r\n.
        result.untypedText = String(spaced[segments[typed].range.lowerBound...])
        // A lock during an Accessibility read that timed out or came back unknown ends in a stop that returns before the live
        // screen check runs, so ask the system here: the controller keys restoring the cut send phrase on this flag. A
        // confirmed field change, a secure field, a cancel or a quit keeps its own reason.
        result.stoppedByScreenAway =
            stop.reason == DeliveryResult.screenAwayReason
            || ((stop.reason == Self.unconfirmedFocusStopReason || stop.reason == Self.unconfirmedSecureStopReason) && screenHeldLive())
        return result
    }

    /// What `typingBlocker` reports when the focused field is positively a secure field, as distinct from Secure Input alone.
    private static let secureStopReason = "A password field took focus"
    /// The focused-element or secure-status read timed out or came back incomplete, as opposed to positively showing a
    /// change. Only these two can be a lock that the read ran into.
    private static let unconfirmedFocusStopReason = "Couldn't confirm focus stayed in the field"
    private static let unconfirmedSecureStopReason = "Couldn't confirm the field isn't secure"

    /// Why typing must not continue now, or nil when every guard holds. The quit, screen and cancel checks come first, then
    /// the Accessibility reads, then the deadline and the input count, so time spent in a read counts. Run before every
    /// chunk, the first included.
    private func typingBlocker(
        _ target: FocusSnapshot, meantSecure: Bool, pinned: inout FocusedElement?, keyUpElement: FocusedElement?, startInput: UInt64,
        batch: Int, epoch: Int, deadline: ContinuousClock.Instant
    ) -> (reason: String, focusMoved: Bool)? {
        // `batchGeneration` is what Quit and a new recording invalidate (`cancelVerification`, `prepareForTermination`).
        guard !closing else { return ("Mouthtype is quitting", false) }
        guard !Task.isCancelled, batchGeneration == batch else { return ("Typing was canceled", false) }
        // Before the epoch check: a lock cancels the pending Return first, which bumps `typingEpoch`, and the stop must still
        // read as the screen going away so the cut send phrase is kept.
        guard !screenHeld() else { return (DeliveryResult.screenAwayReason, false) }
        guard !keptOut(target.pid) else { return (DeliveryResult.scratchpadFocusedReason, true) }
        guard typingEpoch == epoch else { return ("Typing was canceled", false) }
        let fresh = focus.prePaste { focus.recheck() }
        // The lock screen's field is the screen going away, unless the take was meant for a password field already.
        if !meantSecure, sawOnlyLockScreen([fresh], awayBefore: activeHold?() == true) { return (DeliveryResult.screenAwayReason, false) }
        guard !fresh.isSecure else { return (Self.secureStopReason, true) }
        guard !focus.isSecureInputEnabled else { return ("A secure field took focus", true) }
        guard !Self.focusTransition(from: target, to: fresh), !fresh.focusOwnerDiffersFromFrontmost else {
            return ("Focus moved while typing", true)
        }
        // An element that was identified must still answer as the same element; one first seen now becomes the one to match. A lookup that failed or timed out can't show
        // focus stayed put, so it stops typing (fail closed).
        if let known = pinned {
            guard fresh.element == known else {
                // A lookup that failed is unknown; any other answer (another element, or none) is a positive change.
                return fresh.element == nil && fresh.lookupFailed ? (Self.unconfirmedFocusStopReason, true) : ("Focus moved while typing", true)
            }
        } else if let found = fresh.element {
            // The start saw no element: the first one seen must still be the field the key came up in.
            if target.element == nil, let keyUpElement, found != keyUpElement { return ("Focus moved while typing", true) }
            pinned = found
        }
        // After the focus checks, so a confirmed change is never hidden by an incomplete secure read of the new field. Only
        // an incomplete read of the same element is a stop a lock can explain.
        guard !fresh.secureUnknown else { return (Self.unconfirmedSecureStopReason, true) }
        // The very last reads, so time spent in the Accessibility calls above counts.
        guard now() <= deadline else { return ("Typing took too long", false) }
        guard let input = inputGeneration() else { return ("Mouthtype can't watch for your typing here", false) }
        guard input == startInput else { return ("You typed or clicked while Mouthtype was typing", true) }
        // With the grant gone macOS drops the rest of the keys without a word.
        guard isTrusted() else { return ("Accessibility access was turned off", false) }
        // After the last Accessibility read, immediately before the event.
        guard !screenHeldLive() else { return (DeliveryResult.screenAwayReason, false) }
        return nil
    }

    /// Whether a read shows focus having moved off the start: another app, a different element, or an element where the
    /// start found none. A start whose lookup failed can't be moved from by an element appearing. An element that was there and is now
    /// answered absent is a change too; one that merely failed to answer is not.
    private static func focusTransition(from start: FocusSnapshot, to read: FocusSnapshot) -> Bool {
        if read.pid != start.pid || read.bundleID != start.bundleID { return true }
        switch start.elementLookup {
        case .element: return read.elementLookup == .absent || (read.element != nil && read.element != start.element)
        case .absent: return read.element != nil
        case .unknown: return false
        }
    }

    /// Saves the user's clipboard off the main actor, then checks nothing moved while it was read. Nil means go ahead;
    /// otherwise the delivery ends with the returned result and the clipboard is as the user left it.
    private func prepareClipboard(
        text: String, take: LastTranscriptTake?, moved: Bool, now: FocusSnapshot, forgetEpochToHonor: Int?, meantSecure: Bool
    ) async -> DeliveryResult? {
        let prepared = await clipboard.prepareForPaste()
        // The history was cleared (or this take deleted or pruned) while the clipboard was being read: nothing may paste,
        // be written to the clipboard, or reach a card.
        if prepared != .ready, let forgetEpochToHonor, forgottenMatch(text, takeID: take?.id, since: forgetEpochToHonor) != nil {
            return DeliveryResult(method: .none, outcome: .unknown, focusMoved: false, target: nil, finalText: "")
        }
        if case let .unavailable(reason) = prepared {
            Log.app.info("clipboard not borrowed: \(reason, privacy: .public)")
            // The read can outlast a lock or sleep. A held take tied to a password field gets the secure discard here too,
            // not a remembered take and a Copy card.
            if meantSecure, screenHeldLive() { return heldResult(text, take: take, moved: moved, target: now, meantSecure: true) }
            setLast(text, take: take)
            return DeliveryResult(
                method: .none, outcome: .failed("\(reason). Copy this result to paste it."),
                focusMoved: moved, target: now, finalText: text)
        }
        if prepared == .waited {
            // Focus can move while that read waits. The cheap read needs no Accessibility call; the element and
            // secure checks below still run against `now` before the chord.
            if Task.isCancelled {
                if meantSecure, screenHeldLive() { return heldResult(text, take: take, moved: moved, target: now, meantSecure: true) }
                setLast(text, take: take)
                return DeliveryResult(
                    method: .none, outcome: .failed("Paste canceled"), focusMoved: moved, target: now, finalText: text)
            }
            let frontmost = focus.snapshotApplication()
            guard frontmost.pid == now.pid, frontmost.bundleID == now.bundleID else {
                Log.app.info("focus changed while the clipboard was read; no paste or clipboard write")
                if meantSecure, screenHeldLive() { return heldResult(text, take: take, moved: true, target: frontmost, meantSecure: true) }
                setLast(text, take: take)
                return DeliveryResult(
                    method: .none, outcome: .failed("Focus changed before paste"), focusMoved: true, target: frontmost,
                    finalText: text)
            }
        }
        return nil
    }

    /// The result for a take kept out of Mouthtype's own editor: nothing is sent and the words wait on a Copy card.
    private func keptOutResult(_ text: String, take: LastTranscriptTake?, moved: Bool, target: FocusSnapshot) -> DeliveryResult {
        setLast(text, take: take)
        return DeliveryResult(
            method: .none, outcome: .failed(DeliveryResult.scratchpadFocusedReason), focusMoved: moved, target: target, finalText: text)
    }

    /// The result for a take Secure Input keeps off the clipboard: the card says so and offers Copy.
    private func secureInputRefusal(moved: Bool, target: FocusSnapshot) -> DeliveryResult {
        DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: moved, target: target, finalText: "", secureInputBlocked: true)
    }

    /// Leaves the take on the clipboard for the user to paste, when there is no Accessibility grant. `now` is the last read
    /// of the focus. Every protection is asked here, as the grant can go partway through a delivery.
    private func leaveForCommandV(
        _ text: String, take: LastTranscriptTake?, moved: Bool, now: FocusSnapshot, meantSecure: Bool, sawSecureInput: Bool,
        forgetEpochToHonor: Int?
    ) -> DeliveryResult {
        if let forgetEpochToHonor, forgottenMatch(text, takeID: take?.id, since: forgetEpochToHonor) != nil {
            return DeliveryResult(method: .none, outcome: .unknown, focusMoved: false, target: nil, finalText: "")
        }
        // Before any clipboard write: a take meant for a password field never reaches it.
        if meantSecure {
            return DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: moved, target: now, finalText: "", withholdsTranscript: true)
        }
        let secureInput = focus.isSecureInputEnabled
        if sawSecureInput || DeliveryDecision.decide(now: now, secureInput: secureInput) == .discardSecure {
            // A step before this one may have remembered the take. Paste Last keeps the take it is re-delivering.
            if forgetEpochToHonor == nil { discardRemembered(text, take: take) }
            return DeliveryResult(
                method: .none, outcome: .secureDiscard, focusMoved: moved, target: now, finalText: "",
                secureInputBlocked: !now.isSecure)
        }
        // The system is asked too: a lock's notification can still be queued, and this card leaves by itself.
        if screenHeldLive() { return heldResult(text, take: take, moved: moved, target: now) }
        setLast(text, take: take)
        clipboard.copy(text)
        Log.app.info("no Accessibility access; transcript left on the clipboard")
        return DeliveryResult(
            method: .clipboardOnly, outcome: .unknown, focusMoved: moved, target: now, finalText: text, needsAccessibility: true)
    }

    private func leaveOnClipboard(
        _ text: String, because reason: String, moved: Bool, target: FocusSnapshot, take: LastTranscriptTake?, meantSecure: Bool
    ) -> DeliveryResult {
        setLast(text, take: take)
        if !meantSecure { clipboard.copy(text) }
        Log.app.info("\(reason, privacy: .public); transcript left on the clipboard")
        return DeliveryResult(method: .clipboardOnly, outcome: .unknown, focusMoved: moved, target: target, finalText: text)
    }

    private func waitForPreviousPaste(_ lease: Int, deadline suppliedDeadline: ContinuousClock.Instant? = nil) async -> Bool {
        let generation = batchGeneration
        let deadline = suppliedDeadline ?? now() + .seconds(PasteboardSession.receiptCap)
        func mayContinue() -> Bool {
            !Task.isCancelled && batchGeneration == generation && now() < deadline
                && (clipboard.holdsPaste(lease) || clipboard.wasRestored(lease))
        }
        // A paste into a readable field keeps the clipboard until the field shows its text; the receipts settling is not
        // the end of the lease while that hold is on. Bounded by the same deadline.
        func holdLifted() async throws -> Bool {
            // The hold lifts by `fieldHoldCap` at the latest; the poll bound is that, with room, so a hold that never
            // lifts can't keep this waiting.
            let polls = Int(((PasteboardSession.fieldHoldCap + 0.5) / 0.02).rounded(.up))
            for _ in 0..<polls where clipboard.fieldHeld {
                guard mayContinue() else { return false }
                try await sleep(0.02)
            }
            return mayContinue()
        }
        do {
            let polls = Int((PasteboardSession.receiptCap / 0.02).rounded(.up))
            for _ in 0..<polls {
                guard mayContinue() else { return false }
                if clipboard.wasRestored(lease) {
                    return clipboard.firstReceiptMs != nil || clipboard.hadEarlyRead || clipboard.fieldConfirmed
                }
                if clipboard.firstReceiptMs != nil {
                    for _ in 0..<40 {
                        guard mayContinue() else { return false }
                        if clipboard.wasRestored(lease) { return true }
                        let reads = clipboard.readCount
                        try await sleep(PasteboardSession.receiptSettle)
                        guard mayContinue() else { return false }
                        if clipboard.readCount == reads { return try await holdLifted() }
                    }
                    return false
                }
                if clipboard.hadEarlyRead {
                    try await sleep(PasteboardSession.unobservedDelay)
                    return try await holdLifted()
                }
                try await sleep(0.02)
            }
        } catch { return false }
        return false
    }

    /// How long a split paste may take in all. Every part waits at least its settle, so a long take needs more than the
    /// floor; the ceiling still ends a paste into an app that has all but stopped reading.
    static func splitPasteBudget(parts: Int) -> Duration {
        min(max(.seconds(8), .milliseconds(500) * parts), .seconds(60))
    }

    private enum PartsOutcome {
        case complete
        /// Some chunks were pasted and a later one stopped; the associated text starts at the first chunk not sent.
        case partial(rest: String)
        /// The clipboard refused the first chunk before any chord went out: nothing landed and nothing was written.
        case notLanded(String)
        /// The screen went away before a chord; the associated text is the part not yet pasted.
        case held(rest: String)
    }

    private func pasteInParts(
        _ parts: [String], transcript: String, keyCode: CGKeyCode, target: FocusSnapshot, secure: Bool
    ) async -> PartsOutcome {
        clipboard.beginBatch()
        defer {
            clipboard.finishBatch()
        }
        let input = inputGeneration()
        let generation = batchGeneration
        // The injected clock, so a stalled main thread in a test can't spend the budget.
        let deadline = now() + Self.splitPasteBudget(parts: parts.count)
        /// What every wait loop checks, none of it over Accessibility: the take, the clock, the user's input, secure input and
        /// the frontmost app. Polling for a receipt every 20 ms must not cost a focus read each time.
        func mayWait() -> Bool {
            !Task.isCancelled && generation == batchGeneration && now() < deadline
                && input != nil && inputGeneration() == input && !focus.isSecureInputEnabled
                && focus.snapshotApplication().pid == target.pid
        }
        /// The full, window-aware read, which runs before each chord and nowhere else. The cheap guards come first, and
        /// the ones an Accessibility read can outlast are checked again after it.
        func mayPost() -> Bool {
            guard mayWait(), isTrusted() else { return false }
            let current = focus.snapshot()
            return !Task.isCancelled && now() < deadline && inputGeneration() == input && !focus.isSecureInputEnabled
                && !current.isSecure && !current.focusOwnerDiffersFromFrontmost
                && current.pid == target.pid && current.bundleID == target.bundleID
                // A title the start never read is unknown, not a mismatch. The element still has to be the one pasted into.
                && (current.windowTitle == target.windowTitle || target.windowTitle == nil && target.element != nil)
                && current.element == target.element
        }
        var posted = false
        /// The first chunk not yet sent.
        var next = 0
        /// Why the batch stopped: a screen that went away gets its own card, whatever else failed with it.
        func stop() -> PartsOutcome {
            let rest = parts[next...].joined()
            if screenHeldLive() { return .held(rest: rest) }
            // With no chord sent, a take meant for a password field was refused, not partly pasted.
            return secure && !posted ? .notLanded("Nothing was pasted") : .partial(rest: rest)
        }
        /// A posted chunk the target never read goes back into the rest, unless the screen went away: that interrupts the
        /// wait like any other, and the chord is already on its way.
        func unread(_ index: Int) -> PartsOutcome {
            if !screenHeldLive() { next = index }
            return stop()
        }
        for (index, part) in parts.enumerated() {
            if screenHeld() || keptOut(target.pid) { return stop() }
            guard mayPost() else { return stop() }
            // The live screen read runs inside `paste`, after the clipboard write and right before the chord.
            guard
                clipboard.paste(
                    part, keyCode: keyCode, targetPID: target.pid, transcript: transcript, secure: secure,
                    proceed: { [unowned self] in !screenHeldLive() })
            else {
                // A refusal means nothing was posted for this chunk; only the first leaves nothing behind.
                let reason = clipboard.takeRefusal()
                if reason == PasteboardSession.heldRefusal { return .held(rest: parts[next...].joined()) }
                if let reason, !posted {
                    let outcome = stop()
                    if case .held = outcome { return outcome }
                    return .notLanded(reason)
                }
                return stop()
            }
            posted = true
            next = index + 1
            let lease = clipboard.pasteGeneration
            // A receipt only permits advancing the clipboard. It never proves the text was inserted. An interruption after
            // the chord leaves the chunk counted as sent: the event is already on its way to the target. A chunk the target
            // never read, with nothing interrupting the wait, goes back into the rest, so the Copy card still offers it
            // (it may already be in the field).
            var read = false
            for _ in 0..<50 {
                guard mayWait(), !screenHeld() else { return stop() }
                guard clipboard.holdsPaste(lease) else { return unread(index) }
                if clipboard.firstReceiptMs != nil { read = true; break }
                do { try await sleep(0.02) } catch { return stop() }
            }
            guard read else { return unread(index) }
            var settled = false
            for _ in 0..<40 {
                let reads = clipboard.readCount
                do { try await sleep(PasteboardSession.receiptSettle) } catch { return stop() }
                guard mayWait(), clipboard.holdsPaste(lease) else { return stop() }
                if clipboard.readCount == reads { settled = true; break }
            }
            guard settled else { return stop() }
        }
        return .complete
    }

    /// Re-reads the field after the chord and reports. A task of its own so `deliver` doesn't wait for it.
    ///
    /// `unmarked` is a formatted paste without its list markers: a field that draws real lists doesn't hold them in its
    /// text, so the field showing either one is the paste.
    private func startVerification(
        generation: Int, pasted: String, unmarked: String?, target: FocusSnapshot, lease: Int, baseline: PasteVerifier.Baseline?,
        secureTake: (text: String, take: LastTranscriptTake?)?
    ) {
        let offsets = Self.verifyOffsets
        let startedAt = now()
        readingBack = generation
        verification = Task { [weak self] in
            var observations: [PasteVerifier.Observation] = []
            var missedChecks = false
            var confirmed = false
            for offset in offsets {
                guard let current = self?.now() else { return }
                let remaining = current.duration(to: startedAt + .seconds(offset))
                if remaining > .zero {
                    let parts = remaining.components
                    let delay = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                    do { try await self?.sleep(delay) } catch { return }
                } else {
                    missedChecks = true
                    // One final read can still confirm the text, but missed checks cannot prove it never landed.
                    guard offset == offsets.last else { continue }
                }
                guard let self, !Task.isCancelled, self.deliveryGeneration == generation else { return }
                // Without a trustworthy field baseline there is nothing to compare with; wait the last read out
                // so the receipt is in.
                guard let baseline else { continue }
                let observation = self.observe(target, baseline: baseline, pasted: pasted)
                observations.append(observation)
                if PasteVerifier.confirms(observation, baseline: baseline, pasted: pasted)
                    || unmarked.map({ PasteVerifier.confirms(observation, baseline: baseline, pasted: $0) }) == true
                {
                    confirmed = true
                    self.clipboard.fieldShowedPaste(generation: lease)
                    break
                }
            }
            guard let self, !Task.isCancelled, self.deliveryGeneration == generation else { return }
            // Each read was checked as it arrived, so the verdict doesn't check them again.
            let judged =
                confirmed
                ? PasteVerdict.confirmed
                : PasteVerifier.settle(baseline: baseline, observations: observations, expected: offsets.count)
            let verdict = missedChecks && judged == .notLanded ? .unknown : judged
            Log.app.info("paste read-back: \(verdict.storeOutcome, privacy: .public)")
            let verification = PasteVerification(id: generation, verdict: verdict, receiptMs: self.clipboard.firstReceiptMs)
            self.lastVerdict = verification
            self.readingBack = nil
            if verdict == .notLanded, let secureTake {
                self.discardRemembered(secureTake.text, take: secureTake.take)
                self.clipboard.clearTranscript(leftByPaste: lease)
            }
            self.onVerified?(verification)
            self.returnAfterVerdict(verification)
        }
    }

    private func observe(_ target: FocusSnapshot, baseline: PasteVerifier.Baseline, pasted: String) -> PasteVerifier.Observation {
        // The app, the element and the secure flag are all the read needs: no role, ownership or window title.
        let probe = focus.probe()
        guard let element = target.element, probe.pid == target.pid, probe.element == element, !probe.isSecure else {
            return PasteVerifier.Observation(reading: nil, focusSame: false, input: inputGeneration())
        }
        // The input count goes last, so a key pressed during the read counts.
        let reading = focus.readField(of: element, plan: FieldReadPlan(pasteUnits: pasted.utf16.count, baseline: baseline.reading))
        return PasteVerifier.Observation(reading: reading, focusSame: true, input: inputGeneration())
    }

    /// The last character we pasted, when the text before the cursor can't be read (Electron terminals expose no
    /// Accessibility text), the last paste went to the same app recently, and no key or click has happened since.
    /// When the input count is unknown the answer is no: a missing space is cheaper than a stray one.
    private func continuationCheck(for target: FocusSnapshot) -> PasteBoundaryDiagnostic.Continuation {
        guard let last = lastPaste else { return .noPreviousPaste }
        guard let pid = target.pid, last.pid == pid, last.bundleID == target.bundleID else { return .targetChanged }
        if let element = last.element, let other = target.element, element != other { return .elementChanged }
        let age = last.date.duration(to: now())
        guard age >= .zero, age <= .seconds(Self.continuationWindow) else { return .outsideWindow }
        guard let recorded = last.inputGeneration, let current = inputGeneration() else { return .inputUnavailable }
        guard current == recorded else { return .inputChanged }
        return .available(last.finalCharacter)
    }

    /// Pastes the last delivered transcript again, at the current focus. Nil when nothing was delivered yet.
    func pasteLast() async -> DeliveryResult? {
        guard let lastText else { return nil }
        return await deliver(lastText, startFocus: nil, releaseFocus: nil, take: currentTake, droppedIfForgotten: true)
    }

    /// `pasteLast`, with the text and take id it started with. A delete mid-paste can move the remembered take, but the
    /// result (and any card for it) belongs to the take that was pasted.
    func pasteLastCapturingTake() async -> (result: DeliveryResult, transcript: String, takeID: String?)? {
        guard let startedText = lastText else { return nil }
        let startedTakeID = currentTake?.id
        guard let result = await pasteLast() else { return nil }
        return (result, startedText, startedTakeID)
    }

    /// Queues a Return for the app `result` was just pasted into, when the user opted that app in. It goes out only
    /// when the read-back reports that this delivery's text landed; any other verdict, or none, sends nothing.
    /// Called only by the controller after a normal dictation take, never by `deliver`, so Paste Last, the
    /// self-tests and every other delivery can't reach it.
    /// A take the user ended with a spoken send phrase (`sendRequested`) skips the app list and nothing else: it waits on
    /// the same read-back verdict, or the terminal's clipboard receipt, as a listed app's Return.
    func armReturn(after result: DeliveryResult, sendRequested: Bool = false) {
        guard result.method == .paste, result.outcome == .unknown else { return skipReturn("the delivery was not a clean paste") }
        guard !result.finalText.isEmpty else { return skipReturn("nothing was delivered") }
        guard !result.focusMoved else { return skipReturn("focus moved since the take started") }
        guard result.startTargetKnown else { return skipReturn("the starting field was unknown") }
        guard let target = result.target, let pid = target.pid, pid > 0, let bundleID = target.bundleID else {
            return skipReturn("the paste target is unknown")
        }
        guard sendRequested || sendsReturn(bundleID) else { return skipReturn("the app is not opted in") }
        guard let element = target.element else { return skipReturn("the paste target has no focused element") }
        guard let generation = result.verificationID, generation == deliveryGeneration, !closing else {
            return skipReturn("a newer delivery replaced this paste")
        }
        guard !Task.isCancelled else { return skipReturn("the take was cancelled") }
        guard let stamp = pasteStamp, stamp.generation == generation, let input = stamp.input else {
            return skipReturn("user input can't be tracked")
        }
        guard !screenAway() else { return skipReturn("the screen is locked or asleep") }
        var armed = ArmedReturn(
            generation: generation, pid: pid, bundleID: bundleID, chord: sendChord(), element: element, input: input,
            pastedAt: stamp.at, lease: stamp.lease)
        armed.awayEpoch = screenEpoch()
        guard PasteTargetPolicy.confirmsPaste(bundleID: bundleID) else { return armUnconfirmedSend(armed) }
        armedReturn = armed
        if let verdict = lastVerdict, verdict.id == generation { returnAfterVerdict(verdict) }
    }

    /// A new recording drops any Return still waiting on a verdict.
    func cancelPendingReturn() {
        typingEpoch += 1
        armedReturn = nil
        cancelUnconfirmedSend()
    }

    private func cancelUnconfirmedSend() {
        unconfirmedSend?.cancel()
        unconfirmedSend = nil
    }

    /// A terminal can't confirm the paste, so its Return waits for the terminal to read the paste instead of a verdict:
    /// a receipt on this paste's own clipboard lease, then the settle so the terminal finishes inserting, and never
    /// sooner than `unconfirmedSendDelay`. A slow terminal or remote session that hasn't read the paste yet would get
    /// the Return before the text. No receipt inside `returnWindow`, or a newer lease, sends nothing.
    /// Never stored in `armedReturn`, so a verdict can't send it a second time.
    private func armUnconfirmedSend(_ armed: ArmedReturn) {
        cancelUnconfirmedSend()
        unconfirmedSend = Task { [weak self] in
            guard let self else { return }
            // The clipboard keeps receipts for the current lease only, so each look checks the lease first. A read
            // before the chord (a clipboard manager's) is not a receipt and never releases the Return.
            let polls = Int((Self.returnWindow / Self.unconfirmedSendPoll).rounded(.up))
            var read = false
            for _ in 0...polls {
                guard !Task.isCancelled, self.deliveryGeneration == armed.generation else {
                    return self.skipReturn("the take was cancelled or replaced")
                }
                guard self.clipboard.pasteGeneration == armed.lease else {
                    return self.skipReturn("a newer paste took the clipboard before the terminal read this one")
                }
                if self.clipboard.firstReceiptMs != nil { read = true; break }
                guard Self.seconds(self.now() - armed.pastedAt) < Self.returnWindow else { break }
                do { try await self.sleep(Self.unconfirmedSendPoll) } catch { return }
            }
            guard read else {
                return self.skipReturn(
                    self.clipboard.pasteGeneration == armed.lease && self.clipboard.hadEarlyRead
                        ? "the clipboard was read before the paste, so the terminal's read can't be seen"
                        : "the terminal never read the paste")
            }
            let elapsed = Self.seconds(self.now() - armed.pastedAt)
            let wait = max(Self.unconfirmedSendDelay - elapsed, PasteboardSession.receiptSettle)
            guard elapsed + wait <= Self.returnWindow else { return self.skipReturn("the terminal read the paste too late to send") }
            do { try await self.sleep(wait) } catch { return }
            guard !Task.isCancelled, self.deliveryGeneration == armed.generation else {
                return self.skipReturn("the take was cancelled or replaced")
            }
            guard self.clipboard.pasteGeneration == armed.lease else {
                return self.skipReturn("a newer paste took the clipboard before the Return went out")
            }
            self.unconfirmedSend = nil
            if let reason = self.returnBlocker(armed) { return self.skipReturn(reason) }
            guard self.clipboard.pressReturn(chord: armed.chord, targetPID: armed.pid) else {
                return self.skipReturn("the send shortcut could not be posted")
            }
            Log.app.info("send after insert: posted shortcut after the terminal read the paste")
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    private func skipReturn(_ reason: String) {
        Log.app.info("send after insert skipped: \(reason, privacy: .public)")
    }

    /// Runs when a read-back ends, or when a send is armed after it did.
    private func returnAfterVerdict(_ verification: PasteVerification) {
        guard let armed = armedReturn, armed.generation == verification.id else { return }
        armedReturn = nil
        guard verification.verdict == .confirmed else {
            return skipReturn("the read-back said \(verification.verdict.storeOutcome)")
        }
        if let reason = returnBlocker(armed) { return skipReturn(reason) }
        guard clipboard.pressReturn(chord: armed.chord, targetPID: armed.pid) else { return skipReturn("the send shortcut could not be posted") }
        Log.app.info("send after insert: posted shortcut")
    }

    /// Why a Return must not go out now, or nil when every guard holds. Shared by the confirmed and unconfirmed paths
    /// so they can't drift; the verdict check is the confirmed path's own.
    private func returnBlocker(_ armed: ArmedReturn) -> String? {
        guard armed.generation == deliveryGeneration, !closing, !deliveryActive, !Task.isCancelled else {
            return "the take was cancelled or replaced"
        }
        guard !screenAway(), armed.awayEpoch == screenEpoch() else { return "the screen locked or the Mac slept after the paste" }
        // The Accessibility reads can stall on another app, so the deadline and the input count come after them.
        let fresh = focus.snapshot()
        guard !fresh.isSecure, !focus.isSecureInputEnabled else { return "a secure field or secure input is active" }
        guard fresh.pid == armed.pid, fresh.bundleID == armed.bundleID, fresh.element == armed.element,
            !fresh.focusOwnerDiffersFromFrontmost
        else { return "focus moved after the paste" }
        guard now() <= armed.pastedAt.advanced(by: .seconds(Self.returnWindow)) else { return "the send window passed" }
        // Matching text in the field doesn't show the user left it alone; a key or click since the paste does.
        // The very last read, so a key pressed during any read above counts.
        guard inputGeneration() == armed.input else { return "the user typed or clicked after the paste" }
        // After the last Accessibility read, immediately before the Return.
        guard !screenAway(), !liveScreenAway(), armed.awayEpoch == screenEpoch() else {
            return "the screen locked or the Mac slept after the paste"
        }
        return nil
    }

    /// Puts the last delivered transcript on the clipboard to stay. False when nothing was delivered yet.
    func copyLast() -> Bool {
        guard let lastText else { return false }
        clipboard.copy(lastText)
        return true
    }
}

// MARK: - Posting the paste

@MainActor
protocol PasteEventPosting: AnyObject {
    /// Posts Cmd plus `keyCode`. False when the events could not be created.
    func postPaste(keyCode: CGKeyCode, targetPID: pid_t?) -> Bool
    /// Posts the send shortcut. False when the events could not be created.
    func postReturn(chord: SendChord, targetPID: pid_t?) -> Bool
    /// Posts one key-down and key-up pair carrying `text` as its Unicode string, with no modifiers. False when the events
    /// could not be created.
    func postText(_ text: String, targetPID: pid_t?) -> Bool
    /// Posts one Return with only Shift held: a line break in a chat composer, where a plain Return would send. False when
    /// the events could not be created.
    func postShiftReturn(targetPID: pid_t?) -> Bool
}

extension PasteEventPosting {
    func postShiftReturn(targetPID: pid_t?) -> Bool { false }
    func postReturn(chord: SendChord, targetPID: pid_t?) -> Bool { false }
    func postText(_ text: String, targetPID: pid_t?) -> Bool { false }
}

@MainActor
final class SystemPasteEventPoster: PasteEventPosting {
    private let stamp: Int64
    private let targetPID: pid_t?
    private let post: @MainActor (CGEvent, pid_t) -> Void

    init(
        stamp: Int64, targetPID: pid_t? = nil,
        post: @escaping @MainActor (CGEvent, pid_t) -> Void = { event, pid in event.postToPid(pid) }
    ) {
        self.stamp = stamp
        self.targetPID = targetPID
        self.post = post
    }

    /// From a private source with its flags set explicitly. An event with a nil source inherits the modifiers the
    /// user is holding, so a held Control or Fn would turn the paste into a different shortcut.
    func postPaste(keyCode: CGKeyCode, targetPID requestedPID: pid_t?) -> Bool {
        guard let destination = targetPID ?? requestedPID, destination > 0 else { return false }
        let source = CGEventSource(stateID: .privateState)
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            post(event, destination)
        }
        return true
    }

    /// Uses only the chosen shortcut's modifiers, regardless of any keys the user is holding.
    func postReturn(chord: SendChord = .returnKey, targetPID requestedPID: pid_t?) -> Bool {
        postReturn(flags: chord.eventFlags, targetPID: requestedPID)
    }

    /// Return with Shift set to insert a line break in chat composers.
    func postShiftReturn(targetPID requestedPID: pid_t?) -> Bool {
        postReturn(flags: .maskShift, targetPID: requestedPID)
    }

    private func postReturn(flags: CGEventFlags, targetPID requestedPID: pid_t?) -> Bool {
        guard let destination = targetPID ?? requestedPID, destination > 0 else { return false }
        let source = CGEventSource(stateID: .privateState)
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: Self.returnKeyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: Self.returnKeyCode, keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            post(event, destination)
        }
        return true
    }

    /// Key code 0 for every typed chunk. No key code is right for arbitrary Unicode: the target reads the attached
    /// Unicode string, so the layout can't change what is typed, but a client that forwards physical key codes (some VM and
    /// remote desktop clients) will see this one and type the wrong thing.
    static let textKeyCode: CGKeyCode = 0

    /// The same private source, stamp and destination as the paste, with the flags cleared so a held modifier can't turn
    /// the text into a shortcut. See `textKeyCode` for the key code.
    func postText(_ text: String, targetPID requestedPID: pid_t?) -> Bool {
        guard let destination = targetPID ?? requestedPID, destination > 0, !text.isEmpty else { return false }
        let units = Array(text.utf16)
        let source = CGEventSource(stateID: .privateState)
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: Self.textKeyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: Self.textKeyCode, keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.setIntegerValueField(.eventSourceUserData, value: stamp)
            post(event, destination)
        }
        return true
    }

    /// kVK_Return.
    static let returnKeyCode: CGKeyCode = 0x24
}

// MARK: - Clipboard

/// One representation of one pasteboard item.
struct PasteboardRepresentation: Equatable {
    var type: String
    var data: Data
}

/// Every representation of every item on a pasteboard, so text, images and copied Finder files all come back.
struct PasteboardSnapshot: Equatable {
    var items: [[PasteboardRepresentation]]
    /// The pasteboard also carried a file promise, which was left out: its provider lives in the app that copied, and
    /// a copy of its metadata put back later would be a promise nothing can keep.
    var droppedFilePromise = false

    /// The bytes held across every representation.
    var byteCount: Int { items.reduce(0) { $0 + $1.reduce(0) { $0 + $1.data.count } } }
}

/// What saving the user's clipboard may cost before the paste gives up and leaves it alone.
struct PasteboardSnapshotLimits: Equatable, Sendable {
    /// How long the representations may take to arrive. An app that copied lazily (Excel, Keynote, Adobe) is asked for each
    /// one when it is read, and can be slow or stuck.
    var budget: TimeInterval
    /// The most the saved copy may hold, kept in memory until the paste is over.
    var maxBytes: Int

    static let standard = PasteboardSnapshotLimits(budget: 1, maxBytes: 64 * 1024 * 1024)
}

enum PasteboardSnapshotOutcome: Equatable, Sendable {
    case snapshot(PasteboardSnapshot)
    case tooLarge
    case timedOut
}

@MainActor
protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    func snapshot() -> PasteboardSnapshot
    /// Like `snapshot()`, but the representations are read off the main actor, so a source app that is slow to provide
    /// them stalls only this call. Gives up at `limits.budget` or once more than `limits.maxBytes` have been read.
    func snapshot(limits: PasteboardSnapshotLimits) async -> PasteboardSnapshotOutcome
    func currentString() -> String?
    /// What `currentString()` would return, as a blocking closure to run off the main actor.
    func currentStringReader() -> @Sendable () -> String?
    /// The serial queue off-main reads and writes of this pasteboard share, if it has one.
    var serialQueue: DispatchQueue? { get }
    func restore(_ snapshot: PasteboardSnapshot)
    /// Replaces the contents with `text`, plus an empty entry of each marker type on the same item.
    func write(_ text: String, markers: [String])
    /// Like `write`, but the text is a promise: `onRead` runs when something reads it, on whatever thread the
    /// pasteboard calls back on. Must be `@Sendable` and must not touch main-actor state directly.
    func writePromise(_ text: String, markers: [String], onRead: @escaping @Sendable () -> Void)
    /// The same promise with HTML, RTF and plain text on the one item. Reading any of them runs `onRead`, once.
    func writePromise(_ formatted: FormattedPaste, markers: [String], onRead: @escaping @Sendable () -> Void)
}

extension PasteboardAccess {
    var serialQueue: DispatchQueue? { nil }
    func currentString() -> String? { nil }

    func currentStringReader() -> @Sendable () -> String? {
        let text = currentString()
        return { text }
    }

    func snapshot(limits: PasteboardSnapshotLimits) async -> PasteboardSnapshotOutcome {
        let taken = snapshot()
        return taken.byteCount > limits.maxBytes ? .tooLarge : .snapshot(taken)
    }
}

/// The reads of one paste's promise, kept where the pasteboard's callback thread can reach them.
///
/// A read counts as a receipt only once the chord has been posted: a clipboard manager that reads the promise first
/// has already taken the data, so the target's own read will not call back, and the session falls back to a fixed
/// delay. A read after the chord is evidence the target read it, not proof; a clipboard manager can read late too.
final class PasteReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var armedAt: UInt64?
    private var firstAt: UInt64?
    private var early = 0
    private var reads = 0

    /// Called right after the chord was posted. Returns how many reads came before it.
    func arm() -> Int {
        lock.withLock {
            armedAt = DispatchTime.now().uptimeNanoseconds
            return early
        }
    }

    /// Called from the pasteboard's callback, on any thread. True when the read counts as a receipt.
    func read() -> Bool {
        lock.withLock {
            guard armedAt != nil else {
                early += 1
                return false
            }
            reads += 1
            if firstAt == nil { firstAt = DispatchTime.now().uptimeNanoseconds }
            return true
        }
    }

    var readCount: Int { lock.withLock { reads } }
    var hadEarlyRead: Bool { lock.withLock { early > 0 } }

    /// Chord to first counted read, in whole ms.
    var firstReceiptMs: Int? {
        lock.withLock {
            guard let armedAt, let firstAt else { return nil }
            return Int((Double(firstAt &- armedAt) / 1_000_000).rounded())
        }
    }
}

/// Borrows the clipboard for a paste and gives it back.
///
/// `paste` saves the clipboard, publishes the text as a promise, posts the chord and restores the saved clipboard
/// once the target has read it: 200 ms after the last read, or after a cap if nothing ever reads it. A second paste
/// before that restore keeps the first snapshot, so the user's own clipboard comes back, not an earlier transcript.
/// If anything else writes the clipboard during the window, that write wins and nothing is restored.
///
/// A read of the promise is evidence the target has the text, not proof: a clipboard sync (a VM's, Barrier's, an
/// older clipboard manager's) can read within 50 ms while a slow target (an IDE, Excel, a remote desktop) reads at
/// 300 ms or later, and a restore timed off the sync's read makes the target paste the user's previous clipboard. So
/// a paste into a field whose text can be read back holds the restore until the read-back has seen the text in the
/// field, for at most `fieldHoldCap` past the chord; a paste nobody could read back restores off the receipt alone.
@MainActor
final class PasteboardSession {
    /// nspasteboard.org markers: clipboard managers skip items carrying these.
    static let transientMarkers = [
        "org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType", "org.nspasteboard.AutoGeneratedType",
    ]
    /// A clipboard fallback is meant to stay, but is still kept out of history.
    static let concealedMarkers = ["org.nspasteboard.ConcealedType", "org.nspasteboard.AutoGeneratedType"]

    /// How long after the last read the clipboard goes back.
    static let receiptSettle: TimeInterval = 0.2
    /// How long a paste nobody read keeps the clipboard.
    static let receiptCap: TimeInterval = 8
    /// The restore delay when a read came before the chord and so no receipt can follow.
    static let unobservedDelay: TimeInterval = 0.25
    /// How long past the chord a paste into a readable field may keep the clipboard while the field has not shown the
    /// text. Covers the last read-back (`TextInserter.verifyOffsets`) with room for the read itself; after that no more
    /// evidence is coming, and a field that rewrites the text beyond recognition must not cost the user their clipboard
    /// for longer than it takes them to reach for Cmd+V.
    static let fieldHoldCap: TimeInterval = 1.2

    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void

    static let mainSchedule: Schedule = { delay, work in
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            work()
        }
    }

    private let pasteboard: PasteboardAccess
    private let poster: PasteEventPosting
    private let schedule: Schedule
    private let snapshotLimits: PasteboardSnapshotLimits
    /// Never read the clipboard on the main actor: a `paste` that needs a snapshot it wasn't given refuses instead.
    let boundedSnapshotsOnly: Bool
    private var refusal: String?

    /// The clipboard as `prepareForPaste` read it, and the change count it was read at. `paste` takes it only while that
    /// count still holds, so a copy made in between is never replaced by a stale save.
    private var prepared: (snapshot: PasteboardSnapshot, changeCount: Int)?

    /// The user's clipboard while a restore is pending. Nil during a lease that has nothing to put back.
    private var saved: PasteboardSnapshot?
    /// Our paste is on the clipboard and its lease has not ended. Kept apart from `saved`: a lease over a clipboard
    /// that can't be put back still has to run its course before the next paste may replace the promise.
    private var leased = false
    /// The change count right after our last write.
    private var ourChangeCount = 0
    /// Bumped on every write; only the latest scheduled restore runs.
    private var generation = 0
    /// Bumped on every receipt; of the settle timers, only the latest runs.
    private var receiptCount = 0
    private var receipts: PasteReceipts?
    private var holdingRestore = false
    private var restoredGeneration: Int?
    /// The current paste keeps the clipboard until the field shows its text, or `fieldHoldCap`.
    private var fieldHold = false
    /// A restore came due while the field hold was on; it runs the moment the hold lifts.
    private var restoreDeferred = false
    /// The read-back saw the current paste in the field.
    private var fieldShowed = false
    /// What stays on the clipboard if the lease ends with nothing to put back: the whole transcript, not the part
    /// last pasted.
    private var leaseTranscript = ""
    /// The paste whose clipboard had nothing to put back, so its transcript is what the lease leaves behind.
    private var keptTranscriptGeneration: Int?

    init(
        pasteboard: PasteboardAccess, poster: PasteEventPosting, schedule: @escaping Schedule = PasteboardSession.mainSchedule,
        snapshotLimits: PasteboardSnapshotLimits = .standard, boundedSnapshotsOnly: Bool = true
    ) {
        self.pasteboard = pasteboard
        self.poster = poster
        self.schedule = schedule
        self.snapshotLimits = snapshotLimits
        self.boundedSnapshotsOnly = boundedSnapshotsOnly
    }

    /// Whether the next `paste` has to save the clipboard first: someone else wrote it, or nothing of ours is on it.
    private var needsSnapshot: Bool { pasteboard.changeCount != ourChangeCount || (!leased && saved == nil) }

    /// The next `paste` needs a snapshot and the one `prepareForPaste` took is gone or out of date.
    var needsFreshSnapshot: Bool {
        needsSnapshot && prepared.map { $0.changeCount != pasteboard.changeCount } != false
    }

    /// The refusal `paste` reports when its `proceed` check said to hold.
    static let heldRefusal = "The screen went away before the paste"

    /// Why the last `paste` refused to touch the clipboard, once. Nil when it failed for another reason.
    func takeRefusal() -> String? {
        defer { refusal = nil }
        return refusal
    }

    enum Preparation: Equatable {
        /// Nothing needed saving, or the save was instant.
        case ready
        /// The clipboard was read, which suspended: whatever the caller checked before may have moved.
        case waited
        /// The clipboard can't be saved, so it is left untouched. Says why, for the log and the Copy card.
        case unavailable(String)
    }

    /// Saves the user's clipboard ahead of `paste`, off the main actor and within `snapshotLimits`, so a source app that is
    /// slow to hand over a lazily provided item can't freeze the app. Writes nothing: on `unavailable` the clipboard is as
    /// the user left it. A copy made while this waited makes the read stale, and that is `unavailable` too.
    func prepareForPaste() async -> Preparation {
        prepared = nil
        guard needsSnapshot else { return .ready }
        let count = pasteboard.changeCount
        switch await pasteboard.snapshot(limits: snapshotLimits) {
        case .tooLarge: return .unavailable("The clipboard holds too much to save and put back")
        case .timedOut: return .unavailable("The app that copied took too long to hand over its clipboard")
        case let .snapshot(snapshot):
            guard pasteboard.changeCount == count else { return .unavailable("The clipboard changed while it was being saved") }
            prepared = (snapshot, count)
            return .waited
        }
    }

    var isRestorePending: Bool { saved != nil }

    /// The current lease leaves the transcript on the clipboard: what was there can't be put back.
    var transcriptStays: Bool { leased && saved == nil }

    /// The field hold is still on: the clipboard stays until the field shows the text or `fieldHoldCap`.
    var fieldHeld: Bool { fieldHold }
    /// The field showed the current paste, whatever the target did or didn't read.
    var fieldConfirmed: Bool { fieldShowed }

    func pressReturn(chord: SendChord, targetPID: pid_t?) -> Bool { poster.postReturn(chord: chord, targetPID: targetPID) }
    func postText(_ text: String, targetPID: pid_t?) -> Bool { poster.postText(text, targetPID: targetPID) }
    func postShiftReturn(targetPID: pid_t?) -> Bool { poster.postShiftReturn(targetPID: targetPID) }

    var pasteGeneration: Int { generation }
    var readCount: Int { receipts?.readCount ?? 0 }
    var hadEarlyRead: Bool { receipts?.hadEarlyRead ?? false }

    func holdsPaste(_ expected: Int) -> Bool {
        generation == expected && leased && pasteboard.changeCount == ourChangeCount
    }

    func wasRestored(_ expected: Int) -> Bool {
        generation == expected && restoredGeneration == expected && pasteboard.changeCount == ourChangeCount
    }

    func beginBatch() { holdingRestore = true }

    func finishBatch() {
        holdingRestore = false
        let current = generation
        schedule(firstReceiptMs == nil ? Self.receiptCap : Self.receiptSettle) { [weak self] in
            self?.restore(ifGeneration: current)
        }
    }

    /// Chord to first read of the current paste, in ms; nil until something read it.
    var firstReceiptMs: Int? { receipts?.firstReceiptMs }

    var serialQueue: DispatchQueue? { pasteboard.serialQueue }

    /// The user's clipboard text. While a restore is pending and nothing else has written, the live pasteboard holds
    /// our own paste, so the saved snapshot is the truth; a write by anyone else wins, as it does in `restore`.
    func currentString() -> String? {
        currentStringReader()()
    }

    /// The saved snapshot is in memory and read here; only the live pasteboard read, which can wait on the app that
    /// copied, is left to the returned closure.
    func currentStringReader() -> @Sendable () -> String? {
        if let saved, pasteboard.changeCount == ourChangeCount {
            let plain = NSPasteboard.PasteboardType.string.rawValue
            let text = saved.items.first?.first(where: { $0.type == plain }).flatMap { String(data: $0.data, encoding: .utf8) }
            return { text }
        }
        return pasteboard.currentStringReader()
    }

    /// False when the paste event could not be posted; the clipboard then still holds `text` and no restore is scheduled.
    ///
    /// `holdForField` is for a field whose text could be read before the paste: the restore then waits for
    /// `fieldShowedPaste` (or `fieldHoldCap`) on top of the receipt, since the first read of the promise may be a
    /// clipboard sync's and not the target's.
    ///
    /// A clipboard holding only a file promise (a copied Photos picture, a Mail attachment) has nothing that can be
    /// put back; the paste goes ahead, the lease runs as usual, and the transcript stays on the clipboard after it.
    /// `proceed` is asked once, after the clipboard is written and right before the chord. False puts the clipboard back
    /// and refuses with `heldRefusal`; nothing was posted. When the clipboard can't be put back, it is asked before the
    /// write instead (and again after it), so a hold refuses with the clipboard untouched.
    ///
    /// With `secure`, the take was meant for a password field: a hold that comes after the write, over a clipboard that had
    /// nothing to put back, leaves the clipboard empty instead of restoring the transcript onto it.
    ///
    /// With `formatted`, the promise carries HTML and RTF beside `text`, which is then its plain version.
    func paste(
        _ text: String, keyCode: CGKeyCode, targetPID: pid_t?, holdForField: Bool = false, transcript: String? = nil,
        secure: Bool = false, formatted: FormattedPaste? = nil, proceed: (@MainActor () -> Bool)? = nil
    ) -> Bool {
        // Snapshot what someone else put there, or what was left to stay. Never our own promise mid-lease: the parts
        // of a long paste share the one snapshot taken before the first.
        defer { prepared = nil }
        refusal = nil
        if needsSnapshot {
            // The read `prepareForPaste` made, while nothing has written the clipboard since. A caller that didn't prepare
            // reads it here, on the main actor.
            let fresh = prepared.flatMap { $0.changeCount == pasteboard.changeCount ? $0.snapshot : nil }
            if fresh == nil, boundedSnapshotsOnly {
                refusal = "The clipboard changed before the paste"
                return false
            }
            let snapshot = fresh ?? pasteboard.snapshot()
            if snapshot.items.isEmpty, snapshot.droppedFilePromise {
                // The write below can't be undone, so the hold is asked before it, not after.
                if let proceed, !proceed() {
                    refusal = Self.heldRefusal
                    return false
                }
                Log.app.info("clipboard holds only a file promise, which can't be put back; the transcript will stay")
                saved = nil
            } else {
                if snapshot.droppedFilePromise { Log.app.info("clipboard carried a file promise; the rest of it comes back") }
                saved = snapshot
            }
        }
        generation += 1
        keptTranscriptGeneration = saved == nil ? generation : nil
        restoredGeneration = nil
        receiptCount = 0
        leased = true
        fieldHold = holdForField
        restoreDeferred = false
        fieldShowed = false
        leaseTranscript = transcript ?? text
        let current = generation
        let receipts = PasteReceipts()
        self.receipts = receipts
        let onRead = Self.readHandler(receipts, session: self, generation: current)
        if let formatted {
            pasteboard.writePromise(formatted, markers: Self.transientMarkers, onRead: onRead)
        } else {
            pasteboard.writePromise(text, markers: Self.transientMarkers, onRead: onRead)
        }
        ourChangeCount = pasteboard.changeCount
        if let proceed, !proceed() {
            // Nothing was posted, so no receipt or field read will ever release this lease: put the clipboard back now,
            // past the field and batch holds.
            fieldHold = false
            restoreDeferred = false
            // With nothing to put back, the restore writes the transcript as real data. A secure take's must not stay.
            if secure, saved == nil { leaseTranscript = "" }
            restore(ifGeneration: current, force: true)
            refusal = Self.heldRefusal
            return false
        }
        guard poster.postPaste(keyCode: keyCode, targetPID: targetPID) else {
            // Nothing will read the promise, and a secure take's text must not wait on the clipboard for it.
            if secure {
                fieldHold = false
                restoreDeferred = false
                if saved == nil { leaseTranscript = "" }
                restore(ifGeneration: current, force: true)
            }
            return false
        }
        if receipts.arm() > 0 {
            Log.app.info("clipboard read before the paste chord; restoring on a fixed delay")
            schedule(Self.unobservedDelay) { [weak self] in
                self?.restore(ifGeneration: current)
            }
        } else {
            schedule(Self.receiptCap) { [weak self] in
                self?.restore(ifGeneration: current)
            }
        }
        if holdForField {
            schedule(Self.fieldHoldCap) { [weak self] in
                self?.liftFieldHold(generation: current, fieldShowedPaste: false)
            }
        }
        return true
    }

    /// What the pasteboard runs when the promise is read. Nonisolated and `@Sendable` on purpose: the callback can
    /// arrive off the main thread, and a closure formed in this main-actor class would otherwise inherit its
    /// isolation and trap there. It stamps the read where any thread can, then hops to the main actor by name.
    nonisolated private static func readHandler(_ receipts: PasteReceipts, session: PasteboardSession, generation: Int) -> @Sendable () -> Void {
        { [weak session] in
            guard receipts.read() else { return }
            Task { @MainActor in session?.receiptArrived(generation: generation) }
        }
    }

    private func receiptArrived(generation expected: Int) {
        guard expected == generation, leased else { return }
        // A read after the restore came due means the target is still taking the text; the next confirm waits it out.
        restoreDeferred = false
        receiptCount += 1
        let count = receiptCount
        schedule(Self.receiptSettle) { [weak self] in
            self?.restore(ifGeneration: expected, receiptCount: count)
        }
    }

    /// The read-back saw the pasted text in the field: the target has it, and the clipboard can go back.
    func fieldShowedPaste(generation expected: Int) {
        liftFieldHold(generation: expected, fieldShowedPaste: true)
    }

    /// Ends the field hold. A restore that came due meanwhile runs now; otherwise the field showing the text is itself
    /// a receipt, with the usual settle, for the rare target whose read never called back.
    private func liftFieldHold(generation expected: Int, fieldShowedPaste: Bool) {
        guard expected == generation else { return }
        if fieldShowedPaste { fieldShowed = true }
        guard fieldHold else { return }
        fieldHold = false
        if restoreDeferred {
            restoreDeferred = false
            restore(ifGeneration: expected)
        } else if fieldShowedPaste {
            schedule(Self.receiptSettle) { [weak self] in
                self?.restore(ifGeneration: expected)
            }
        }
    }

    /// Puts `text` on the clipboard to stay. Drops any pending restore, which would otherwise overwrite it.
    func copy(_ text: String) {
        saved = nil
        leased = false
        fieldHold = false
        restoreDeferred = false
        generation += 1
        restoredGeneration = nil
        receipts = nil
        pasteboard.write(text, markers: Self.concealedMarkers)
        ourChangeCount = pasteboard.changeCount
    }

    /// Takes back the transcript paste `expected` left on the clipboard because there was nothing to put back. Only while
    /// the clipboard still holds that write: anything copied since, by anyone, stays.
    func clearTranscript(leftByPaste expected: Int) {
        guard expected == generation, expected == keptTranscriptGeneration, pasteboard.changeCount == ourChangeCount else { return }
        leased = false
        pasteboard.restore(PasteboardSnapshot(items: []))
        ourChangeCount = pasteboard.changeCount
    }

    /// The app is quitting: whatever the field has or hasn't shown, the clipboard goes back now.
    func restoreForTermination() {
        holdingRestore = false
        fieldHold = false
        restoreDeferred = false
        restore(ifGeneration: generation)
        saved = nil
        leased = false
        generation += 1
        receipts = nil
        restoredGeneration = nil
    }

    /// `force` is for a lease nothing was posted under: it restores even inside a batch or a field hold.
    private func restore(ifGeneration expected: Int, receiptCount expectedCount: Int? = nil, force: Bool = false) {
        guard force || !holdingRestore, expected == generation, leased else { return }
        if let expectedCount, expectedCount != receiptCount { return }
        if fieldHold, !force {
            restoreDeferred = true
            return
        }
        leased = false
        let snapshot = saved
        saved = nil
        guard pasteboard.changeCount == ourChangeCount else {
            Log.app.info("clipboard changed during paste; not restoring")
            return
        }
        if let snapshot {
            pasteboard.restore(snapshot)
            ourChangeCount = pasteboard.changeCount
        } else {
            // Nothing to put back: the promise would die with the app or the next snapshot, so the transcript becomes
            // real data (kept out of history) and the notice stays true.
            pasteboard.write(leaseTranscript, markers: Self.concealedMarkers)
            ourChangeCount = pasteboard.changeCount
        }
        restoredGeneration = expected
    }
}

/// The promise itself: an object the pasteboard asks for the text when something reads it.
private final class PromiseProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let text: String
    private let formatted: FormattedPaste?
    private let onRead: @Sendable () -> Void
    private let lock = NSLock()
    private var ignoring = false
    private var read = false

    init(text: String, formatted: FormattedPaste? = nil, onRead: @escaping @Sendable () -> Void) {
        self.text = text
        self.formatted = formatted
        self.onRead = onRead
    }

    /// Our own reads of the clipboard are not the target's.
    func ignoringReads<T>(_ body: () -> T) -> T {
        lock.withLock { ignoring = true }
        defer { lock.withLock { ignoring = false } }
        return body()
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if let formatted {
            // All of them on the first ask, as one paste is one read however many types the target takes.
            item.setData(Data(formatted.html.utf8), forType: .html)
            item.setData(Data(formatted.rtf.utf8), forType: .rtf)
            item.setString(text, forType: .string)
        } else {
            item.setString(text, forType: type)
        }
        let counts = lock.withLock {
            guard !ignoring, formatted == nil || !read else { return false }
            read = true
            return true
        }
        PasteCallbackProbe.shared.record(onMain: Thread.isMainThread)
        if counts { onRead() }
    }
}

/// Which thread the pasteboard called the promise back on, for the self-test and the log.
final class PasteCallbackProbe: @unchecked Sendable {
    static let shared = PasteCallbackProbe()
    private let lock = NSLock()
    private var last: Bool?

    func record(onMain: Bool) { lock.withLock { last = onMain } }
    var lastCallbackWasOnMain: Bool? { lock.withLock { last } }
}

/// A pasteboard read that was captured on the main actor but runs later, off it. Anything written in between, our own
/// paste or the user's copy, means the text is no longer what was there at capture, so the read comes back empty.
enum ChangeGuardedRead {
    static func run(capturedCount: Int, currentCount: @Sendable () -> Int, read: @Sendable () -> String?) -> String? {
        guard currentCount() == capturedCount else { return nil }
        let text = read()
        return currentCount() == capturedCount ? text : nil
    }
}

@MainActor
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard: NSPasteboard
    /// The pasteboard doesn't promise to keep its provider alive.
    private var provider: PromiseProvider?

    init(_ pasteboard: NSPasteboard, queue: DispatchQueue = PasteboardQueue.shared) {
        self.pasteboard = pasteboard
        self.queue = queue
    }

    var changeCount: Int { pasteboard.changeCount }

    /// The types `NSFilePromiseProvider` writes (Photos, Mail and Safari image copies carry them), the URL a receiver
    /// adds once it has taken the files, and the pre-10.12 promise type. An ordinary Finder copy is `public.file-url`
    /// and `NSFilenamesPboardType`; an image copy is `public.tiff` or `public.png`. Neither is here.
    nonisolated static let filePromiseTypes: Set<String> = [
        "com.apple.pasteboard.promised-file-url", "com.apple.pasteboard.promised-file-content-type",
        "com.apple.pasteboard.promised-file-name", "com.apple.pasteboard.promised-suggested-file-name",
        "com.apple.pasteboard.NSFilePromiseID", "com.apple.NSFilePromiseItemMetaData",
        "Apple files promise pasteboard type",
    ]

    /// Every type of every item, except a file promise's: its files are written by the copying app on demand, into a
    /// folder the receiver names, so there is nothing to read now and nothing a restore could offer later. The other
    /// representations riding with it (the image bytes, a URL) still come back.
    func snapshot() -> PasteboardSnapshot {
        guard case let .snapshot(snapshot) = Self.read(pasteboard, maxBytes: nil, cancelled: { false }) else { return PasteboardSnapshot(items: []) }
        return snapshot
    }

    /// The pasteboard is read where it is asked for each representation, so this is a thread-safe handle on it.
    private final class Handle: @unchecked Sendable {
        let pasteboard: NSPasteboard
        init(_ pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
    }

    /// Where every off-main read of this pasteboard runs, so reads don't overlap each other. Writes never use it: a hung
    /// pasteboard provider must never stall the main actor (C7), so a write that overlaps an abandoned read is accepted.
    let queue: DispatchQueue
    var serialQueue: DispatchQueue? { queue }

    func snapshot(limits: PasteboardSnapshotLimits) async -> PasteboardSnapshotOutcome {
        let handle = Handle(pasteboard)
        return await BoundedBackgroundRead.run(budget: limits.budget, timedOut: PasteboardSnapshotOutcome.timedOut, queue: queue) { cancelled in
            Self.read(handle.pasteboard, maxBytes: limits.maxBytes, cancelled: cancelled)
        }
    }

    /// Every type of every item, with the bytes counted as they arrive: past `maxBytes`, or once `cancelled`, it stops
    /// asking for more. The first representation of an item can't be sized before it is read.
    nonisolated private static func read(_ pasteboard: NSPasteboard, maxBytes: Int?, cancelled: () -> Bool) -> PasteboardSnapshotOutcome {
        var dropped = false
        var total = 0
        var items: [[PasteboardRepresentation]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            let kept = item.types.filter { !filePromiseTypes.contains($0.rawValue) }
            if kept.count < item.types.count { dropped = true }
            var representations: [PasteboardRepresentation] = []
            for type in kept {
                if cancelled() { return .timedOut }
                guard let data = item.data(forType: type) else { continue }
                total += data.count
                if let maxBytes, total > maxBytes { return .tooLarge }
                representations.append(PasteboardRepresentation(type: type.rawValue, data: data))
            }
            if representations.isEmpty && kept.count < item.types.count { continue }
            items.append(representations)
        }
        return .snapshot(PasteboardSnapshot(items: items, droppedFilePromise: dropped))
    }

    func currentString() -> String? {
        currentStringReader()()
    }

    func currentStringReader() -> @Sendable () -> String? {
        let handle = Handle(pasteboard), provider = provider
        let captured = pasteboard.changeCount
        return {
            ChangeGuardedRead.run(
                capturedCount: captured, currentCount: { handle.pasteboard.changeCount },
                read: {
                    guard let provider else { return handle.pasteboard.string(forType: .string) }
                    return provider.ignoringReads { handle.pasteboard.string(forType: .string) }
                })
        }
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        pasteboard.clearContents()
        provider = nil
        let items = snapshot.items.map { representations -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for representation in representations {
                item.setData(representation.data, forType: NSPasteboard.PasteboardType(representation.type))
            }
            return item
        }
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }

    func write(_ text: String, markers: [String]) {
        pasteboard.clearContents()
        provider = nil
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for marker in markers {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
        pasteboard.writeObjects([item])
    }

    func writePromise(_ text: String, markers: [String], onRead: @escaping @Sendable () -> Void) {
        pasteboard.clearContents()
        let provider = PromiseProvider(text: text, onRead: onRead)
        self.provider = provider
        let item = NSPasteboardItem()
        for marker in markers {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
        item.setDataProvider(provider, forTypes: [.string])
        pasteboard.writeObjects([item])
    }

    func writePromise(_ formatted: FormattedPaste, markers: [String], onRead: @escaping @Sendable () -> Void) {
        pasteboard.clearContents()
        let provider = PromiseProvider(text: formatted.plain, formatted: formatted, onRead: onRead)
        self.provider = provider
        let item = NSPasteboardItem()
        for marker in markers {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
        // Richest first, the order a reader that takes the first type it knows expects.
        item.setDataProvider(provider, forTypes: [.html, .rtf, .string])
        pasteboard.writeObjects([item])
    }
}

/// Only fixed categories and process IDs survive construction. No field or transcript text is retained.
struct PasteBoundaryDiagnostic: Equatable {
    enum Continuation {
        case notNeeded, noPreviousPaste, targetChanged, elementChanged, outsideWindow, inputUnavailable, inputChanged
        case available(Character)

        var character: Character? {
            if case let .available(character) = self { return character }
            return nil
        }

        var reason: String {
            switch self {
            case .notNeeded: "not-needed"
            case .noPreviousPaste: "no-previous-paste"
            case .targetChanged: "target-changed"
            case .elementChanged: "element-changed"
            case .outsideWindow: "outside-window"
            case .inputUnavailable: "input-unavailable"
            case .inputChanged: "input-changed"
            case .available: "available"
            }
        }
    }

    private let source: String
    private let preceding: String
    private let continuation: String
    private let separator: String
    private let frontmostPID: pid_t?
    private let focusedOwnerPID: pid_t?

    init(before: TextBeforeCursor, continuation: Continuation, original: String, spaced: String, target: FocusSnapshot) {
        source = continuation.character != nil ? "continuation" : (before == .unknown ? "unknown" : "accessibility")
        preceding = before.kind
        self.continuation = continuation.reason
        separator = spaced == original ? "none" : (spaced.hasPrefix("\n") ? "newline" : "space")
        frontmostPID = target.pid
        focusedOwnerPID = target.focusedOwnerPID
    }

    var metadata: String {
        "source=\(source) preceding=\(preceding) continuation=\(continuation) separator=\(separator) "
            + "frontmostPID=\(frontmostPID.map(String.init) ?? "unknown") focusedOwnerPID=\(focusedOwnerPID.map(String.init) ?? "unknown")"
    }
}
