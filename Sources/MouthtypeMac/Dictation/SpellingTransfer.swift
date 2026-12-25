import Foundation
import MouthtypeCore

/// Where an import file came from. Each source turns its file into the same candidate rows, so the preview, the
/// duplicate and conflict checks and the confirm step are shared and nothing is ever overwritten.
enum SpellingImportSource: Equatable, Sendable {
    case mouthtype, wispr, voiceInk, fluidVoice, typeWhisper, aqua, wordList

    var sheetEyebrow: String {
        switch self {
        case .mouthtype: "Import CSV"
        case .wispr: "Import from Wispr Flow"
        case .voiceInk: "Import from VoiceInk"
        case .fluidVoice: "Import from FluidVoice"
        case .typeWhisper: "Import from TypeWhisper"
        case .aqua: "Import from Aqua Voice"
        case .wordList: "Import a word list"
        }
    }

    var summaryLine: String {
        switch self {
        case .mouthtype: "A heard,written pair per row, or a single name column. Include a header row. Existing spellings stay as they are."
        case .wispr: "A Wispr Flow dictionary CSV: one word per row, or misspelling,correction. No header row. Existing spellings stay as they are."
        case .voiceInk: "A VoiceInk dictionary export. Vocabulary becomes names and each replacement source becomes a heard form. Existing spellings stay as they are."
        case .fluidVoice:
            "A FluidVoice dictionary export. Custom words become names and each replacement source becomes a heard form. "
                + "Case-sensitive replacements and ones with no text to write are left out. Existing spellings stay as they are."
        case .typeWhisper:
            "A TypeWhisper dictionary export. Terms become names and corrections become heard forms. Entries that are off or use regular expressions are left out, as are corrections that are case-sensitive or have no text. "
                + "Existing spellings stay as they are."
        case .aqua: "An Aqua Voice dictionary or replacements file, as TXT, CSV or JSON. Words become names and replacements become heard forms. Existing spellings stay as they are."
        case .wordList: "A text file with one word or phrase per line. Each becomes a name. Existing spellings stay as they are."
        }
    }

    var emptyProblem: String {
        switch self {
        case .mouthtype: "The CSV has no spellings to import."
        case .wispr, .voiceInk, .fluidVoice, .typeWhisper, .aqua, .wordList: "The file has no spellings to import."
        }
    }

    var choosePrompt: String {
        switch self {
        case .mouthtype: "Choose a UTF-8 CSV to preview. Nothing is imported until you confirm."
        case .wispr: "Choose a Wispr Flow dictionary CSV to preview. Nothing is imported until you confirm."
        case .voiceInk: "Choose a VoiceInk dictionary JSON to preview. Nothing is imported until you confirm."
        case .fluidVoice: "Choose a FluidVoice dictionary JSON to preview. Nothing is imported until you confirm."
        case .typeWhisper: "Choose a TypeWhisper dictionary JSON to preview. Nothing is imported until you confirm."
        case .aqua: "Choose an Aqua Voice TXT, CSV or JSON file to preview. Nothing is imported until you confirm."
        case .wordList: "Choose a UTF-8 text file to preview. Nothing is imported until you confirm."
        }
    }

    /// One row of an import file after its source's own parsing, before the shared checks.
    enum Candidate {
        case pair(line: Int, heard: String, written: String)
        case bad(line: Int, heard: String, message: String)
        /// An entry with no literal spelling to save. Counted in the preview, never imported.
        case skipped(Skip)
    }

    enum Skip { case off, regularExpression, noText, caseSensitive }

    /// `fileName` matters to Aqua Voice, whose three file types are told apart by extension, and to the word list, which refuses CSV and TSV.
    func candidates(from data: Data, fileName: String = "") throws -> [Candidate] {
        switch self {
        case .mouthtype: try Self.mouthtypeCandidates(data)
        case .wispr: try Self.wisprCandidates(data)
        case .voiceInk: try Self.voiceInkCandidates(data)
        case .fluidVoice: try Self.fluidVoiceCandidates(data)
        case .typeWhisper: try Self.typeWhisperCandidates(data)
        case .aqua: try Self.aquaCandidates(data, fileName: fileName)
        case .wordList: try Self.wordListCandidates(data, fileName: fileName)
        }
    }

    private static func mouthtypeCandidates(_ data: Data) throws -> [Candidate] {
        let records = try SpellingCSV.records(from: data)
        let header = records.first?.fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? []
        let namesOnly = header == ["name"]
        guard namesOnly || (header.count == 2 && Set(header) == ["heard", "written"]) else {
            throw SpellingCSV.Invalid(message: "Use a name column, or heard,written columns with a header row.")
        }
        let heardColumn = namesOnly ? 0 : header.firstIndex(of: "heard")!
        let writtenColumn = namesOnly ? 0 : header.firstIndex(of: "written")!
        return records.dropFirst().map { record in
            guard record.fields.count == header.count else {
                return .bad(line: record.line, heard: record.fields.first ?? "", message: "Expected \(header.count) column\(header.count == 1 ? "" : "s").")
            }
            return .pair(line: record.line, heard: record.fields[heardColumn], written: record.fields[writtenColumn])
        }
    }

    /// Wispr Flow's dictionary CSV has no header: one column is a vocabulary word, two are misspelling then correction.
    /// Empty fields are dropped, as Wispr does, so `word,` is one word.
    private static func wisprCandidates(_ data: Data) throws -> [Candidate] {
        try SpellingCSV.records(from: data).compactMap { record in
            let fields = record.fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            switch fields.count {
            case 0: return nil
            case 1: return .pair(line: record.line, heard: fields[0], written: fields[0])
            case 2: return .pair(line: record.line, heard: fields[0], written: fields[1])
            default: return .bad(line: record.line, heard: fields[0], message: "Expected one or two columns.")
            }
        }
    }

    private struct VoiceInkArchive: Decodable {
        struct Term: Decodable { let term: String }
        struct Replacement: Decodable {
            let sources: [String]
            let replacement: String
        }
        let format: String?
        let vocabulary: [Term]?
        let replacements: [Replacement]?
    }

    /// VoiceInk's own export (`format` "voiceink.dictionary"): `vocabulary[].term` and `replacements[].sources` to `replacement`.
    private static func voiceInkCandidates(_ data: Data) throws -> [Candidate] {
        guard data.count <= SpellingCSV.maximumBytes else { throw SpellingCSV.Invalid(message: "Choose a file of 1 MiB or smaller.") }
        guard let archive = try? JSONDecoder().decode(VoiceInkArchive.self, from: data), archive.format == "voiceink.dictionary" else {
            throw SpellingCSV.Invalid(message: "This file isn't a VoiceInk dictionary export.")
        }
        var candidates: [Candidate] = []
        for entry in archive.vocabulary ?? [] {
            candidates.append(.pair(line: candidates.count + 1, heard: entry.term, written: entry.term))
        }
        for entry in archive.replacements ?? [] {
            if entry.replacement.allSatisfy(\.isWhitespace) {
                candidates.append(.skipped(.noText))
                continue
            }
            for source in entry.sources {
                candidates.append(.pair(line: candidates.count + 1, heard: source, written: entry.replacement))
            }
        }
        return try capped(candidates)
    }

    private struct FluidVoiceDictionary: Decodable {
        /// A bare string or `{text, weight}`. Mouthtype has no weight, so only the text is read.
        struct Word: Decodable {
            let text: String
            private enum CodingKeys: CodingKey { case text }
            init(from decoder: any Decoder) throws {
                if let bare = try? decoder.singleValueContainer().decode(String.self) {
                    text = bare
                } else {
                    text = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .text)
                }
            }
        }
        struct Replacement: Decodable {
            let from: [String]
            let to: String
            let caseSensitive: Bool?
        }
        let customWords: [Word]
        let replacements: [Replacement]
    }

    private static func fluidVoiceCandidates(_ data: Data) throws -> [Candidate] {
        let json = Data(try text(from: data).utf8)
        guard let file = try? JSONDecoder().decode(FluidVoiceDictionary.self, from: json) else {
            throw SpellingCSV.Invalid(message: "This file isn't a FluidVoice dictionary export.")
        }
        var candidates: [Candidate] = []
        for word in file.customWords {
            candidates.append(.pair(line: candidates.count + 1, heard: word.text, written: word.text))
        }
        for entry in file.replacements {
            if entry.to.allSatisfy(\.isWhitespace) {
                candidates.append(.skipped(.noText))
                continue
            }
            // Mouthtype matches without case, so a case-sensitive rule would rewrite more than it did there.
            if entry.caseSensitive == true {
                candidates.append(.skipped(.caseSensitive))
                continue
            }
            for source in entry.from {
                candidates.append(.pair(line: candidates.count + 1, heard: source, written: entry.to))
            }
        }
        return try capped(candidates)
    }

    private struct TypeWhisperEntry: Decodable {
        enum Kind: String, Decodable { case term, correction }
        let type: Kind
        let original: String
        let replacement: String?
        let isEnabled: Bool
        let isRegex: Bool?
        let caseSensitive: Bool?
    }

    private static func typeWhisperCandidates(_ data: Data) throws -> [Candidate] {
        let json = Data(try text(from: data).utf8)
        guard let entries = try? JSONDecoder().decode([TypeWhisperEntry].self, from: json) else {
            throw SpellingCSV.Invalid(message: "This file isn't a TypeWhisper dictionary export.")
        }
        return try capped(
            entries.enumerated().map { index, entry in
                if !entry.isEnabled { return .skipped(.off) }
                if entry.isRegex == true { return .skipped(.regularExpression) }
                let written = entry.type == .term ? entry.original : entry.replacement ?? ""
                if entry.type == .correction {
                    if written.allSatisfy(\.isWhitespace) { return .skipped(.noText) }
                    if entry.caseSensitive == true { return .skipped(.caseSensitive) }
                }
                return .pair(line: index + 1, heard: entry.original, written: written)
            })
    }

    private static func aquaCandidates(_ data: Data, fileName: String) throws -> [Candidate] {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "json": try aquaJSONCandidates(data)
        case "csv": try aquaCSVCandidates(data)
        default: try aquaTextCandidates(data)
        }
    }

    /// Aqua's `export` wrapper isn't documented, so only a bare list, or an object whose only list is one, is read.
    private static func aquaJSONCandidates(_ data: Data) throws -> [Candidate] {
        let refusal = SpellingCSV.Invalid(message: "This file isn't an Aqua Voice dictionary or replacements file.")
        let json = Data(try text(from: data).utf8)
        guard var value = try? JSONSerialization.jsonObject(with: json) else { throw refusal }
        if let object = value as? [String: Any] {
            let lists = object.values.compactMap { $0 as? [Any] }
            guard lists.count == 1 else { throw refusal }
            value = lists[0]
        }
        guard let list = value as? [Any] else { throw refusal }
        if let words = list as? [String] {
            return try capped(words.enumerated().map { .pair(line: $0.offset + 1, heard: $0.element, written: $0.element) })
        }
        return try capped(
            list.enumerated().map { index, element in
                guard let pair = element as? [String: Any], let from = pair["from"] as? String, let to = pair["to"] as? String else { throw refusal }
                if to.allSatisfy(\.isWhitespace) { return .skipped(.noText) }
                return .pair(line: index + 1, heard: from, written: to)
            })
    }

    /// One column is a word, two are `from,to`. The only headers skipped are `word`, `word,`, `from,to` and `heard,written`.
    private static func aquaCSVCandidates(_ data: Data) throws -> [Candidate] {
        try refuseJSON(text(from: data), message: "This file holds JSON, not CSV.")
        var records = try SpellingCSV.records(from: data)
        let header = records.first?.fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if let header, [["word"], ["word", ""], ["from", "to"], ["heard", "written"]].contains(header) { records.removeFirst() }
        return try capped(
            records.compactMap { record in
                let fields = record.fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                if fields.allSatisfy(\.isEmpty) { return nil }
                if fields.count == 1 || (fields.count == 2 && fields[1].isEmpty) {
                    return .pair(line: record.line, heard: fields[0], written: fields[0])
                }
                guard fields.count == 2 else { return .bad(line: record.line, heard: fields[0], message: "Expected one or two columns.") }
                return .pair(line: record.line, heard: fields[0], written: fields[1])
            })
    }

    /// A word per line, or `from<TAB>to`. A line that starts with `#` is a comment.
    private static func aquaTextCandidates(_ data: Data) throws -> [Candidate] {
        let contents = try text(from: data)
        try refuseJSON(contents, message: "This file holds JSON, not a word list.")
        return try capped(
            lines(contents).compactMap { number, line in
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") { return nil }
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                switch fields.count {
                case 1: return .pair(line: number, heard: fields[0], written: fields[0])
                case 2 where fields[1].isEmpty: return .pair(line: number, heard: fields[0], written: fields[0])
                case 2: return .pair(line: number, heard: fields[0], written: fields[1])
                default: return .bad(line: number, heard: fields[0], message: "Expected a word, or two parts split by one tab.")
                }
            })
    }

    /// Every line is one word or phrase, `#` included.
    private static func wordListCandidates(_ data: Data, fileName: String) throws -> [Candidate] {
        // Both conform to plain text, so the picker lets them through.
        if ["csv", "tsv"].contains((fileName as NSString).pathExtension.lowercased()) {
            throw SpellingCSV.Invalid(message: "A word list is plain text with one word or phrase per line. For a table, save it as CSV and use Import CSV.")
        }
        let contents = try text(from: data)
        try refuseJSON(contents, message: "This file holds JSON, not a word list.")
        return try capped(
            lines(contents).map { number, line in
                let word = line.trimmingCharacters(in: .whitespaces)
                guard !word.contains("\t") else { return .bad(line: number, heard: word, message: "Expected one word or phrase, without tabs.") }
                return .pair(line: number, heard: word, written: word)
            })
    }

    /// UTF-8 with or without a BOM. Other encodings are refused rather than read as garbage.
    private static func text(from data: Data) throws -> String {
        guard data.count <= SpellingCSV.maximumBytes else { throw SpellingCSV.Invalid(message: "Choose a file of 1 MiB or smaller.") }
        guard var text = String(data: data, encoding: .utf8) else { throw SpellingCSV.Invalid(message: "Save the file as UTF-8 text.") }
        if text.first == "\u{feff}" { text.removeFirst() }
        // UTF-16 without a byte order mark decodes as UTF-8 full of nulls.
        guard !text.contains("\0") else { throw SpellingCSV.Invalid(message: "Save the file as UTF-8 text.") }
        return text
    }

    /// The non-blank lines with their line numbers in the file, whatever the line endings.
    private static func lines(_ text: String) -> [(Int, String)] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated().compactMap { index, line in
            line.allSatisfy(\.isWhitespace) ? nil : (index + 1, String(line))
        }
    }

    private static func refuseJSON(_ text: String, message: String) throws {
        let start = text.first { !$0.isWhitespace }
        guard start == "{" || start == "[", (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil else { return }
        throw SpellingCSV.Invalid(message: message)
    }

    private static func capped(_ candidates: [Candidate]) throws -> [Candidate] {
        let importable = candidates.count { if case .skipped = $0 { false } else { true } }
        guard importable <= SpellingCSV.maximumRows else { throw SpellingCSV.Invalid(message: "Import up to 5,000 spellings at a time.") }
        return candidates
    }
}

extension SpellingCSV {
    /// Writes a CSV the importer reads back unchanged: a quoted field when it holds a comma, quote, line break or edge whitespace.
    static func encode(header: [String], rows: [[String]]) -> String {
        func field(_ value: String) -> String {
            let edge = value.first?.isWhitespace == true || value.last?.isWhitespace == true
            guard value.isEmpty || edge || value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) else { return value }
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return ([header] + rows).map { $0.map(field).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    /// The Dictionary as `heard,written`, the same headers Import CSV reads. Starred state is not part of the CSV.
    static func export(_ rules: [DictionaryRule]) -> String {
        encode(header: ["heard", "written"], rows: rules.map { [$0.heard, $0.written] })
    }

    /// Phrases as `trigger,expansion`.
    static func export(_ snippets: [Snippet]) -> String {
        encode(header: ["trigger", "expansion"], rows: snippets.map { [$0.trigger, $0.expansion] })
    }
}
