import Foundation

/// The head of one HTTP/1.x request.
struct HTTPRequestHead: Equatable, Sendable {
    var method: String
    /// The request target without its query.
    var path: String
    /// Names are lowercased. Repeats are kept, so a check can insist on exactly one.
    var headers: [(name: String, value: String)]
    var contentLength: Int?
    var chunked = false

    func values(_ name: String) -> [String] { headers.filter { $0.name == name }.map(\.value) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.method == rhs.method && lhs.path == rhs.path && lhs.contentLength == rhs.contentLength && lhs.chunked == rhs.chunked
            && lhs.headers.map(\.name) == rhs.headers.map(\.name) && lhs.headers.map(\.value) == rhs.headers.map(\.value)
    }
}

/// Why a request's bytes can't be accepted. The message never repeats anything the client sent.
struct HTTPParseError: Error, Equatable {
    let status: Int
    let message: String

    static func malformed(_ message: String = "Malformed request.") -> Self { Self(status: 400, message: message) }
}

/// Reads a request head from bytes as they arrive. It's strict: anything two HTTP readers could disagree about is refused.
struct HTTPHeadParser {
    static let maximumBytes = 16 * 1024

    private var buffer: [UInt8] = []
    private var scanned = 0

    /// Bytes kept back between calls.
    var heldBytes: Int { buffer.count }

    /// Nil until the blank line has arrived. `rest` is whatever came after it, the start of the body.
    mutating func append(_ bytes: some Sequence<UInt8>) throws -> (head: HTTPRequestHead, rest: Data)? {
        buffer.append(contentsOf: bytes)
        while scanned < buffer.count {
            let byte = buffer[scanned]
            // A lone CR or LF ends a line for some readers and not for others.
            if byte == 0x0A, scanned == 0 || buffer[scanned - 1] != 0x0D { throw HTTPParseError.malformed() }
            if scanned > 0, buffer[scanned - 1] == 0x0D, byte != 0x0A { throw HTTPParseError.malformed() }
            scanned += 1
            guard scanned <= Self.maximumBytes else { throw HTTPParseError(status: 413, message: "The request headers are too large.") }
            if byte == 0x0A, scanned >= 4, buffer[scanned - 3] == 0x0A {
                let head = try Self.head(Array(buffer[0..<(scanned - 4)]))
                return (head, Data(buffer[scanned...]))
            }
        }
        return nil
    }

    private static func head(_ bytes: [UInt8]) throws -> HTTPRequestHead {
        // Every LF here follows a CR, and every CR precedes an LF.
        let lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map { line in
            line.last == 0x0D ? line.dropLast() : line
        }
        guard let requestLine = lines.first else { throw HTTPParseError.malformed() }
        let parts = requestLine.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3, isToken(parts[0]), parts[1].first == 0x2F, parts[1].allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw HTTPParseError.malformed()
        }
        let version = String(decoding: parts[2], as: UTF8.self)
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { throw HTTPParseError.malformed("Use HTTP/1.1.") }

        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() {
            // A leading space or tab is an obsolete folded line. The same check rejects a space before the colon.
            guard let colon = line.firstIndex(of: 0x3A), isToken(line[line.startIndex..<colon]) else { throw HTTPParseError.malformed() }
            var value = line[line.index(after: colon)...]
            while value.first == 0x20 || value.first == 0x09 { value = value.dropFirst() }
            while value.last == 0x20 || value.last == 0x09 { value = value.dropLast() }
            guard value.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }) else { throw HTTPParseError.malformed() }
            headers.append((String(decoding: line[line.startIndex..<colon], as: UTF8.self).lowercased(), String(decoding: value, as: UTF8.self)))
        }

        let target = String(decoding: parts[1], as: UTF8.self)
        var head = HTTPRequestHead(
            method: String(decoding: parts[0], as: UTF8.self), path: String(target.prefix { $0 != "?" }), headers: headers)
        let lengths = head.values("content-length")
        let codings = head.values("transfer-encoding")
        // Request smuggling lives in the disagreement between these two.
        guard lengths.count <= 1, lengths.isEmpty || codings.isEmpty else { throw HTTPParseError.malformed("Send one body length.") }
        if let length = lengths.first {
            guard !length.isEmpty, length.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { throw HTTPParseError.malformed() }
            guard length.utf8.count <= 15, let value = Int(length) else { throw HTTPParseError(status: 413, message: "The request is too large.") }
            head.contentLength = value
        }
        if !codings.isEmpty {
            guard codings.count == 1, codings[0].lowercased() == "chunked", version == "HTTP/1.1" else { throw HTTPParseError.malformed() }
            head.chunked = true
        }
        return head
    }

    private static func isToken(_ bytes: some Collection<UInt8>) -> Bool {
        let punctuation = Array("!#$%&'*+-.^_`|~".utf8)
        return !bytes.isEmpty
            && bytes.allSatisfy { byte in
                (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || punctuation.contains(byte)
            }
    }
}
