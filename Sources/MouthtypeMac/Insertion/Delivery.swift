// Adapted from Parrot (https://github.com/humanitas-labs/parrot, 0eb4708), MIT License, Copyright (c) 2026 Humanitas Labs.
import Foundation

/// Where a finished transcript goes. Pure, so it is tested.
enum DeliveryDecision: Equatable {
    /// Paste at the cursor, wherever focus is now.
    case paste
    /// The focused field at delivery is secure, or it can't be read while secure input is on: drop the transcript.
    case discardSecure
    /// Nothing is frontmost to paste into: leave the transcript on the clipboard.
    case clipboardOnly

    /// Only the field at delivery counts. Other apps leave Secure Input on, so with it on a paste needs a field
    /// confirmed as ordinary text: a readable text role and subrole, not secure or protected. Containers, unknown roles
    /// and timed-out reads can't rule out a password field, so those discard.
    static func decide(now: FocusSnapshot, secureInput: Bool) -> DeliveryDecision {
        if now.isSecure || (secureInput && !now.isConfirmedNormalField) { return .discardSecure }
        if now.pid == nil { return .clipboardOnly }
        return .paste
    }
}

struct DeliveryResult: Sendable {
    /// `typed` is key events posted into the app, with no clipboard. It is never confirmed, so no Return follows it.
    /// `scratchpad` is our own editor, which the controller fills without the inserter.
    enum Method: Sendable, Equatable { case paste, typed, clipboardOnly, scratchpad, none }
    enum Outcome: Sendable, Equatable { case unknown, secureDiscard, failed(String), partialPaste }

    /// Why a delivery was held back because the screen was locked or asleep.
    static let screenAwayReason = "Screen locked or asleep"
    static let focusChangedReason = "Focus changed before the text was typed"
    static let scratchpadFocusedReason = "The Scratchpad had focus"

    var method: Method
    var outcome: Outcome
    var focusMoved: Bool
    /// The take started with a known focused element. `focusMoved` can't say the focus stayed put without one, so
    /// automatic Return needs this too.
    var startTargetKnown: Bool = false
    /// Focus at delivery.
    var target: FocusSnapshot?
    /// What was pasted or copied, with any spacing applied. Empty when nothing was delivered.
    var finalText: String
    /// Milliseconds from the paste chord to the target app reading the clipboard. Nil when it hadn't by the time
    /// delivery returned, which is nearly always: the receipt arrives with the verification.
    var pasteReceiptMs: Int? = nil
    /// Names the read-back verification started for this paste, when one was.
    var verificationID: Int? = nil
    /// A secure discard caused by system Secure Input being on while the field wasn't confirmed as ordinary text, not
    /// by the field itself being secure.
    var secureInputBlocked: Bool = false
    /// A secure discard whose card must not carry the text: the take was meant for, or ended up at, a password field, so
    /// no transcript and no Copy reach the user. Only meaningful with `.secureDiscard`.
    var withholdsTranscript: Bool = false
    /// Left on the clipboard because Mouthtype has no Accessibility access, so the card asks for Command-V.
    var needsAccessibility: Bool = false
    /// The clipboard held only a file promise (a copied Photos picture, a Mail attachment), which can't be put back
    /// once borrowed, so the transcript stays on the clipboard after the paste.
    var transcriptStaysOnClipboard: Bool = false
    /// What the field was given when a paste with formatting made it differ from `finalText`: the words without their
    /// Markdown symbols. Nil otherwise.
    var fieldText: String? = nil
    /// The paste had a numbered list. A field that draws real lists holds no "1. ", so it can't be compared for edits.
    var fieldMayDropNumbers: Bool = false
    /// When typing stopped early, the text that was never typed: what the Copy card offers. Nil otherwise.
    var untypedText: String? = nil
    /// Typing stopped partway because the screen locked or the Mac slept. Only meaningful with a typed `.partialPaste`.
    var stoppedByScreenAway: Bool = false

    /// Text reached a field, or may have: a paste or typing, whether confirmed, unconfirmed or partial. Held, refused,
    /// clipboard-only and discarded results put nothing in one. A Scratchpad insert is left out on purpose, so a take meant
    /// for a password field is scrubbed whatever it reports.
    var wentIn: Bool { method == .paste || method == .typed }

    /// The store's `insert_method` vocabulary.
    var storeMethod: String {
        switch method {
        case .paste: "paste"
        case .typed: "typed"
        case .clipboardOnly: "clipboard only"
        case .scratchpad: "scratchpad"
        case .none: "none"
        }
    }

    /// The store's `insert_outcome` vocabulary.
    var storeOutcome: String {
        switch outcome {
        case .unknown, .partialPaste: "unknown"
        // Secure Input alone blocks the paste: the take is kept, as one that never landed.
        case .secureDiscard: secureInputBlocked ? "not landed" : "secure discard"
        case .failed: "not landed"
        }
    }
}
