import Foundation

/// The tables `quiet-eval` writes. WER is total word edits over total reference words, so a dropped take counts every word.
enum QuietEvalReport {
    private struct Row: Hashable {
        var engine: String
        var speech: String
        var level: Double?
        var noise: String
        var snr: Double?

        init(_ outcome: QuietOutcome) {
            engine = outcome.engine
            speech = outcome.clip.synthetic ? "synthetic" : "real"
            level = outcome.clip.levelDbfs
            noise = outcome.clip.noise
            snr = outcome.clip.snrDb
        }

        var cells: String { "\(engine) | \(speech) | \(number(level)) | \(noise) | \(number(snr))" }

        /// Engine, speech, then the loudest level and the best SNR first, with unscaled and clean ahead of both.
        static func order(_ a: Row, _ b: Row) -> Bool {
            if a.engine != b.engine { return a.engine < b.engine }
            if a.speech != b.speech { return a.speech < b.speech }
            if a.level != b.level { return (a.level ?? .infinity) > (b.level ?? .infinity) }
            if a.noise != b.noise { return (a.noise == "none" ? "" : a.noise) < (b.noise == "none" ? "" : b.noise) }
            return (a.snr ?? .infinity) > (b.snr ?? .infinity)
        }
    }

    private static func number(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) } ?? "-" }

    static func wer(_ outcomes: [QuietOutcome]) -> String {
        let words = outcomes.reduce(0) { $0 + $1.referenceWords }
        guard words > 0 else { return "-" }
        return String(format: "%.1f%%", 100 * Double(outcomes.reduce(0) { $0 + $1.edits }) / Double(words))
    }

    private static func delivered(_ outcomes: [QuietOutcome]) -> String {
        "\(outcomes.filter(\.delivered).count)/\(outcomes.count)"
    }

    private static func table(_ outcomes: [QuietOutcome]) -> String {
        var out = "| Engine | Speech | Level | Noise | SNR | Delivered | WER |\n|---|---|---|---|---|---|---|\n"
        let rows = Dictionary(grouping: outcomes, by: Row.init)
        for row in rows.keys.sorted(by: Row.order) {
            let takes = rows[row] ?? []
            out += "| \(row.cells) | \(delivered(takes)) | \(wer(takes)) |\n"
        }
        return out
    }

    /// Text on one line that can't break a table or a list.
    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "/") + "\""
    }

    static func markdown(_ outcomes: [QuietOutcome]) -> String {
        let engines = Set(outcomes.map(\.engine)).sorted()
        var out = "# Soft speech eval\n\nText is what the guard let through. Scaled and `say` audio is not real whispering.\n"

        out += "\n## Speech by level and noise\n\nLevel `-` is the recording as it is.\n\n"
        out += table(outcomes.filter { $0.clip.case == "normal" || $0.clip.case == "level" })

        out += "\n## Click before speech, and speech before 40 s of nothing\n"
        for kind in ["click", "long-tail"] {
            out += "\n### \(kind)\n\n" + table(outcomes.filter { $0.clip.case == kind })
        }

        out += "\n## Where each take that should type stopped\n\n"
        out += "| Engine | Case | " + QuietStage.allCases.map(\.rawValue).joined(separator: " | ") + " |\n"
        out += "|---|---|" + String(repeating: "---|", count: QuietStage.allCases.count) + "\n"
        let speech = outcomes.filter(\.clip.shouldType)
        for engine in engines {
            for kind in Set(speech.map(\.clip.case)).sorted() {
                let takes = speech.filter { $0.engine == engine && $0.clip.case == kind }
                let counts = QuietStage.allCases.map { stage in String(takes.filter { $0.stage == stage }.count) }
                out += "| \(engine) | \(kind) | " + counts.joined(separator: " | ") + " |\n"
            }
        }

        out += "\n## Noise only\n\n"
        let noise = outcomes.filter { $0.clip.case == "noise" }
        for engine in engines {
            let takes = noise.filter { $0.engine == engine }
            let typed = takes.filter(\.delivered)
            out += "- \(engine): \(typed.count) of \(takes.count) clips typed text\n"
            for take in typed { out += "  - \(take.clip.file): \(quoted(take.text))\n" }
        }

        out += "\n## Background speech that should not type\n\n| Engine | Level | Typed | Words |\n|---|---|---|---|\n"
        let background = outcomes.filter { $0.clip.case == "background" }
        for engine in engines {
            for level in Set(background.compactMap(\.clip.levelDbfs)).sorted(by: >) {
                let takes = background.filter { $0.engine == engine && $0.clip.levelDbfs == level }
                out += "| \(engine) | \(number(level)) | \(delivered(takes)) | \(takes.reduce(0) { $0 + $1.edits }) |\n"
            }
        }
        for take in background where take.delivered { out += "- \(take.engine), \(take.clip.file): \(quoted(take.text))\n" }

        let failed = outcomes.filter { $0.ended == .failed }
        if !failed.isEmpty {
            out += "\n## Errors\n\n"
            for take in failed { out += "- \(take.engine), \(take.clip.file): \(take.error ?? "")\n" }
        }
        return out
    }
}
