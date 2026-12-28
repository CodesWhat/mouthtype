import Foundation

public struct SubtitleCue: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    /// The speaker's label when speakers were identified. `startsTurn` marks the cue where that speaker starts talking.
    public var speaker: String?
    public var startsTurn = false
}

/// Turns word timings into subtitle cues and writes them as SRT or WebVTT. Times are seconds from the start of the file.
public enum SubtitleFormatter {
    public static let maximumCharacters = 84
    public static let maximumSeconds = 7.0
    public static let gapSeconds = 0.6

    private static let sentenceEnders: Set<Character> = [".", "?", "!", "\u{2026}", "\u{3002}", "\u{FF01}", "\u{FF1F}", "\u{FF0E}", "\u{FF61}", "\u{061F}"]
    private static let closers: Set<Character> = [
        "\"", "'", ")", "]", "}", "\u{201D}", "\u{2019}", "\u{00BB}", "\u{300D}", "\u{300F}", "\u{FF09}", "\u{3011}",
    ]

    /// A cue ends after sentence punctuation (past any closing quote or bracket), before a pause longer than 0.6 s, and
    /// before it would pass 84 characters or 7 seconds. Gaps and spans compare in whole milliseconds.
    public static func cues(from words: [WordTiming]) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var text = ""
        var start = 0.0
        var end = 0.0
        var startMs = 0
        var endMs = 0
        func flush() {
            if !text.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: text)) }
            text = ""
        }
        for word in words {
            let body = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, word.start.isFinite, word.end.isFinite else { continue }
            let wordStart = max(0, word.start)
            let wordEnd = max(wordStart, word.end)
            for (index, piece) in pieces(of: body, start: wordStart, end: wordEnd).enumerated() {
                let pieceStartMs = milliseconds(piece.start)
                let pieceEndMs = milliseconds(piece.end)
                // A piece of an oversized word continues it, so it joins without a space.
                let joiner = index > 0 ? "" : separator(before: piece.text, after: text)
                if !text.isEmpty,
                    pieceStartMs - endMs > Int(gapSeconds * 1000) || text.count + joiner.count + piece.text.count > maximumCharacters
                        || pieceEndMs - startMs > Int(maximumSeconds * 1000)
                {
                    flush()
                }
                if text.isEmpty {
                    start = piece.start
                    startMs = pieceStartMs
                    end = piece.end
                    endMs = pieceEndMs
                    text = piece.text
                } else {
                    text += joiner + piece.text
                    end = max(end, piece.end)
                    endMs = max(endMs, pieceEndMs)
                }
            }
            if endsSentence(body) { flush() }
        }
        flush()
        return cues
    }

    private static func milliseconds(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }

    /// A word that alone passes the character or time limit, cut into bounded pieces with its time shared evenly.
    private static func pieces(of body: String, start: Double, end: Double) -> [(text: String, start: Double, end: Double)] {
        let characters = Array(body)
        let byLength = (characters.count + maximumCharacters - 1) / maximumCharacters
        let byTime = Int(((end - start) / maximumSeconds).rounded(.up))
        let count = min(characters.count, max(1, byLength, byTime))
        guard count > 1 else { return [(body, start, end)] }
        let step = (end - start) / Double(count)
        return (0..<count).map { index in
            let from = index * characters.count / count
            let to = (index + 1) * characters.count / count
            return (String(characters[from..<to]), start + step * Double(index), index == count - 1 ? end : start + step * Double(index + 1))
        }
    }

    /// Kana and ideographs run together without spaces, so timed units of them join as they came.
    static func separator(before next: String, after text: String) -> String {
        guard let last = text.last, let first = next.first else { return "" }
        return isUnspaced(last) && isUnspaced(first) ? "" : " "
    }

    private static func isUnspaced(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0xFF61...0xFF9F: true
            default: false
            }
        }
    }

    private static func endsSentence(_ body: String) -> Bool {
        guard let last = body.last(where: { !closers.contains($0) }) else { return false }
        return sentenceEnders.contains(last)
    }

    /// Cues for each speaker turn. A cue never spans two turns. The first cue of a turn is marked, so SRT can prefix it.
    public static func cues(from turns: [SpeakerTurn]) -> [SubtitleCue] {
        turns.flatMap { turn in
            cues(from: turn.words).enumerated().map { index, cue in
                var labeled = cue
                labeled.speaker = turn.label
                labeled.startsTurn = index == 0
                return labeled
            }
        }
    }

    /// Words joined the way a cue joins them, so kana and ideographs run together and other words take a space.
    public static func joined(_ words: [WordTiming]) -> String {
        var text = ""
        for word in words {
            let body = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            text += separator(before: body, after: text) + body
        }
        return text
    }

    /// A cue's SRT text. SRT has no speaker syntax, so the label opens the cue where the speaker changes.
    private static func srtText(_ cue: SubtitleCue) -> String {
        guard let speaker = cue.speaker, cue.startsTurn else { return cue.text }
        return "\(speaker): \(cue.text)"
    }

    /// A cue's WebVTT text. A speaker becomes a voice tag, which players can style or show as they like.
    private static func vttText(_ cue: SubtitleCue) -> String {
        let text = escapedForVTT(cue.text)
        guard let speaker = cue.speaker else { return text }
        return "<v \(escapedForVTT(speaker))>\(text)"
    }

    public static func srt(_ cues: [SubtitleCue]) -> String {
        cues.enumerated().map { index, cue in
            "\(index + 1)\n\(range(cue, separator: ","))\n\(srtText(cue))\n"
        }.joined(separator: "\n")
    }

    public static func vtt(_ cues: [SubtitleCue]) -> String {
        let body = cues.map { cue in
            "\(range(cue, separator: "."))\n\(vttText(cue))\n"
        }
        return body.isEmpty ? "WEBVTT\n\n" : (["WEBVTT\n"] + body).joined(separator: "\n")
    }

    public static func srt(words: [WordTiming]) -> String { srt(cues(from: words)) }
    public static func vtt(words: [WordTiming]) -> String { vtt(cues(from: words)) }
    public static func srt(turns: [SpeakerTurn]) -> String { srt(cues(from: turns)) }
    public static func vtt(turns: [SpeakerTurn]) -> String { vtt(cues(from: turns)) }

    /// "start --> end" with the end at least a millisecond past the start, as WebVTT requires and players expect.
    private static func range(_ cue: SubtitleCue, separator: String) -> String {
        let startMs = milliseconds(max(0, cue.start))
        let endMs = max(milliseconds(max(0, cue.end)), startMs + 1)
        return "\(clock(startMs, separator: separator)) --> \(clock(endMs, separator: separator))"
    }

    static func timestamp(_ seconds: Double, separator: String) -> String {
        clock(milliseconds(max(0, seconds)), separator: separator)
    }

    private static func clock(_ total: Int, separator: String) -> String {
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
