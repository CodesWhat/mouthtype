import Foundation

/// One thing the controller reports about a take. It knows nothing about who listens.
struct TakeEvent: Sendable, Equatable {
    enum Name: String, Sendable { case started, stopped, finished }
    /// How a take ended: `kept` when its text waits on a card or only part of it went in.
    enum Outcome: String, Sendable { case inserted, kept, empty, cancelled, failed }

    var name: Name
    var take: String
    var time: Date
    /// The bundle identifier of the app the take started in. Nil for a password field, or when that can't be ruled out.
    var app: String?
    /// Set on `finished` only.
    var outcome: Outcome?
    /// Set on `finished` only, never for a password field or when that can't be ruled out.
    var text: String?
}

extension TakeEvent.Outcome {
    init(_ result: DeliveryResult) {
        switch result.outcome {
        case .unknown:
            switch result.method {
            case .paste, .scratchpad: self = .inserted
            // No text left means the take was forgotten partway through typing, so only part of it went in.
            case .typed: self = result.finalText.isEmpty ? .kept : .inserted
            case .clipboardOnly: self = .kept
            // Nothing was delivered and nothing waits: History was cleared, or the take deleted, mid-delivery.
            case .none: self = .empty
            }
        case .partialPaste, .failed: self = .kept
        // Secure Input alone blocked the paste, and the text waits on a card. A password field keeps nothing.
        case .secureDiscard: self = result.secureInputBlocked ? .kept : .empty
        }
    }
}

/// What one take may say about itself and what it has said. Every copy of its session shares it. Only a take that sent
/// `started` has one.
@MainActor final class TakeReport {
    /// Whether the take was meant for a password field. It only ever moves towards `password`.
    private enum Field: Comparable { case ordinary, unknown, password }

    private let take: String
    private let bundleID: String?
    private var field = Field.ordinary
    private var finished = false
    /// Undo or the microphone card's Insert is running the take again, so where it goes has to be read again.
    private(set) var runsAgain = false
    /// The start field, when it read as ordinary text. The key-up read has no role, so this is what can vouch for it.
    private var confirmedField: FocusedElement?

    /// `focusRead` is whether the detailed read of the start field came back for the app the take started in. With
    /// `screenAway` that read may be of the lock screen, so nothing in it counts.
    init(take: String, startFocus: FocusSnapshot?, focusRead: Bool, secureInput: Bool, screenAway: Bool = false) {
        self.take = take
        bundleID = startFocus?.bundleID
        guard !screenAway else {
            field = .unknown
            return
        }
        if !focusRead { field = .unknown }
        if startFocus?.isConfirmedNormalField == true { confirmedField = startFocus?.element }
        note(startFocus, secureInput: secureInput)
    }

    /// A later read of where the take was released or delivered. `secureInput` is Secure Input around that read. With it on,
    /// only a field confirmed as ordinary text rules out a password field, as in `DeliveryDecision`: an app may report a
    /// container, or nothing, in place of the password field.
    func note(_ focus: FocusSnapshot?, secureInput: Bool = false) {
        guard let focus else { return }
        if focus.isSecure {
            field = .password
        } else if focus.secureUnread || focus.elementLookup == .unknown || (secureInput && !isOrdinaryText(focus)) {
            field = max(field, .unknown)
        }
    }

    private func isOrdinaryText(_ focus: FocusSnapshot) -> Bool {
        focus.isConfirmedNormalField || (focus.element != nil && focus.element == confirmedField)
    }

    /// With `screenAway` what delivery read may be the lock screen.
    func note(_ result: DeliveryResult, screenAway: Bool = false) {
        if result.outcome == .secureDiscard { field = max(field, result.secureInputBlocked ? .unknown : .password) }
        if !screenAway {
            note(result.target)
        } else if result.target != nil {
            noteUnread()
        }
    }

    /// A read that should have been made, or counted, and wasn't: a password field can no longer be ruled out.
    func noteUnread() { field = max(field, .unknown) }

    func event(_ name: TakeEvent.Name, at time: Date) -> TakeEvent {
        TakeEvent(name: name, take: take, time: time, app: field == .ordinary ? bundleID : nil)
    }

    /// The `finished` event, or nil when the take has already sent it and wasn't run again.
    func finish(_ outcome: TakeEvent.Outcome, text: String?, at time: Date) -> TakeEvent? {
        guard !finished else { return nil }
        finished = true
        var event = event(.finished, at: time)
        event.outcome = field == .password ? .empty : outcome
        if field == .ordinary, outcome == .inserted || outcome == .kept, text?.isEmpty == false { event.text = text }
        return event
    }

    /// Undo, or the microphone card's Insert, runs the take again: it may finish once more.
    func reopen() {
        finished = false
        runsAgain = true
    }
}
