import Foundation

public struct SubtitleCue: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
}

/// Turns word timings into subtitle cues and writes them as SRT or WebVTT. Times are seconds from the start of the file.
public enum SubtitleFormatter {
    public static let maximumCharacters = 84
    public static let maximumSeconds = 7.0
    public static let gapSeconds = 0.6

    /// A cue ends after sentence punctuation, before a pause longer than 0.6 s, and before it would pass 84
    /// characters or 7 seconds.
    public static func cues(from words: [WordTiming]) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var text = ""
        var start = 0.0
        var end = 0.0
        func flush() {
            if !text.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: text)) }
            text = ""
        }
        for word in words {
            let body = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, word.start.isFinite, word.end.isFinite else { continue }
            let wordStart = max(0, word.start)
            let wordEnd = max(wordStart, word.end)
            if !text.isEmpty,
                wordStart - end > gapSeconds || text.count + 1 + body.count > maximumCharacters || wordEnd - start > maximumSeconds
            {
                flush()
            }
            if text.isEmpty {
                start = wordStart
                text = body
            } else {
                text += " " + body
            }
            end = max(end, wordEnd)
            if let last = body.last, ".?!\u{2026}".contains(last) { flush() }
        }
        flush()
        return cues
    }

    public static func srt(_ cues: [SubtitleCue]) -> String {
        cues.enumerated().map { index, cue in
            "\(index + 1)\n\(timestamp(cue.start, separator: ",")) --> \(timestamp(cue.end, separator: ","))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }

    public static func vtt(_ cues: [SubtitleCue]) -> String {
        let body = cues.map { cue in
            "\(timestamp(cue.start, separator: ".")) --> \(timestamp(cue.end, separator: "."))\n\(escapedForVTT(cue.text))\n"
        }
        return (["WEBVTT\n"] + body).joined(separator: "\n")
    }

    public static func srt(words: [WordTiming]) -> String { srt(cues(from: words)) }
    public static func vtt(words: [WordTiming]) -> String { vtt(cues(from: words)) }

    static func timestamp(_ seconds: Double, separator: String) -> String {
        let total = Int((max(0, seconds) * 1000).rounded())
        let (hours, rest) = total.quotientAndRemainder(dividingBy: 3_600_000)
        let (minutes, rest2) = rest.quotientAndRemainder(dividingBy: 60_000)
        let (secs, millis) = rest2.quotientAndRemainder(dividingBy: 1000)
        let two = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        let three = millis < 10 ? "00\(millis)" : millis < 100 ? "0\(millis)" : "\(millis)"
        return "\(two(hours)):\(two(minutes)):\(two(secs))\(separator)\(three)"
    }

    private static func escapedForVTT(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
