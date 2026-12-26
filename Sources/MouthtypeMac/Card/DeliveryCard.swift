import Foundation
import MouthtypeCore

enum CardAction: Equatable, Sendable {
    case copy, insert, undo, save, notNow, forget, keep, recover, discard, openSoundSettings

    var title: String {
        switch self {
        case .copy: "Copy"
        case .insert: "Insert"
        case .undo: "Undo"
        case .save: "Save"
        case .notNow: "Not now"
        case .forget: "Forget"
        case .keep: "Keep"
        case .recover: "Recover"
        case .discard: "Discard"
        case .openSoundSettings: "Sound settings"
        }
    }
}

/// A spelling the card asks about: what Mouthtype wrote and what the user turned it into.
struct SpellingPair: Equatable, Sendable {
    var heard: String
    var corrected: String
}

/// A card that appears with the pill when text couldn't be delivered or needs a decision.
struct DeliveryCard: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case secure, nowhere, pasteFailed, cancelled, recovered, rememberSpelling, forgetSpelling
        case recoverOffer, micDisconnected, limitWarning, silentMic, needsAccessibility

        /// A question about the dictionary rather than a report on a delivery.
        var isOffer: Bool { self == .rememberSpelling || self == .forgetSpelling }

        /// A card that asks the user something, so a skin can mark it with a question accent.
        var isQuestion: Bool { isOffer || self == .recoverOffer }

        /// A card that asks or reports something good rather than a failure, so it wears the quiet ink, not the error red.
        var isQuiet: Bool { isOffer || self == .recoverOffer || self == .recovered || self == .needsAccessibility }
    }

    /// How long Undo stays offered after a cancel.
    static let undoWindow: TimeInterval = 5
    /// How long a card shows "Copied" before it leaves.
    static let copiedHold: TimeInterval = 0.9
    /// How long a spelling question waits for an answer before it counts as "not now".
    static let offerWindow: TimeInterval = 8

    var kind: Kind
    var header: String
    var transcript: String?
    /// The spelling a dictionary card asks about, shown in place of a transcript.
    var pair: SpellingPair? = nil
    var actions: [CardAction]
    /// Seconds the card stays up on its own, shown as a countdown; nil for a card that waits to be dismissed.
    var countdown: TimeInterval?
    /// A second line VoiceOver hears that the card doesn't draw.
    var spokenDetail: String? = nil

    /// Whether the presenter takes the card down when its countdown runs out. The cancel card's countdown belongs to Undo.
    var closesByItself: Bool { countdown != nil && kind != .cancelled }

    /// How the card reads: a failure, good news, or a question. A cancel is the user's own doing, not a failure.
    var tone: CardReadout.Tone {
        kind.isQuestion ? .question : kind.isQuiet || kind == .cancelled ? .quiet : .alert
    }

    /// The transcript the card draws. The Accessibility card only says where the text is; Copy still copies it.
    var shownTranscript: String? { kind == .needsAccessibility ? nil : transcript }

    /// Command-V as the card writes it, and as it is read aloud.
    static let pasteShortcut = "\u{2318}V"
    static func spoken(_ text: String) -> String { text.replacingOccurrences(of: pasteShortcut, with: "Command V") }

    /// The line VoiceOver hears after the header, so it adds to the header instead of repeating it: the header's detail
    /// line when it has one, else that the transcript is safe, else nothing. The bar stays quiet under a card.
    var pillMessage: PillMessage? {
        let lines = header.split(separator: "\n", omittingEmptySubsequences: true)
        let text: String
        if lines.count > 1 {
            text = String(lines[1])
        } else if let spokenDetail {
            text = spokenDetail
        } else if transcript != nil {
            text = Self.textIsSafe
        } else {
            return nil
        }
        return PillMessage(text, isError: !kind.isQuiet)
    }

    static let textIsSafe = "Your text is safe"

    static func secure(_ text: String) -> DeliveryCard {
        DeliveryCard(kind: .secure, header: "Secure field, not pasted", transcript: text, actions: [.copy], countdown: nil)
    }

    /// A take that was meant for a password field and was dropped whole: nothing is shown and nothing is offered to copy.
    static let secureDiscarded = DeliveryCard(
        kind: .secure, header: "Secure field, not pasted\nNothing was kept", transcript: nil, actions: [], countdown: offerWindow)

    /// Secure Input is on and the field couldn't be confirmed as ordinary text, so nothing was pasted.
    static func secureInput(_ text: String) -> DeliveryCard {
        DeliveryCard(
            kind: .secure, header: "Not pasted\nSecure Input is on, so Mouthtype didn't paste. Copy it from here.",
            transcript: text, actions: [.copy], countdown: nil)
    }

    static func nowhere(_ text: String) -> DeliveryCard {
        DeliveryCard(kind: .nowhere, header: "Nothing to paste into", transcript: text, actions: [.copy], countdown: nil)
    }

    /// The text is on the clipboard because Mouthtype can't press Command-V without Accessibility access.
    /// `copyOnly` leaves out the ask, for a user who chose to go on without it.
    static func needsAccessibility(_ text: String, copyOnly: Bool = false) -> DeliveryCard {
        let ask = copyOnly ? "" : "\nAllow Accessibility and Mouthtype pastes for you."
        return DeliveryCard(
            kind: .needsAccessibility, header: "Copied. Press \(pasteShortcut) to paste" + ask,
            transcript: text, actions: [.copy], countdown: offerWindow)
    }

    static func pasteFailed(_ text: String) -> DeliveryCard {
        DeliveryCard(kind: .pasteFailed, header: "Paste failed", transcript: text, actions: [.copy], countdown: nil)
    }

    /// A take that ended because the screen locked or the Mac slept. Nothing was pasted; the text is here to copy.
    /// `partial` is a split paste that stopped partway: `text` is only the part that never went in.
    static func screenAway(_ text: String, partial: Bool = false) -> DeliveryCard {
        DeliveryCard(
            kind: .pasteFailed,
            header: "Screen locked or asleep\n\(partial ? "The rest wasn't pasted" : "The text wasn't pasted"). Copy it from here.",
            transcript: text,
            actions: [.copy], countdown: nil)
    }

    /// A translation that couldn't be made. The untranslated text was not pasted; it is here to copy.
    static func notTranslated(_ text: String, _ error: TakeTranslationError) -> DeliveryCard {
        DeliveryCard(
            kind: .pasteFailed, header: "\(error.reason)\n\(error.advice)", transcript: text, actions: [.copy], countdown: nil)
    }

    /// Every part of a split paste went in, but the last one couldn't be confirmed. Nothing is left to copy.
    static let pastedUnconfirmed = DeliveryCard(
        kind: .pasteFailed, header: "Pasted\nCouldn't confirm the last part", transcript: nil, actions: [], countdown: offerWindow)

    /// The read-back found the field unchanged after a paste. It reuses the failure kind: same colour, same Copy.
    static func notLanded(_ text: String) -> DeliveryCard {
        DeliveryCard(
            kind: .pasteFailed, header: "Paste didn't land", transcript: text,
            actions: [.copy], countdown: nil, spokenDetail: "The field didn't change"
        )
    }

    static func cancelled() -> DeliveryCard {
        DeliveryCard(kind: .cancelled, header: "Cancelled", transcript: nil, actions: [.undo], countdown: undoWindow)
    }

    /// The result of a recovery. Copy only: the focus at launch isn't where the dictation was meant to go.
    static func recovered(_ text: String) -> DeliveryCard {
        DeliveryCard(kind: .recovered, header: "Recovered a dictation", transcript: text, actions: [.copy], countdown: nil)
    }

    /// A launch found a dictation a crash cut off. `ago` is the age of the dictation, `older` how many more were set aside.
    static func recoverOffer(seconds: Double, ago: TimeInterval, older: Int) -> DeliveryCard {
        var header = "Recover your last dictation?\n\(durationText(seconds)), \(agoText(ago))"
        if older > 0 { header += "\nand \(older) older \(older == 1 ? "one" : "ones") in Saved Recordings" }
        return DeliveryCard(kind: .recoverOffer, header: header, transcript: nil, actions: [.recover, .discard], countdown: nil)
    }

    /// The input went away mid-recording; what was captured is saved and waits for Insert or Discard.
    static func micDisconnected(seconds: Double) -> DeliveryCard {
        let count = max(1, Int(seconds.rounded()))
        return DeliveryCard(
            kind: .micDisconnected, header: "Microphone disconnected\n\(count) \(count == 1 ? "second" : "seconds") recorded",
            transcript: nil, actions: [.insert, .discard], countdown: nil
        )
    }

    /// A minute before a recording is stopped for length.
    static func limitWarning(stopsAfter: TimeInterval) -> DeliveryCard {
        DeliveryCard(
            kind: .limitWarning, header: "One minute left\nRecording stops at \(durationText(stopsAfter))", transcript: nil,
            actions: [], countdown: nil
        )
    }

    /// A take that heard nothing. `micName` is the input that was recording, so the fix starts with the right device.
    static func silentMic(_ kind: SilentTakeKind, micName: String?) -> DeliveryCard {
        let mic = micName.flatMap { $0.isEmpty ? nil : $0 } ?? "your microphone"
        let header = kind == .noSignal ? "Microphone heard nothing" : "No speech heard"
        return DeliveryCard(
            kind: .silentMic, header: "\(header)\nCheck \(mic)", transcript: nil,
            actions: [.openSoundSettings], countdown: nil
        )
    }

    static func durationText(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        func unit(_ n: Int, _ name: String) -> String { "\(n) \(name)\(n == 1 ? "" : "s")" }
        guard total >= 60 else { return unit(total, "second") }
        let minutes = total / 60, rest = total % 60
        return rest == 0 ? unit(minutes, "minute") : "\(unit(minutes, "minute")) \(unit(rest, "second"))"
    }

    static func agoText(_ age: TimeInterval) -> String {
        func unit(_ n: Int, _ name: String) -> String { "\(n) \(name)\(n == 1 ? "" : "s") ago" }
        if age < 60 { return "just now" }
        if age < 3600 { return unit(Int(age / 60), "minute") }
        return unit(Int(age / 3600), "hour")
    }

    static func rememberSpelling(_ pair: SpellingPair) -> DeliveryCard {
        DeliveryCard(
            kind: .rememberSpelling, header: "Remember this spelling?", transcript: nil, pair: pair,
            actions: [.save, .notNow], countdown: offerWindow
        )
    }

    /// `pair` is the rule being forgotten: what it hears and what it writes.
    static func forgetSpelling(_ pair: SpellingPair) -> DeliveryCard {
        DeliveryCard(
            kind: .forgetSpelling, header: "Forget this spelling?", transcript: nil, pair: pair,
            actions: [.forget, .keep], countdown: offerWindow
        )
    }

    /// The card a verdict calls for. Only "not landed" speaks.
    static func forVerdict(_ verdict: PasteVerdict, transcript: String) -> DeliveryCard? {
        verdict == .notLanded ? .notLanded(transcript) : nil
    }

    /// The card a delivery outcome calls for, nil when the text went where it was meant to.
    static func forDelivery(_ result: DeliveryResult, transcript: String, copyOnly: Bool = false) -> DeliveryCard? {
        let text = result.finalText.isEmpty ? transcript : result.finalText
        switch (result.method, result.outcome) {
        case (_, .secureDiscard) where result.withholdsTranscript && !result.secureInputBlocked: return .secureDiscarded
        case (_, .secureDiscard): return result.secureInputBlocked ? .secureInput(text) : .secure(text)
        case (.typed, .partialPaste):
            return DeliveryCard(
                kind: .pasteFailed, header: "Typing stopped\nThe rest is here to copy", transcript: result.untypedText ?? text,
                actions: [.copy], countdown: nil)
        case (_, .partialPaste) where result.untypedText == "": return pastedUnconfirmed
        case (_, .partialPaste):
            return DeliveryCard(
                kind: .pasteFailed, header: "Paste stopped\nSome text may already be there", transcript: result.untypedText ?? text,
                actions: [.copy], countdown: nil)
        case (_, .failed(DeliveryResult.screenAwayReason)):
            // Held by the screen: nothing sent copies the clean transcript, not the field-formatted text. An empty rest means every part went in, a partial rest offers only what never did.
            return result.untypedText == "" ? pastedUnconfirmed : screenAway(result.untypedText ?? transcript, partial: result.untypedText != nil)
        case (_, .failed(let reason)):
            return TakeTranslationError.allCases.first { $0.reason == reason }.map { .notTranslated(text, $0) } ?? .pasteFailed(text)
        case (.clipboardOnly, _): return result.needsAccessibility ? .needsAccessibility(text, copyOnly: copyOnly) : .nowhere(text)
        default: return nil
        }
    }
}

/// What the card shows right now.
struct CardViewState: Equatable, Sendable {
    var card: DeliveryCard
    /// Copy was clicked and the card is about to leave.
    var copied = false
    /// Which showing of a card this is, so an identical card that replaces itself starts over.
    var presentation = 0
}
