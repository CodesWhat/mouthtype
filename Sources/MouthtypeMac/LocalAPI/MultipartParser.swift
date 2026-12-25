import Foundation

#if canImport(Glibc)
import Glibc
#endif

/// A header value such as `form-data; name="file"; filename="a.wav"`.
struct HeaderParameters: Equatable {
    /// The part before the first `;`, lowercased.
    var value: String
    var parameters: [String: String]
    /// The parameters whose value was a quoted string.
    var quoted: Set<String> = []

    /// Nil when a parameter is malformed, unterminated or repeated.
    init?(_ header: String) {
        var rest = Substring(header)
        func skipSpaces() { rest = rest.drop { $0 == " " || $0 == "\t" } }
        skipSpaces()
        value = rest.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        rest = rest.drop { $0 != ";" }
        parameters = [:]
        while rest.first == ";" {
            rest = rest.dropFirst()
            skipSpaces()
            if rest.isEmpty { break }
            let name = rest.prefix { $0 != "=" && $0 != ";" }
            rest = rest[name.endIndex...]
            guard rest.first == "=" else { return nil }
            rest = rest.dropFirst()
            var text = ""
            let isQuoted = rest.first == "\""
            if isQuoted {
                rest = rest.dropFirst()
                while true {
                    guard var character = rest.popFirst() else { return nil }
                    if character == "\"" { break }
                    if character == "\\", let next = rest.first, next == "\"" || next == "\\" {
                        character = next
                        rest = rest.dropFirst()
                    }
                    text.append(character)
                }
            } else {
                let plain = rest.prefix { $0 != ";" && $0 != " " && $0 != "\t" }
                text = String(plain)
                rest = rest[plain.endIndex...]
            }
            skipSpaces()
            guard rest.isEmpty || rest.first == ";" else { return nil }
            let key = name.trimmingCharacters(in: .whitespaces).lowercased()
            guard parameters.updateValue(text, forKey: key) == nil else { return nil }
            if isQuoted { quoted.insert(key) }
        }
        guard rest.isEmpty else { return nil }
    }
}

struct MultipartPart: Equatable, Sendable {
    var name: String
    /// Set when the part is a file.
    var filename: String?
}

enum MultipartEvent: Equatable {
    case begin(MultipartPart)
    case data(Data)
    case end
}

/// Splits a `multipart/form-data` body into parts as its bytes arrive. It holds back no more than a delimiter's length
/// of a part's content, so a large file passes straight through.
struct MultipartParser {
    static let maximumHeaderBytes = 8 * 1024
    static let maximumParts = 32

    struct Failure: Error, Equatable {
        let message: String
    }

    private enum State { case start, afterDelimiter, headers, body, done }
    private var state = State.start
    private var buffer: [UInt8] = []
    private var parts = 0
    private let delimiter: [UInt8]

    /// The boundary from a `Content-Type`, when it is a `multipart/form-data` one with a boundary RFC 2046 allows.
    static func boundary(contentType: String) -> String? {
        guard let header = HeaderParameters(contentType), header.value == "multipart/form-data",
            let boundary = header.parameters["boundary"], (1...70).contains(boundary.utf8.count), boundary.last != " "
        else { return nil }
        let punctuation = "'()+_,-./:=? "
        guard boundary.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || punctuation.contains($0)) }) else { return nil }
        return boundary
    }

    init(boundary: String) {
        delimiter = Array("\r\n--\(boundary)".utf8)
        // The first delimiter has no line break before it. Supplying one lets a single search find them all.
        buffer = [0x0D, 0x0A]
    }

    /// Bytes kept back between calls.
    var heldBytes: Int { buffer.count }

    mutating func append(_ data: Data, emit: (MultipartEvent) throws -> Void) throws {
        buffer.append(contentsOf: data)
        while true {
            switch state {
            case .start:
                guard buffer.count >= delimiter.count else {
                    guard delimiter.starts(with: buffer) else { throw Failure(message: "The upload doesn't start with its boundary.") }
                    return
                }
                guard buffer.starts(with: delimiter) else { throw Failure(message: "The upload doesn't start with its boundary.") }
                buffer.removeFirst(delimiter.count)
                state = .afterDelimiter
            case .afterDelimiter:
                guard buffer.count >= 2 else { return }
                if buffer[0] == 0x2D, buffer[1] == 0x2D {
                    state = .done
                } else {
                    guard buffer[0] == 0x0D, buffer[1] == 0x0A else { throw Failure(message: "Malformed multipart boundary.") }
                    buffer.removeFirst(2)
                    parts += 1
                    guard parts <= Self.maximumParts else { throw Failure(message: "Too many form fields.") }
                    state = .headers
                }
            case .headers:
                let end = Self.find([0x0D, 0x0A, 0x0D, 0x0A], in: buffer)
                // Without an end yet, up to three of the last bytes may be the blank line arriving, which doesn't count.
                guard (end ?? buffer.count - 3) <= Self.maximumHeaderBytes else {
                    throw Failure(message: "A form field's headers are too large.")
                }
                guard let end else { return }
                try emit(.begin(Self.part(Array(buffer[0..<end]))))
                buffer.removeFirst(end + 4)
                state = .body
            case .body:
                if let found = Self.find(delimiter, in: buffer) {
                    if found > 0 { try emit(.data(Data(buffer[0..<found]))) }
                    try emit(.end)
                    buffer.removeFirst(found + delimiter.count)
                    state = .afterDelimiter
                } else {
                    // The tail may be the start of a delimiter split across two reads.
                    let safe = buffer.count - (delimiter.count - 1)
                    guard safe > 0 else { return }
                    try emit(.data(Data(buffer[0..<safe])))
                    buffer.removeFirst(safe)
                    return
                }
            case .done:
                buffer.removeAll()
                return
            }
        }
    }

    /// Call once the body has ended.
    func finish() throws {
        guard state == .done else { throw Failure(message: "The upload ended before its closing boundary.") }
    }

    /// `memchr` and `memcmp` are on every platform the fuzz targets build on, which `memmem` isn't.
    private static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        haystack.withUnsafeBytes { bytes in
            needle.withUnsafeBytes { pattern in
                guard let base = bytes.baseAddress, let sought = pattern.baseAddress, bytes.count >= pattern.count else { return nil }
                let last = bytes.count - pattern.count
                var start = 0
                while start <= last, let first = memchr(base + start, Int32(needle[0]), last - start + 1) {
                    start = base.distance(to: UnsafeRawPointer(first))
                    if memcmp(base + start, sought, pattern.count) == 0 { return start }
                    start += 1
                }
                return nil
            }
        }
    }

    private static func part(_ bytes: [UInt8]) throws -> MultipartPart {
        let malformed = Failure(message: "Malformed form field headers.")
        guard let text = String(bytes: bytes, encoding: .utf8) else { throw malformed }
        var disposition: HeaderParameters?
        // Split on code units: "\r\n" is one Character, and a lone CR or LF has to be seen.
        for line in text.components(separatedBy: "\r\n") {
            guard !line.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }),
                line.first != " ", line.first != "\t", let colon = line.firstIndex(of: ":")
            else { throw malformed }
            guard line[..<colon].lowercased() == "content-disposition" else { continue }
            guard disposition == nil, let value = HeaderParameters(String(line[line.index(after: colon)...])) else { throw malformed }
            disposition = value
        }
        guard let disposition, disposition.value == "form-data", let name = disposition.parameters["name"] else { throw malformed }
        var filename = disposition.parameters["filename"]
        if filename == nil, let extended = disposition.parameters["filename*"] {
            // The grammar has no quoted form.
            guard !disposition.quoted.contains("filename*"), let decoded = decodeExtended(extended) else { throw malformed }
            filename = decoded
        }
        return MultipartPart(name: name, filename: filename)
    }

    /// An RFC 5987 value such as `UTF-8''take%20one.wav`. Only UTF-8 is taken.
    private static func decodeExtended(_ value: String) -> String? {
        let pieces = value.split(separator: "'", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0].lowercased() == "utf-8",
            pieces[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        let punctuation = Array("!#$&+-.^_`|~".utf8)
        var rest = Array(pieces[2].utf8)[...]
        var bytes: [UInt8] = []
        while let byte = rest.popFirst() {
            let character = Character(Unicode.Scalar(byte))
            if character == "%" {
                guard let high = rest.popFirst().flatMap({ Character(Unicode.Scalar($0)).hexDigitValue }),
                    let low = rest.popFirst().flatMap({ Character(Unicode.Scalar($0)).hexDigitValue })
                else { return nil }
                bytes.append(UInt8(high << 4 | low))
            } else {
                guard byte < 0x80, character.isLetter || character.isNumber || punctuation.contains(byte) else { return nil }
                bytes.append(byte)
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}
