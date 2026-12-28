import Foundation
import MouthtypeCore

/// What Setup says about its test take: how fast it was spoken next to typing. Kept in memory only, so the take counts
/// toward nothing in Stats. Words, speech time and the minimum are the ones Stats uses. Every figure shown is rounded
/// toward the smaller claim.
struct SetupSpeed: Equatable {
    enum Verdict: Equatable {
        case tooShort
        /// Long enough, with nothing to claim: no faster than typing, or a timing Stats wouldn't trust.
        case noComparison
        /// How many times as fast as typing, in tenths, so 39 is 3.9 times.
        case faster(tenths: Int)
    }

    var transcript: String
    var words: Int
    var speechMs: Int
    var typingWPM: Double
    /// Whether `typingWPM` came from the user's typing test.
    var typingIsMeasured: Bool

    init(transcript: String, speechMs: Int, typingWPM: Double, typingIsMeasured: Bool = false) {
        self.transcript = transcript
        words = TextMetrics.spokenWordCount(transcript)
        self.speechMs = speechMs
        self.typingWPM = typingWPM
        self.typingIsMeasured = typingIsMeasured
    }

    var verdict: Verdict {
        guard StatsEngine.isLongEnoughToRate(words: words, durationMs: speechMs) else { return .tooShort }
        guard StatsEngine.ratedWPM(words: words, durationMs: speechMs) != nil else { return .noComparison }
        // One division of whole numbers, so an exact multiple doesn't land just under itself.
        let tenths = Int((Double(words) * 600_000 / (Double(speechMs) * typingWPM)).rounded(.down))
        return tenths > 10 ? .faster(tenths: tenths) : .noComparison
    }

    var spokenWPM: Int { speechMs > 0 ? words * 60_000 / speechMs : 0 }
    var typingLabel: String { typingIsMeasured ? "Your typing" : "Average typing" }
    var typingRate: String { "\(Int(typingWPM)) words a minute" }
    var spokenRate: String { "\(spokenWPM) words a minute" }

    var title: String {
        guard case let .faster(tenths) = verdict else { return "That works" }
        return "\(Self.decimal(tenths)) times as fast as typing"
    }

    var detail: String {
        switch verdict {
        case .tooShort: "Too short to measure your speed."
        case .noComparison: "Your words came through."
        // The time rounds up, so it never suggests a faster take.
        case .faster: "\(words) words in \(Self.decimal((speechMs + 99) / 100)) seconds, from your test take."
        }
    }

    /// The result as VoiceOver hears it, with both speeds when there is a comparison.
    var spoken: String {
        guard case .faster = verdict else { return "\(title). \(detail)" }
        return "\(title). \(typingLabel), \(typingRate). Your voice, \(spokenRate)."
    }

    private static func decimal(_ tenths: Int) -> String {
        tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
    }
}
