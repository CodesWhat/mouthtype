import Foundation
import Testing
@testable import MouthtypeMac

/// A fixed sequence, so a failing random case fails the same way every time.
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

private struct ParsedPart: Equatable {
    var part: MultipartPart
    var data = Data()
    var ended = false
}

private func parts(_ chunks: [Data], boundary: String = "XyZ") throws -> [ParsedPart] {
    var parser = MultipartParser(boundary: boundary)
    var found: [ParsedPart] = []
    for chunk in chunks {
        try parser.append(chunk) { event in
            switch event {
            case .begin(let part): found.append(ParsedPart(part: part))
            case .data(let data): found[found.count - 1].data.append(data)
            case .end: found[found.count - 1].ended = true
            }
        }
    }
    try parser.finish()
    return found
}

private func head(_ text: String) throws -> (head: HTTPRequestHead, rest: Data)? {
    var parser = HTTPHeadParser()
    return try parser.append(Data(text.utf8))
}

private func status(_ text: String) -> Int? {
    do {
        _ = try head(text)
        return nil
    } catch {
        return (error as? HTTPParseError)?.status
    }
}

@Suite(.timeLimit(.minutes(1))) struct LocalAPIParserTests {
    private let request =
        "POST /v1/audio/transcriptions?api-version=1 HTTP/1.1\r\nHost: 127.0.0.1:1234\r\nContent-Length: 4\r\nX-Spaced: \t a b \t\r\n\r\nbody"

    @Test func readsAHeadAndKeepsTheBodyBytesThatCameWithIt() throws {
        let parsed = try #require(try head(request))
        #expect(parsed.head.method == "POST")
        #expect(parsed.head.path == "/v1/audio/transcriptions")
        #expect(parsed.head.values("host") == ["127.0.0.1:1234"])
        #expect(parsed.head.values("x-spaced") == ["a b"])
        #expect(parsed.head.contentLength == 4)
        #expect(!parsed.head.chunked)
        #expect(parsed.rest == Data("body".utf8))
    }

    @Test func aHeadSplitAnywhereReadsTheSame() throws {
        let bytes = Data(request.utf8)
        let whole = try #require(try head(request))
        for cut in 0...bytes.count {
            var parser = HTTPHeadParser()
            var result = try parser.append(bytes.prefix(cut))
            var rest = result?.rest ?? Data()
            if result == nil {
                result = try parser.append(bytes.dropFirst(cut))
                rest = result?.rest ?? Data()
            } else {
                rest.append(bytes.dropFirst(cut))
            }
            #expect(result?.head == whole.head, "cut at \(cut)")
            #expect(rest == whole.rest, "cut at \(cut)")
        }
        var parser = HTTPHeadParser()
        var found: HTTPRequestHead?
        for byte in bytes where found == nil { found = try parser.append([byte])?.head }
        #expect(found == whole.head)
    }

    @Test func headersStopAtSixteenKilobytes() throws {
        let start = "GET / HTTP/1.1\r\nX: "
        let fits = start + String(repeating: "a", count: HTTPHeadParser.maximumBytes - start.utf8.count - 4) + "\r\n\r\n"
        #expect(try head(fits) != nil)
        #expect(try head(fits + String(repeating: "b", count: 100_000)) != nil, "The body doesn't count")
        #expect(status(start + "a" + fits.dropFirst(start.count)) == 413)
        #expect(status(start + String(repeating: "a", count: HTTPHeadParser.maximumBytes)) == 413)
    }

    @Test(arguments: [
        "\r\n\r\n", "GET /\r\n\r\n", "GET  / HTTP/1.1\r\n\r\n", "GET / HTTP/1.1 \r\n\r\n", "GET http://127.0.0.1/ HTTP/1.1\r\n\r\n",
        "OPTIONS * HTTP/1.1\r\n\r\n", "GET / HTTP/2.0\r\n\r\n", "G\"T / HTTP/1.1\r\n\r\n", "GET /a\u{1} HTTP/1.1\r\n\r\n", "\r\nGET / HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\n\n", "GET / HTTP/1.1\r\nA: b\nC: d\r\n\r\n", "GET / HTTP/1.1\r\nA: b\rC: d\r\n\r\n",
        // obs-fold and space before the colon
        "GET / HTTP/1.1\r\nA: b\r\n c\r\n\r\n", "GET / HTTP/1.1\r\nA: b\r\n\tc: d\r\n\r\n", "GET / HTTP/1.1\r\n A: b\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Length : 4\r\n\r\n", "GET / HTTP/1.1\r\nNoColon\r\n\r\n", "GET / HTTP/1.1\r\n: empty\r\n\r\n",
        "GET / HTTP/1.1\r\nA: b\0c\r\n\r\n",
    ])
    func refusesMalformedHeads(_ text: String) {
        #expect(status(text) == 400)
    }

    @Test(arguments: [
        "Content-Length: 4\r\nTransfer-Encoding: chunked", "Transfer-Encoding: chunked\r\nContent-Length: 4",
        "Content-Length: 4\r\nContent-Length: 4", "Content-Length: 4\r\ncontent-length: 5", "Content-Length: 4, 4", "Content-Length: +4",
        "Content-Length: -1", "Content-Length: 0x4", "Content-Length: ", "Content-Length: 4 4", "Transfer-Encoding: gzip, chunked",
        "Transfer-Encoding: chunked, identity", "Transfer-Encoding: identity", "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked",
        "Transfer-Encoding: xchunked",
    ])
    func refusesShapesThatSmuggle(_ headers: String) {
        #expect(status("POST / HTTP/1.1\r\n\(headers)\r\n\r\n") == 400)
    }

    @Test func refusesAChunkedOldRequestAndAnAbsurdLength() throws {
        #expect(status("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n") == 400)
        #expect(status("POST / HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n") == 413)
        #expect(try head("POST / HTTP/1.1\r\nTransfer-Encoding: Chunked\r\n\r\n")?.head.chunked == true)
    }

    private let form = Data(
        ("--XyZ\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n"
            + "--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"say \\\"hi\\\".wav\"\r\nContent-Type: audio/wav\r\n\r\n"
            + "abc\r\n--Xy\r\nmore\r\n--XyZ--\r\nepilogue").utf8)

    @Test func splitsAFormIntoItsPartsAndIgnoresTheEpilogue() throws {
        #expect(
            try parts([form]) == [
                ParsedPart(part: MultipartPart(name: "model"), data: Data("whisper-1".utf8), ended: true),
                ParsedPart(part: MultipartPart(name: "file", filename: "say \"hi\".wav"), data: Data("abc\r\n--Xy\r\nmore".utf8), ended: true),
            ])
    }

    private let binary: Data = {
        var body = Data("--XyZ\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n".utf8)
        body.append(Data("--XyZ\r\ncontent-disposition: form-data; name=file; filename=\"a;b.wav\"\r\n\r\n".utf8))
        // Near misses of the delimiter, which must stay part of the file.
        body.append(Data("\r\n--Xy\r\n-\r\r\n\r\n--\u{0}z".utf8))
        body.append(Data([0xFF, 0x00, 0x0D, 0x0A, 0x2D]))
        body.append(Data("\r\n--XyZ--\r\n".utf8))
        return body
    }()

    private var expected: [ParsedPart] {
        var file = Data("\r\n--Xy\r\n-\r\r\n\r\n--\u{0}z".utf8)
        file.append(Data([0xFF, 0x00, 0x0D, 0x0A, 0x2D]))
        return [
            ParsedPart(part: MultipartPart(name: "model"), data: Data("whisper-1".utf8), ended: true),
            ParsedPart(part: MultipartPart(name: "file", filename: "a;b.wav"), data: file, ended: true),
        ]
    }

    @Test func aBoundarySplitAcrossReadsIsStillFound() throws {
        #expect(try parts([binary]) == expected)
        for cut in 0...binary.count {
            #expect(try parts([binary.prefix(cut), binary.dropFirst(cut)]) == expected, "cut at \(cut)")
        }
        #expect(try parts(binary.map { Data([$0]) }) == expected)
    }

    @Test func aLargePartPassesThroughWithoutBeingHeld() throws {
        var parser = MultipartParser(boundary: "XyZ")
        var emitted = 0
        try parser.append(Data("--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n\r\n".utf8)) { _ in }
        for sent in 1...64 {
            try parser.append(Data(repeating: 0x41, count: 65_536)) { event in
                if case .data(let data) = event { emitted += data.count }
            }
            #expect(sent * 65_536 - emitted <= "\r\n--XyZ".utf8.count)
        }
    }

    @Test(arguments: [
        "", "--XyZ", "--XyZ\r\n", "--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nvalue",
        "--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nvalue\r\n--XyZ\r\n", "preamble\r\n--XyZ--", "--Other\r\n--Other--",
        "--XyZjunk", "--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nx\r\n--XyZx\r\n--XyZ--",
        // CR, LF or both inside a filename break the header line
        "--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a\r\nb.wav\"\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a\nb.wav\"\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a\rb.wav\"\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: form-data; name=\"a\"; name=\"b\"\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: attachment; name=\"a\"\r\n\r\nx\r\n--XyZ--", "--XyZ\r\nContent-Disposition: form-data\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Type: audio/wav\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\n folded\r\n\r\nx\r\n--XyZ--",
        "--XyZ\r\nContent-Disposition: form-data; name=\"a\r\n\r\nx\r\n--XyZ--",
    ])
    func refusesBrokenForms(_ body: String) {
        #expect(throws: MultipartParser.Failure.self) { _ = try parts([Data(body.utf8)]) }
    }

    private func filename(_ disposition: String) throws -> String? {
        try parts([Data("--XyZ\r\nContent-Disposition: form-data; name=\"file\"; \(disposition)\r\n\r\nx\r\n--XyZ--".utf8)]).first?.part.filename
    }

    @Test func readsAnEncodedFilenameWhenThereIsNoPlainOne() throws {
        #expect(try filename("filename*=UTF-8''take%20one.wav") == "take one.wav")
        #expect(try filename("filename*=utf-8'en'%e2%9c%93.m4a") == "\u{2713}.m4a")
        #expect(try filename("filename=\"plain.wav\"; filename*=UTF-8''other.mp3") == "plain.wav")
        #expect(try filename("filename*=nonsense; filename=plain.wav") == "plain.wav")
    }

    @Test(arguments: [
        "ISO-8859-1''a.wav", "UTF-8'a.wav", "UTF-8''a'b.wav", "a.wav", "UTF-8''a%2", "UTF-8''a%zz.wav", "UTF-8''%ff.wav",
        "UTF-8''a*b.wav", "UTF-8''a(1).wav", "UTF-8'e n'a.wav", "\"UTF-8''a.wav\"", "UTF-8''\u{e9}.wav",
    ])
    func refusesAMalformedEncodedFilename(_ value: String) {
        #expect(throws: MultipartParser.Failure.self) { _ = try filename("filename*=\(value)") }
    }

    @Test func refusesTooManyPartsAndOversizedPartHeaders() {
        let part = "--XyZ\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nx\r\n"
        let many = String(repeating: part, count: MultipartParser.maximumParts + 1) + "--XyZ--"
        #expect(throws: MultipartParser.Failure(message: "Too many form fields.")) { _ = try parts([Data(many.utf8)]) }
        let long = "--XyZ\r\nX: " + String(repeating: "a", count: MultipartParser.maximumHeaderBytes + 1)
        var parser = MultipartParser(boundary: "XyZ")
        #expect(throws: MultipartParser.Failure(message: "A form field's headers are too large.")) {
            try parser.append(Data(long.utf8)) { _ in }
        }
    }

    /// A blank line that has only partly arrived mustn't count, or the answer would depend on how the bytes were cut.
    @Test(arguments: [-2, -1, 0, 1])
    func limitsPartHeadersTheSameHoweverTheyArrive(_ over: Int) throws {
        let start = "Content-Disposition: form-data; name=\"a\"\r\nX: "
        let headers = start + String(repeating: "a", count: MultipartParser.maximumHeaderBytes + over - start.utf8.count)
        let body = Data("--XyZ\r\n\(headers)\r\n\r\nv\r\n--XyZ--".utf8)
        for chunks in [[body], body.map { Data([$0]) }] {
            if over > 0 {
                #expect(throws: MultipartParser.Failure(message: "A form field's headers are too large.")) { _ = try parts(chunks) }
            } else {
                #expect(try parts(chunks).map(\.part.name) == ["a"])
            }
        }
    }

    @Test func takesOnlyAProperBoundary() {
        #expect(MultipartParser.boundary(contentType: "multipart/form-data; boundary=abc123") == "abc123")
        #expect(MultipartParser.boundary(contentType: "Multipart/Form-Data; charset=utf-8; boundary=\"a b'()+_,-./:=?\"") == "a b'()+_,-./:=?")
        let refused = [
            "application/json", "multipart/mixed; boundary=a", "multipart/form-data", "multipart/form-data; boundary=",
            "multipart/form-data; boundary=\"a ", "multipart/form-data; boundary=\"a \"", "multipart/form-data; boundary=a; boundary=b",
            "multipart/form-data; boundary=\"é\"", "multipart/form-data; boundary=a@b",
            "multipart/form-data; boundary=" + String(repeating: "a", count: 71),
        ]
        for value in refused { #expect(MultipartParser.boundary(contentType: value) == nil, "\(value)") }
    }

    /// Damaged requests and forms, cut at random. Every one has to end in a value or a thrown error.
    @Test func randomDamageNeverCrashesOrHangs() {
        var random = SeededNumbers(state: 0x6D6F_7574_6874)
        let fragments = ["\r", "\n", "\r\n", "--", "XyZ", "\r\n--XyZ", "\"", "\\", ";", ":", "=", " ", "\t", "\0", "Content-Length: 9", "é"]
        var sources = [Data(request.utf8), binary, form]
        sources.append(Data("GET /v1/models HTTP/1.1\r\nHost: localhost:1\r\nAuthorization: Bearer a\r\n\r\n".utf8))
        for _ in 0..<3_000 {
            var bytes = [UInt8](sources.randomElement(using: &random) ?? Data())
            for _ in 0..<Int.random(in: 1...8, using: &random) {
                let at = Int.random(in: 0...bytes.count, using: &random)
                switch Int.random(in: 0..<4, using: &random) {
                case 0: bytes.insert(contentsOf: Array((fragments.randomElement(using: &random) ?? "").utf8), at: at)
                case 1: if at < bytes.count { bytes[at] = UInt8.random(in: 0...255, using: &random) }
                case 2: bytes.removeSubrange(at..<min(bytes.count, at + Int.random(in: 1...20, using: &random)))
                default: bytes.removeSubrange(at...)
                }
            }
            var head = HTTPHeadParser()
            var body = MultipartParser(boundary: "XyZ")
            var headFinished = false
            var bodyFailed = false
            var offset = 0
            var emitted = 0
            while offset < bytes.count {
                let end = min(bytes.count, offset + Int.random(in: 1...40, using: &random))
                let chunk = Data(bytes[offset..<end])
                offset = end
                if !headFinished {
                    do { headFinished = try head.append(chunk) != nil } catch { headFinished = true }
                }
                if !bodyFailed {
                    do {
                        try body.append(chunk) { event in
                            if case .data(let data) = event { emitted += data.count }
                        }
                    } catch {
                        bodyFailed = true
                    }
                }
            }
            if !bodyFailed { try? body.finish() }
            #expect(emitted <= bytes.count)
        }
    }
}
