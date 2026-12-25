import CryptoKit
import Foundation

/// The other apps whose history Mouthtype can read. The raw value is what `dictation.imported_from` stores.
public enum HistoryImportSource: String, CaseIterable, Sendable {
    case voiceInk = "voiceink"
    case fluidVoice = "fluidvoice"
    case typeWhisper = "typewhisper"

    public var appName: String {
        switch self {
        case .voiceInk: "VoiceInk"
        case .fluidVoice: "FluidVoice"
        case .typeWhisper: "TypeWhisper"
        }
    }

    /// What a take's details say about where it came from, for the stored `imported_from` value.
    public static func takeLabel(_ stored: String) -> String {
        "Imported from \(Self(rawValue: stored)?.appName ?? "another app")"
    }
}

/// One take read out of another app's file. Nothing else in the file is kept: no audio, window titles, URLs, prompts,
/// model names or settings.
public struct ImportedTake: Sendable, Equatable {
    /// A stable hash of the source, time and text, so the same take read twice is one take.
    public let id: String
    public let startedAt: Date
    public let text: String
    /// What that app's engine heard before cleanup.
    public let rawText: String?
    public let appName: String?
    public let appBundleID: String?

    public init(
        source: HistoryImportSource, startedAt: Date, text: String, rawText: String? = nil, appName: String? = nil,
        appBundleID: String? = nil
    ) {
        let milliseconds = Int64((startedAt.timeIntervalSince1970 * 1000).rounded())
        var hash = SHA256()
        hash.update(data: Data("\(source.rawValue)\u{1F}\(milliseconds)\u{1F}".utf8))
        hash.update(data: Data(text.utf8))
        id = "import-" + DigestHex.string(hash.finalize())
        self.startedAt = startedAt
        self.text = text
        self.rawText = rawText
        self.appName = appName
        self.appBundleID = appBundleID
    }
}

/// What a file held: the takes that can be read, in file order, and a count of everything left out.
public struct HistoryImportFile: Sendable, Equatable {
    public let source: HistoryImportSource
    public var takes: [ImportedTake] = []
    /// Rows that couldn't be read at all.
    public var unreadable = 0
    /// Rows whose time is missing, can't be read, is in the future or is before 2000.
    public var badTime = 0
    public var noText = 0
    public var tooLong = 0
    /// Rows that say the same thing as an earlier row in the same file.
    public var repeated = 0

    public init(source: HistoryImportSource) { self.source = source }
}

/// Why a whole file was refused, in words for the person who picked it. It never quotes the file.
public struct HistoryImportRefusal: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

public enum HistoryImport {
    public static let maximumBytes = 100_000_000
    public static let maximumTakes = 100_000
    /// Longest text one take may hold, before or after cleanup.
    public static let maximumCharacters = 100_000
    /// 2000-01-01 00:00 UTC.
    static let earliest = Date(timeIntervalSince1970: 946_684_800)
    static let maximumNameCharacters = 200
    /// The most a JSON file may hold, counting 1 for an array item and `memberWeight` for an object member. The JSON
    /// parser indexes all of them before the first take is read, so millions of tiny ones cost gigabytes, and a member
    /// costs several times what an item does. A backup can carry long lists of numbers beside its history.
    static let maximumWeight = 15_000_000
    static let memberWeight = 3

    static let tooBig = HistoryImportRefusal("This file is over 100 MB, so it can't be imported.")
    static let tooMany = HistoryImportRefusal("This file has more than 100,000 takes, so it can't be imported.")
    static let tooComplex = HistoryImportRefusal("This file holds too many separate items to be a history export, so it can't be imported.")
    static let notUTF8 = HistoryImportRefusal("This file isn't UTF-8 text, so it can't be read.")

    /// Reads and checks the file the person picked. Blocks, so call it off the main thread.
    public static func read(
        _ url: URL, source: HistoryImportSource, now: Date = Date(), isCancelled: () -> Bool = { false }
    ) throws -> HistoryImportFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // The size is checked before reading, so a huge file is never loaded.
        let size = try handle.seekToEnd()
        guard size <= maximumBytes else { throw tooBig }
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        return try parse(data, source: source, now: now, isCancelled: isCancelled)
    }

    public static func parse(
        _ data: Data, source: HistoryImportSource, now: Date = Date(), isCancelled: () -> Bool = { false }
    ) throws -> HistoryImportFile {
        guard data.count <= maximumBytes else { throw tooBig }
        // The check's copy of the text is dropped before anything is parsed.
        guard isUTF8(data) else { throw notUTF8 }
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        if isCancelled() { throw CancellationError() }
        if source != .voiceInk, holdsTooMuch(body) { throw tooComplex }
        var collector = Collector(source: source, now: now)
        switch source {
        case .voiceInk: try readVoiceInk(body, into: &collector, isCancelled: isCancelled)
        case .fluidVoice: try readFluidVoice(body, into: &collector, isCancelled: isCancelled)
        case .typeWhisper: try readTypeWhisper(body, into: &collector, isCancelled: isCancelled)
        }
        return collector.file
    }

    private static func isUTF8(_ data: Data) -> Bool {
        // A UTF-16 file with no byte order mark is valid UTF-8 as bytes, with a zero in its first two.
        !data.prefix(2).contains(0) && String(data: data, encoding: .utf8) != nil
    }

    /// Weighs the commas, opening brackets and colons outside strings, one pass with nothing built.
    private static func holdsTooMuch(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var weight = 0
            var inString = false
            var escaped = false
            for byte in bytes {
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                    continue
                }
                switch byte {
                case UInt8(ascii: "\""): inString = true
                case UInt8(ascii: ","), UInt8(ascii: "["), UInt8(ascii: "{"): weight += 1
                // The comma or bracket before a member has counted 1 of its weight.
                case UInt8(ascii: ":"): weight += memberWeight - 1
                default: continue
                }
                if weight > maximumWeight { return true }
            }
            return false
        }
    }

    /// Whether the text is one whole ISO 8601 date and time naming a real moment: `YYYY-MM-DDTHH:MM:SS`, an optional
    /// fraction, then `Z` or an offset. Foundation's parser also takes trailing text, the 30th of February and hour 24.
    static func isWholeISO8601(_ text: String) -> Bool {
        guard text.utf8.count <= 40 else { return false }
        let bytes = [UInt8](text.utf8)
        var index = 0
        func number(_ digits: Int) -> Int? {
            var value = 0
            for _ in 0..<digits {
                guard index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") else { return nil }
                value = value * 10 + Int(bytes[index] - UInt8(ascii: "0"))
                index += 1
            }
            return value
        }
        func skip(_ allowed: String) -> Bool {
            guard index < bytes.count, allowed.utf8.contains(bytes[index]) else { return false }
            index += 1
            return true
        }
        guard let year = number(4), skip("-"), let month = number(2), skip("-"), let day = number(2), skip("T"),
            let hour = number(2), skip(":"), let minute = number(2), skip(":"), let second = number(2),
            (1...12).contains(month), hour < 24, minute < 60, second < 60
        else { return false }
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day >= 1, day <= days[month - 1] else { return false }
        if skip(".") {
            guard number(1) != nil else { return false }
            while number(1) != nil {}
        }
        if !skip("Z") {
            guard skip("+-"), let hours = number(2), hours < 24 else { return false }
            _ = skip(":")
            guard let minutes = number(2), minutes < 60 else { return false }
        }
        return index == bytes.count
    }

    // MARK: Shared row checks

    /// One row's fields after its source's own parsing, before the shared checks.
    fileprivate struct Fields {
        var time: String?
        var text: String?
        var rawText: String?
        var appName: String?
        var appBundleID: String?
    }

    fileprivate struct Collector {
        var file: HistoryImportFile
        private var seen = Set<String>()
        private let now: Date
        private let plain = Date.ISO8601FormatStyle()
        private let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

        init(source: HistoryImportSource, now: Date) {
            file = HistoryImportFile(source: source)
            self.now = now
        }

        mutating func add(_ fields: Fields) {
            let text = Self.storable(fields.text)
            guard let text else {
                file.noText += 1
                return
            }
            let rawText = Self.storable(fields.rawText)
            guard !Self.isTooLong(text), !(rawText.map(Self.isTooLong) ?? false) else {
                file.tooLong += 1
                return
            }
            guard let time = fields.time, HistoryImport.isWholeISO8601(time),
                let date = (try? plain.parse(time)) ?? (try? fractional.parse(time)),
                date >= HistoryImport.earliest, date <= now
            else {
                file.badTime += 1
                return
            }
            let take = ImportedTake(
                source: file.source, startedAt: date, text: text, rawText: rawText, appName: Self.name(fields.appName),
                appBundleID: Self.name(fields.appBundleID))
            guard seen.insert(take.id).inserted else {
                file.repeated += 1
                return
            }
            file.takes.append(take)
        }

        /// Nil for blank text. A null character would cut the stored text short, so it goes.
        private static func storable(_ text: String?) -> String? {
            guard var text else { return nil }
            if text.utf8.contains(0) { text.removeAll { $0 == "\0" } }
            return text.allSatisfy(\.isWhitespace) ? nil : text
        }

        private static func isTooLong(_ text: String) -> Bool {
            text.utf8.count > HistoryImport.maximumCharacters && text.count > HistoryImport.maximumCharacters
        }

        /// An app's name or bundle id, on one line so it can't add a heading of its own to the history export.
        private static func name(_ value: String?) -> String? {
            guard let value = storable(value), value.utf8.count <= HistoryImport.maximumNameCharacters * 4,
                value.count <= HistoryImport.maximumNameCharacters
            else { return nil }
            return value.split(whereSeparator: \.isNewline).joined(separator: " ")
        }
    }

    // MARK: VoiceInk

    /// VoiceInk's history CSV. Columns are found by header name.
    private static func readVoiceInk(_ data: Data, into collector: inout Collector, isCancelled: () -> Bool) throws {
        let refusal = HistoryImportRefusal(
            "This isn't a VoiceInk history CSV. It needs the Original Transcript, Enhanced Transcript and Timestamp columns.")
        try data.withUnsafeBytes { raw in
            var csv = VoiceInkCSV(bytes: raw.bindMemory(to: UInt8.self))
            guard let header = csv.next(), let names = header.map({ $0.map(csv.string) }),
                let original = names.firstIndex(of: "Original Transcript"),
                let enhanced = names.firstIndex(of: "Enhanced Transcript"),
                let timestamp = names.firstIndex(of: "Timestamp")
            else { throw refusal }
            var rows = 0
            while let row = csv.next() {
                rows += 1
                guard rows <= maximumTakes else { throw tooMany }
                if rows.isMultiple(of: 1000), isCancelled() { throw CancellationError() }
                guard let row, row.count == names.count else {
                    collector.file.unreadable += 1
                    continue
                }
                let heard = csv.string(row[original])
                let cleaned = csv.string(row[enhanced])
                collector.add(
                    Fields(
                        time: csv.string(row[timestamp]), text: cleaned.allSatisfy(\.isWhitespace) ? heard : cleaned,
                        rawText: heard))
            }
        }
    }

    // MARK: JSON

    private static let fluidVoiceRefusal = HistoryImportRefusal("This isn't a FluidVoice backup with dictation history.")
    private static let typeWhisperRefusal = HistoryImportRefusal("This isn't a TypeWhisper history export.")

    private struct FluidVoiceBackup: Decodable {
        let transcriptionHistory: Rows<FluidVoiceEntry>
    }

    private struct FluidVoiceEntry: Decodable {
        let fields: Fields

        private enum Keys: String, CodingKey { case timestamp, rawText, processedText, appName }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            let raw = try? values.decode(String.self, forKey: .rawText)
            let processed = try? values.decode(String.self, forKey: .processedText)
            let cleaned = processed.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
            fields = Fields(
                time: try? values.decode(String.self, forKey: .timestamp), text: cleaned ?? raw, rawText: raw,
                appName: try? values.decode(String.self, forKey: .appName))
        }
    }

    private struct TypeWhisperRecord: Decodable {
        let fields: Fields
        /// Has a time and some text key, which no other TypeWhisper export does.
        let isHistory: Bool

        private enum Keys: String, CodingKey { case timestamp, text, rawText, app }
        private enum AppKeys: String, CodingKey { case name, bundleId }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            let app = try? values.nestedContainer(keyedBy: AppKeys.self, forKey: .app)
            fields = Fields(
                time: try? values.decode(String.self, forKey: .timestamp), text: try? values.decode(String.self, forKey: .text),
                rawText: try? values.decode(String.self, forKey: .rawText),
                appName: try? app?.decode(String.self, forKey: .name),
                appBundleID: try? app?.decode(String.self, forKey: .bundleId))
            isHistory = values.contains(.timestamp) && (values.contains(.text) || values.contains(.rawText))
        }
    }

    /// TypeWhisper writes one object for one record and an array for several.
    private enum TypeWhisperExport: Decodable {
        case one(TypeWhisperRecord)
        case several(Rows<TypeWhisperRecord>)

        init(from decoder: Decoder) throws {
            if (try? decoder.unkeyedContainer()) != nil {
                self = .several(try Rows(from: decoder))
            } else {
                self = .one(try TypeWhisperRecord(from: decoder))
            }
        }
    }

    /// An array read element by element, so one that can't be read never takes the rest with it, and a list that's too
    /// long is refused before all of it is decoded.
    private struct Rows<Element: Decodable>: Decodable {
        private struct Lenient: Decodable {
            let value: Element?
            init(from decoder: Decoder) { value = try? Element(from: decoder) }
        }

        let values: [Element?]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var values: [Element?] = []
            while !container.isAtEnd {
                guard values.count < HistoryImport.maximumTakes else { throw HistoryImport.tooMany }
                values.append(try container.decode(Lenient.self).value)
            }
            self.values = values
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data, refusal: HistoryImportRefusal) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let error as HistoryImportRefusal {
            throw error
        } catch {
            throw refusal
        }
    }

    private static func readFluidVoice(_ data: Data, into collector: inout Collector, isCancelled: () -> Bool) throws {
        let backup = try decode(FluidVoiceBackup.self, from: data, refusal: fluidVoiceRefusal)
        try collect(backup.transcriptionHistory.values.lazy.map { $0?.fields }, into: &collector, isCancelled: isCancelled)
    }

    private static func readTypeWhisper(_ data: Data, into collector: inout Collector, isCancelled: () -> Bool) throws {
        let records: [TypeWhisperRecord?]
        switch try decode(TypeWhisperExport.self, from: data, refusal: typeWhisperRefusal) {
        case .one(let record): records = [record]
        case .several(let rows): records = rows.values
        }
        guard records.isEmpty || records.contains(where: { $0?.isHistory == true }) else { throw typeWhisperRefusal }
        try collect(records.lazy.map { $0?.fields }, into: &collector, isCancelled: isCancelled)
    }

    private static func collect(
        _ rows: some Sequence<Fields?>, into collector: inout Collector, isCancelled: () -> Bool
    ) throws {
        for (index, fields) in rows.enumerated() {
            if index.isMultiple(of: 1000), isCancelled() { throw CancellationError() }
            if let fields { collector.add(fields) } else { collector.file.unreadable += 1 }
        }
    }
}

/// VoiceInk's CSV, read from bytes. Its writer doubles every quote but only wraps a field that has a comma or `\n`, so a
/// field opening with an odd number of quotes is wrapped and one opening with an even number isn't. Either way `""`
/// means `"`. To that writer `\r\n` is one character, not `\n`, so text with Windows line breaks goes out unwrapped: when
/// the header ends in a bare `\n`, as VoiceInk writes it, `\r\n` in an unwrapped field is text. A file whose header ends
/// in `\r\n` was saved again by something else, and there `\r\n` ends a row.
struct VoiceInkCSV {
    /// VoiceInk writes ten columns. A row with more than this can't be read, and nothing past the limit is kept.
    static let maximumColumns = 64

    struct Field {
        let range: Range<Int>
    }

    private let bytes: UnsafeBufferPointer<UInt8>
    private let windowsRows: Bool
    private var position = 0
    /// A wrapped field has already run to the end of the file once, so the next one that does isn't retried line by line.
    private var ranOut = false

    private static let quote = UInt8(ascii: "\"")
    private static let comma = UInt8(ascii: ",")
    private static let newline = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")

    init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
        let headerEnd = bytes.firstIndex(of: Self.newline)
        windowsRows = headerEnd.map { $0 > 0 && bytes[$0 - 1] == Self.carriageReturn } ?? false
    }

    /// Whether the byte here ends a row, outside a wrapped field.
    private func endsRow(_ index: Int) -> Bool {
        bytes[index] == Self.newline && (windowsRows || index == 0 || bytes[index - 1] != Self.carriageReturn)
    }

    func string(_ field: Field) -> String {
        let value = String(decoding: UnsafeBufferPointer(rebasing: bytes[field.range]), as: UTF8.self)
        return value.utf8.contains(Self.quote) ? value.replacingOccurrences(of: "\"\"", with: "\"") : value
    }

    /// The next row that isn't blank: nil at the end of the file, and `.some(nil)` for a row that can't be read.
    mutating func next() -> [Field]?? {
        while position < bytes.count {
            let rowStart = position
            var fields: [Field] = []
            var tooWide = false
            while true {
                let value: Range<Int>
                var quotes = position
                while quotes < bytes.count, bytes[quotes] == Self.quote { quotes += 1 }
                let wrapped = !(quotes - position).isMultiple(of: 2)
                if wrapped {
                    var index = position + 1
                    var closing: Int?
                    while index < bytes.count {
                        if bytes[index] != Self.quote {
                            index += 1
                        } else if index + 1 < bytes.count, bytes[index + 1] == Self.quote {
                            index += 2
                        } else {
                            closing = index
                            break
                        }
                    }
                    guard let closing else {
                        // Never closed. Give up on its first line only, so the lines after it are still read.
                        if ranOut { position = bytes.count } else { skipLine(from: rowStart) }
                        ranOut = true
                        return .some(nil)
                    }
                    value = (position + 1)..<closing
                    position = closing + 1
                    if position + 1 < bytes.count, bytes[position] == Self.carriageReturn, bytes[position + 1] == Self.newline {
                        position += 1
                    }
                    if position < bytes.count, bytes[position] != Self.comma, bytes[position] != Self.newline {
                        skipLine(from: position)
                        return .some(nil)
                    }
                } else {
                    var end = position
                    while end < bytes.count, bytes[end] != Self.comma, !endsRow(end) { end += 1 }
                    var last = end
                    // The `\r` of a Windows row ending isn't part of the field.
                    if windowsRows, last > position, end == bytes.count || bytes[end] == Self.newline,
                        bytes[last - 1] == Self.carriageReturn
                    {
                        last -= 1
                    }
                    value = position..<last
                    position = end
                }
                if fields.count < Self.maximumColumns { fields.append(Field(range: value)) } else { tooWide = true }
                let more = position < bytes.count && bytes[position] == Self.comma
                if position < bytes.count { position += 1 }
                if !more { break }
            }
            if fields.count == 1, fields[0].range.isEmpty { continue }
            return tooWide ? .some(nil) : .some(fields)
        }
        return nil
    }

    private mutating func skipLine(from start: Int) {
        var index = start
        while index < bytes.count, !endsRow(index) { index += 1 }
        position = min(index + 1, bytes.count)
    }
}
