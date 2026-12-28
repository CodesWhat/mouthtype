import Darwin
import Foundation
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

/// A client on a plain socket, so a test controls every byte sent and when the connection closes.
private final class Client: @unchecked Sendable {
    private var descriptor: Int32

    struct Refused: Error {}

    /// Whether the last `read` ran out of time, as opposed to the server closing or resetting the connection.
    private(set) var gaveUp = false

    /// An `abortive` client resets the connection when it closes, so opening thousands doesn't use up local ports.
    init(port: UInt16, address: String = "127.0.0.1", abortive: Bool = false) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // No call may hang a test.
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        if abortive {
            var reset = linger(l_onoff: 1, l_linger: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
        }
        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        target.sin_addr.s_addr = inet_addr(address)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            throw Refused()
        }
    }

    deinit { close() }

    /// For a server under a flood, where a busy Mac can take well over 10 s and still answer.
    func waitingLonger() -> Client {
        var limit = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        return self
    }

    func close() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
    }

    /// False once the server stops taking bytes.
    @discardableResult
    func send(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    var hasSomethingToRead: Bool {
        var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&waiting, 1, 0) > 0
    }

    /// Reads until `marker` has arrived, or to the end when there is none.
    func read(until marker: String? = nil) async -> Data {
        let descriptor = descriptor
        let (received, timedOut): (Data, Bool) = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var received = Data()
                var chunk = [UInt8](repeating: 0, count: 65_536)
                var timedOut = false
                while marker.map({ received.range(of: Data($0.utf8)) == nil }) ?? true {
                    let count = recv(descriptor, &chunk, chunk.count, 0)
                    timedOut = count < 0 && errno == EAGAIN
                    guard count > 0 else { break }
                    received.append(contentsOf: chunk[0..<count])
                }
                continuation.resume(returning: (received, timedOut))
            }
        }
        gaveUp = timedOut
        return received
    }

    func reply() async throws -> Reply {
        try Reply(await read())
    }
}

private struct Reply {
    var status: Int
    var headers: String
    var body: Data

    var text: String { String(decoding: body, as: UTF8.self) }
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
    var error: [String: Any] { json["error"] as? [String: Any] ?? [:] }

    init(_ data: Data) throws {
        let end = try #require(data.range(of: Data("\r\n\r\n".utf8)), "No response: \(String(decoding: data, as: UTF8.self))")
        headers = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        status = try #require(Int(headers.dropFirst("HTTP/1.1 ".count).prefix(3)))
        body = Data(data[end.upperBound...])
    }
}

/// One transcription waiting for the test to release it.
private struct Hold: Sendable {
    let release: AsyncStream<Void>.Continuation
    /// Yields once when the work ends: true if it saw cancellation.
    let stopped: AsyncStream<Bool>

    func finish() { release.yield() }
    func wasCancelled() async -> Bool? { await next(stopped) }
}

private func next<Element: Sendable>(_ stream: AsyncStream<Element>) async -> Element? {
    for await element in stream { return element }
    return nil
}

/// Stands in for the model. It reads the stored file, and waits when a test asks it to.
private final class Fake: @unchecked Sendable {
    struct Seen {
        var file: URL
        var bytes: Data
        var fileMode: Int
        var folderMode: Int
        var language: DictationLanguage?
    }

    private let lock = NSLock()
    private var _enabled = true
    private var _holding = false
    private var _seen: [Seen] = []
    private var _failure: (any Error)?
    let started: AsyncStream<Hold>
    private let start: AsyncStream<Hold>.Continuation

    init() {
        (started, start) = AsyncStream.makeStream(of: Hold.self)
    }

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }
    var holding: Bool {
        get { lock.withLock { _holding } }
        set { lock.withLock { _holding = newValue } }
    }
    var failure: (any Error)? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }
    var seen: [Seen] { lock.withLock { _seen } }

    private static func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int) ?? -1
    }

    func transcribe(_ file: URL, _ language: DictationLanguage?) async throws -> LocalAPITranscript {
        let entry = Seen(
            file: file, bytes: (try? Data(contentsOf: file)) ?? Data(), fileMode: Self.mode(file),
            folderMode: Self.mode(file.deletingLastPathComponent()), language: language)
        lock.withLock { _seen.append(entry) }
        if holding {
            let (gate, release) = AsyncStream.makeStream(of: Void.self)
            let (stopped, stop) = AsyncStream.makeStream(of: Bool.self)
            start.yield(Hold(release: release, stopped: stopped))
            let released = await next(gate) != nil
            stop.yield(Task.isCancelled)
            if !released { throw CancellationError() }
        }
        if let failure { throw failure }
        let words = [WordTiming(word: "Hello", start: 0.25, end: 0.5, confidence: 1), WordTiming(word: "there.", start: 0.5, end: 0.75, confidence: 1)]
        let transcription = Transcription(text: "Hello there.", words: words, processingSeconds: 0, engineID: "fake")
        return LocalAPITranscript(
            result: AudioFileTranscript(transcription: transcription, durationSeconds: 1.5), language: language.map { .explicit($0) } ?? .english)
    }
}

private let key = "test-key-aaaaaaaaaa"

private struct Running {
    let server: LocalAPIServer
    let port: UInt16
    let folder: URL
    let fake: Fake

    var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    /// Changes whenever a file is made or removed in the folder, so an unchanged value means none ever was.
    var folderChanged: Int {
        var info = stat()
        stat(folder.path, &info)
        return info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec
    }

    func client() throws -> Client { try Client(port: port) }

    func head(
        _ method: String = "POST", _ path: String = "/v1/audio/transcriptions", host: String? = nil, authorization: String? = "Bearer \(key)",
        extra: [String] = [], length: Int
    ) -> Data {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host ?? "127.0.0.1:\(port)")"]
        if let authorization { lines.append("Authorization: \(authorization)") }
        lines += ["Content-Type: multipart/form-data; boundary=XyZ", "Content-Length: \(length)"] + extra
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    func post(_ body: Data) throws -> Client {
        let client = try client()
        client.send(head(length: body.count) + body)
        return client
    }
}

private func form(
    _ fields: [(String, String)] = [("model", "whisper-1")], file: Data? = Data("synthetic audio".utf8), filename: String = "take.wav",
    closed: Bool = true
) -> Data {
    var body = Data()
    for (name, value) in fields {
        body.append(Data("--XyZ\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    if let file {
        body.append(Data("--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(file)
        body.append(Data("\r\n".utf8))
    }
    if closed { body.append(Data("--XyZ--\r\n".utf8)) }
    return body
}

/// What a web page or a stray program might leave open against the server.
private enum Nuisance: CaseIterable {
    case idle, trickling, wrongKey

    func bytes(port: UInt16) -> Data {
        switch self {
        case .idle: Data()
        case .trickling: Data("POST /v1/aud".utf8)
        case .wrongKey:
            Data(
                "POST /v1/audio/transcriptions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer nope\r\nContent-Length: 1000000\r\n\r\nabc"
                    .utf8)
        }
    }
}

/// Opens new connections until stopped, keeping the newest `holding` of them open.
private final class Flood: @unchecked Sendable {
    private let lock = NSLock()
    private var _opened = 0
    private var _stopped = false
    private let done = DispatchSemaphore(value: 0)

    var opened: Int { lock.withLock { _opened } }
    private var stopped: Bool { lock.withLock { _stopped } }

    init(port: UInt16, kinds: [Nuisance], holding: Int) {
        Thread.detachNewThread { [self] in
            var held: [Client] = []
            var count = 0
            var next = ContinuousClock.now
            while !stopped {
                if let client = try? Client(port: port, abortive: true) {
                    let bytes = kinds[count % kinds.count].bytes(port: port)
                    if !bytes.isEmpty { client.send(bytes) }
                    held.append(client)
                    count += 1
                    lock.withLock { _opened = count }
                }
                if held.count > holding { held.removeFirst().close() }
                // Under a thousand a second, so a debug server sharing a busy machine with the flood still keeps up. A sleep
                // can run several times too long there, so the next few come without one, up to 20 ms' worth.
                let now = ContinuousClock.now
                next = max(next + .milliseconds(1), now - .milliseconds(20))
                if next > now { usleep(1_000) }
            }
            held.forEach { $0.close() }
            done.signal()
        }
    }

    func stop() {
        lock.withLock { _stopped = true }
        done.wait()
    }
}

/// Polls until `condition` holds, so a test waits for what it can observe instead of sleeping.
private func eventually(
    within limit: Duration = .seconds(10), _ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation
) async {
    let end = ContinuousClock.now + limit
    while !(await condition()) {
        guard ContinuousClock.now < end else {
            Issue.record("The condition never held", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite(.timeLimit(.minutes(2))) final class LocalAPIServerTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-api-tests-\(UUID().uuidString)", isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func withServer(
        limits: LocalAPIServer.Limits = LocalAPIServer.Limits(), maximumFileBytes: Int = AudioFileLimits.standard.maximumSourceBytes,
        connectionTarget: DispatchQueue? = nil, _ body: (Running) async throws -> Void
    ) async throws {
        let fake = Fake()
        let folder = try LocalAPIFolder(in: directory)
        let router = LocalAPIRouter(key: key, enabled: { fake.enabled }, model: { "parakeet-tdt-v3" }, maximumFileBytes: maximumFileBytes)
        let server = LocalAPIServer(router: router, folder: folder.url, limits: limits, connectionTarget: connectionTarget) {
            try await fake.transcribe($0, $1)
        }
        let port = try await server.start(port: 0)
        let running = Running(server: server, port: port, folder: folder.url, fake: fake)
        do {
            try await body(running)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test(arguments: [
        ("json", "application/json", #"{"text":"Hello there."}"#),
        ("text", "text/plain; charset=utf-8", "Hello there.\n"),
        ("srt", "text/plain; charset=utf-8", "1\n00:00:00,250 --> 00:00:00,750\nHello there.\n"),
        ("vtt", "text/plain; charset=utf-8", "WEBVTT\n\n00:00:00.250 --> 00:00:00.750\nHello there.\n"),
    ])
    func answersInTheFormatAsked(_ format: String, _ type: String, _ expected: String) async throws {
        try await withServer { running in
            let reply = try await running.post(form([("model", "whisper-1"), ("response_format", format)])).reply()
            #expect(reply.status == 200)
            #expect(reply.headers.contains("Content-Type: \(type)\r\n"))
            #expect(reply.headers.contains("Connection: close"))
            #expect(!reply.headers.lowercased().contains("access-control"))
            #expect(reply.text == expected)
        }
    }

    @Test(arguments: [false, true])
    func answersVerboseJSONWithWordsOnlyWhenAsked(words: Bool) async throws {
        try await withServer { running in
            var fields = [("model", "whisper-1"), ("response_format", "verbose_json"), ("language", "de"), ("prompt", "ignored"), ("temperature", "0.5")]
            fields.append(("timestamp_granularities[]", words ? "word" : "segment"))
            let reply = try await running.post(form(fields)).reply()
            #expect(reply.status == 200)
            let json = reply.json
            #expect(json["task"] as? String == "transcribe")
            #expect(json["language"] as? String == "german")
            #expect(json["duration"] as? Double == 1.5)
            #expect(json["text"] as? String == "Hello there.")
            let segments = try #require(json["segments"] as? [[String: Any]])
            #expect(segments.count == 1)
            #expect(segments.first?["id"] as? Int == 0)
            #expect(segments.first?["start"] as? Double == 0.25)
            #expect(segments.first?["end"] as? Double == 0.75)
            #expect(segments.first?["text"] as? String == "Hello there.")
            #expect((json["words"] as? [[String: Any]])?.compactMap { $0["word"] as? String } == (words ? ["Hello", "there."] : nil))
            #expect(running.fake.seen.first?.language == .german)
        }
    }

    @Test func listsTheModel() async throws {
        try await withServer { running in
            let client = try running.client()
            client.send(Data("GET /v1/models HTTP/1.1\r\nHost: localhost:\(running.port)\r\nAuthorization: Bearer \(key)\r\n\r\n".utf8))
            let reply = try await client.reply()
            #expect(reply.status == 200)
            #expect((reply.json["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == ["parakeet-tdt-v3"])
        }
    }

    @Test func storesTheUploadPrivatelyUnderItsOwnNameAndRemovesIt() async throws {
        try await withServer { running in
            var audio = Data((0..<1_500_000).map { _ in UInt8.random(in: 0...255) })
            audio.append(Data("\r\n--XyZ-not-quite\r\n".utf8).dropLast(2))
            audio.replaceSubrange(audio.count - 17..<audio.count, with: Data("\r\n--Xy end of it.".utf8))
            let before = running.folderChanged
            let reply = try await running.post(form(file: audio, filename: "../../My Secret Plans.M4A")).reply()
            #expect(reply.status == 200)
            let seen = try #require(running.fake.seen.first)
            #expect(seen.bytes == audio)
            #expect(seen.fileMode == 0o600)
            #expect(seen.folderMode == 0o700)
            #expect(seen.file.deletingLastPathComponent().standardizedFileURL.path == running.folder.standardizedFileURL.path)
            #expect(seen.file.pathExtension == "m4a")
            #expect(UUID(uuidString: seen.file.deletingPathExtension().lastPathComponent) != nil)
            #expect(seen.language == nil)
            #expect(running.files.isEmpty)
            // The check the refusal tests rely on does notice a file coming and going.
            #expect(running.folderChanged != before)
        }
    }

    enum Intruder: CaseIterable {
        case noKey, wrongKey, webPage, foreignHost, preflight, automationOff

        var status: Int {
            switch self {
            case .noKey, .wrongKey: 401
            default: 403
            }
        }
    }

    private func head(_ intruder: Intruder, _ running: Running, length: Int) -> Data {
        let expect = ["Expect: 100-continue"]
        switch intruder {
        case .noKey: return running.head(authorization: nil, extra: expect, length: length)
        case .wrongKey: return running.head(authorization: "Bearer test-key-0000000000", extra: expect, length: length)
        case .webPage: return running.head(extra: expect + ["Origin: https://evil.example"], length: length)
        case .foreignHost: return running.head(host: "evil.example:\(running.port)", extra: expect, length: length)
        case .preflight:
            return running.head(
                "OPTIONS", authorization: nil, extra: ["Origin: https://evil.example", "Access-Control-Request-Method: POST"], length: length)
        case .automationOff:
            running.fake.enabled = false
            return running.head(extra: expect, length: length)
        }
    }

    /// The client announces a body and sends none of it, so an answer can only have come from the headers.
    @Test(arguments: Intruder.allCases)
    func refusesFromTheHeadersBeforeAnyBodyArrives(_ intruder: Intruder) async throws {
        try await withServer { running in
            let before = running.folderChanged
            let client = try running.client()
            client.send(head(intruder, running, length: 1_000_000))
            let raw = await client.read()
            #expect(!String(decoding: raw, as: UTF8.self).contains("100 Continue"))
            let reply = try Reply(raw)
            #expect(reply.status == intruder.status)
            #expect(!reply.headers.lowercased().contains("access-control"))
            #expect(running.folderChanged == before)
            #expect(running.fake.seen.isEmpty)
        }
    }

    @Test(arguments: Intruder.allCases)
    func storesNothingWhenARefusedRequestSendsItsBodyAnyway(_ intruder: Intruder) async throws {
        try await withServer { running in
            let before = running.folderChanged
            let body = form(file: Data(repeating: 7, count: 200_000))
            let client = try running.client()
            client.send(head(intruder, running, length: body.count) + body)
            #expect(try await client.reply().status == intruder.status)
            client.close()
            await eventually { await running.server.openConnections == 0 }
            #expect(running.folderChanged == before)
            #expect(running.fake.seen.isEmpty)
        }
    }

    @Test func tellsAnAcceptedClientToContinue() async throws {
        try await withServer { running in
            let body = form()
            let client = try running.client()
            client.send(running.head(extra: ["Expect: 100-continue"], length: body.count))
            let interim = await client.read(until: "\r\n\r\n")
            #expect(String(decoding: interim, as: UTF8.self) == "HTTP/1.1 100 Continue\r\n\r\n")
            client.send(body)
            #expect(try await client.reply().status == 200)
        }
    }

    @Test func refusesWhatIsTooLarge() async throws {
        try await withServer(maximumFileBytes: 1_000) { running in
            let before = running.folderChanged
            let announced = try running.client()
            announced.send(running.head(length: 1_001 + LocalAPIRouter.maximumOverheadBytes))
            #expect(try await announced.reply().status == 413)
            #expect(running.folderChanged == before)

            let reply = try await running.post(form(file: Data(repeating: 1, count: 1_001))).reply()
            #expect(reply.status == 413)
            #expect(running.files.isEmpty)
            #expect(running.fake.seen.isEmpty)

            #expect(try await running.post(form(file: Data(repeating: 1, count: 1_000))).reply().status == 200)

            let headers = try running.client()
            headers.send(Data(("GET /v1/models HTTP/1.1\r\nX: " + String(repeating: "a", count: HTTPHeadParser.maximumBytes)).utf8))
            #expect(try await headers.reply().status == 413)
        }
    }

    @Test(arguments: [
        ("take.txt", "file"), ("take", "file"), ("take.wav.sh", "file"), ("take.wav/../../x", "file"),
    ])
    func refusesAFileTypeItCannotReadWithoutStoringIt(_ filename: String, _ param: String) async throws {
        try await withServer { running in
            let before = running.folderChanged
            let reply = try await running.post(form(filename: filename)).reply()
            #expect(reply.status == 400)
            #expect(reply.error["param"] as? String == param)
            #expect(!reply.text.contains("take"))
            #expect(running.folderChanged == before)
            #expect(running.fake.seen.isEmpty)
        }
    }

    @Test func refusesBrokenFormsAndLeavesNothing() async throws {
        let two = form(closed: false) + form([], filename: "other.wav")
        let split = form(filename: "a\r\nb.wav")
        let cases: [(String, Data)] = [
            ("no closing boundary", form(closed: false)),
            ("CRLF in the filename", split),
            ("two files", two),
            ("no file", form(file: nil)),
            ("no model", form([])),
            ("streaming", form([("model", "m"), ("stream", "true")])),
            ("model twice", form([("model", "m"), ("model", "n")])),
            ("a long field", form([("model", String(repeating: "m", count: LocalAPIUpload.maximumFieldBytes + 1))])),
            ("not a form", Data("hello".utf8)),
        ]
        try await withServer { running in
            for (name, body) in cases {
                let reply = try await running.post(body).reply()
                #expect(reply.status == 400, "\(name)")
                #expect(reply.error["message"] as? String != nil, "\(name)")
                #expect(running.files.isEmpty, "\(name)")
            }
            #expect(running.fake.seen.isEmpty)
        }
    }

    @Test func refusesChunkedUploadsAndMalformedRequests() async throws {
        try await withServer { running in
            let chunked = try running.client()
            chunked.send(
                Data(
                    ("POST /v1/audio/transcriptions HTTP/1.1\r\nHost: 127.0.0.1:\(running.port)\r\nAuthorization: Bearer \(key)\r\n"
                        + "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n").utf8))
            #expect(try await chunked.reply().status == 411)
            let smuggled = try running.client()
            smuggled.send(running.head(extra: ["Transfer-Encoding: chunked"], length: 5))
            #expect(try await smuggled.reply().status == 400)
        }
    }

    private var quick: LocalAPIServer.Limits {
        var limits = LocalAPIServer.Limits()
        limits.head = .milliseconds(300)
        limits.idle = .milliseconds(300)
        limits.linger = .milliseconds(200)
        return limits
    }

    @Test(arguments: ["", "POST /v1/aud"])
    func dropsAClientThatNeverFinishesItsHeaders(_ start: String) async throws {
        try await withServer(limits: quick) { running in
            let client = try running.client()
            client.send(Data(start.utf8))
            #expect(try await client.reply().status == 408)
        }
    }

    @Test func givesHeadersOneDeadlineHoweverTheyTrickle() async throws {
        try await withServer(limits: quick) { running in
            let client = try running.client()
            client.send(Data("GET /v1/models HTTP/1.1\r\nX: ".utf8))
            // Each byte is progress, well inside the limit. The head as a whole still runs out of time.
            var sent = 0
            while !client.hasSomethingToRead, sent < 200 {
                client.send(Data("a".utf8))
                sent += 1
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(sent < 200)
            #expect(try await client.reply().status == 408)
        }
    }

    @Test func dropsAStalledUploadAndRemovesIt() async throws {
        try await withServer(limits: quick) { running in
            let body = form(file: Data(repeating: 1, count: 10_000))
            let client = try running.client()
            client.send(running.head(length: body.count) + body.prefix(5_000))
            #expect(try await client.reply().status == 408)
            #expect(running.files.isEmpty)
            #expect(running.fake.seen.isEmpty)
        }
    }

    @Test func answersARefusedUploadAtOnceAndStillTakesTheRestOfIt() async throws {
        try await withServer { running in
            let body = form(file: Data(repeating: 1, count: 100_000), filename: "take.txt")
            let client = try running.client()
            client.send(running.head(length: body.count) + body.prefix(1_000))
            // The answer arrives while most of the upload is still unsent.
            let reply = try await client.reply()
            #expect(reply.status == 400)
            #expect(await running.server.openConnections == 1)
            #expect(client.send(body.dropFirst(1_000)))
            client.close()
            await eventually { await running.server.openConnections == 0 }
        }
    }

    @Test func aSlowUploadThatKeepsMovingIsNotCutOff() async throws {
        var limits = LocalAPIServer.Limits()
        limits.idle = .milliseconds(1_200)
        try await withServer(limits: limits) { running in
            let body = form(file: Data(repeating: 1, count: 10_000))
            let client = try running.client()
            client.send(running.head(length: body.count))
            // Five pieces, each gap inside the limit and all of them together past it.
            for piece in 0..<5 {
                try await Task.sleep(for: .milliseconds(300))
                client.send(body[(piece * body.count / 5)..<((piece + 1) * body.count / 5)])
            }
            #expect(try await client.reply().status == 200)
        }
    }

    @Test func aClientThatLeavesMidUploadTakesItsFileWithIt() async throws {
        try await withServer { running in
            let body = form(file: Data(repeating: 1, count: 100_000))
            let client = try running.client()
            client.send(running.head(length: body.count) + body.prefix(50_000))
            await eventually { running.files.count == 1 }
            client.close()
            await eventually { await running.server.openConnections == 0 }
            #expect(running.files.isEmpty)
            #expect(running.fake.seen.isEmpty)
        }
    }

    @Test func aClientThatLeavesMidJobCancelsItAndTheNextOneRuns() async throws {
        try await withServer { running in
            running.fake.holding = true
            let client = try running.post(form())
            let held = try #require(await next(running.fake.started))
            client.close()
            #expect(await held.wasCancelled() == true)
            await eventually { await running.server.openConnections == 0 }
            #expect(running.files.isEmpty)
            running.fake.holding = false
            #expect(try await running.post(form()).reply().status == 200)
        }
    }

    @Test func transcribesOneAtATimeInArrivalOrderAndSkipsAClientThatLeft() async throws {
        try await withServer { running in
            running.fake.holding = true
            let first = try running.post(form(file: Data("first".utf8)))
            let firstHeld = try #require(await next(running.fake.started))
            let leaving = try running.post(form(file: Data("leaving".utf8)))
            await eventually { running.files.count == 2 }
            let third = try running.post(form(file: Data("third".utf8)))
            await eventually { running.files.count == 3 }
            #expect(running.fake.seen.count == 1)
            leaving.close()
            // It leaves the list and its file goes while the job ahead of it is still running.
            await eventually { running.files.count == 2 }
            #expect(running.fake.seen.count == 1)
            firstHeld.finish()
            #expect(try await first.reply().status == 200)
            let thirdHeld = try #require(await next(running.fake.started))
            #expect(running.fake.seen.map { String(decoding: $0.bytes, as: UTF8.self) } == ["first", "third"])
            thirdHeld.finish()
            #expect(try await third.reply().status == 200)
            #expect(running.files.isEmpty)
        }
    }

    @Test func turningAutomationOffMidwayWithholdsEveryResult() async throws {
        try await withServer { running in
            running.fake.holding = true
            let body = form()
            let uploading = try running.client()
            uploading.send(running.head(length: body.count) + body.prefix(body.count - 5))
            await eventually { running.files.count == 1 }
            let working = try running.post(body)
            let held = try #require(await next(running.fake.started))
            let waiting = try running.post(body)
            await eventually { running.files.count == 3 }
            running.fake.enabled = false
            uploading.send(body.suffix(5))
            held.finish()
            for client in [working, waiting, uploading] {
                let reply = try await client.reply()
                #expect(reply.status == 403)
                #expect(reply.error["code"] as? String == "automation_off")
                #expect(!reply.text.contains("Hello"))
            }
            #expect(running.fake.seen.count == 1)
            #expect(running.files.isEmpty)
        }
    }

    private struct NamesAFile: LocalizedError {
        var errorDescription: String? { "Could not open /Users/someone/secret.wav" }
    }

    @Test func passesOnNothingFromAFailureButItsOwnMessages() async throws {
        try await withServer { running in
            running.fake.failure = AudioFileError.invalidAudio
            let unreadable = try await running.post(form()).reply()
            #expect(unreadable.status == 400)
            #expect(unreadable.error["message"] as? String == AudioFileError.invalidAudio.localizedDescription)
            running.fake.failure = NamesAFile()
            let failed = try await running.post(form()).reply()
            #expect(failed.status == 500)
            #expect(failed.error["message"] as? String == "Transcription failed.")
            #expect(failed.error["type"] as? String == "server_error")
            #expect(!failed.text.contains("secret"))
            #expect(running.files.isEmpty)
        }
    }

    @Test(.serialized, arguments: [[Nuisance.idle], Nuisance.allCases])
    fileprivate func theKeyHolderGetsInWhileOtherSocketsKeepArriving(_ kinds: [Nuisance]) async throws {
        // Both ends of more connections than there are places, which is more files than a command gets unasked.
        #expect(LocalAPIOpenFiles.raise(to: 8_192) >= 8_192)
        try await withServer { running in
            let places = LocalAPIServer.Limits().strangers
            // More than the places for strangers, and the oldest replaced as long as the flood runs.
            let flood = Flood(port: running.port, kinds: kinds, holding: places + 100)
            defer { flood.stop() }
            await eventually(within: .seconds(40)) { flood.opened > places + 200 }
            let before = flood.opened
            // A Mac stalled past `silence` can leave a real client's bytes unread, so it passes for a socket that sent nothing
            // and is dropped before any answer. A client would try again, and so does this, a few times over the whole test
            // case: a server that keeps the key holder out still fails. A wait that runs out is a slow Mac, not a drop.
            var unanswered = 0
            func retry() throws {
                unanswered += 1
                try #require(unanswered <= 3, "\(unanswered) connections got no bytes back")
            }
            func status(_ send: () throws -> Client) async throws -> Int {
                while true {
                    let client = try send().waitingLonger()
                    let data = await client.read()
                    if data.isEmpty {
                        try #require(!client.gaveUp, "No answer and no close in 60 s")
                        try retry()
                        continue
                    }
                    // Any bytes are the answer, and it has to be whole.
                    let reply = try Reply(data)
                    #expect(reply.headers.contains("Content-Length: \(reply.body.count)\r\n"))
                    return reply.status
                }
            }
            // An upload can only be lost before the server admits it, so this returns one that it has.
            func admitted(_ start: Data) async throws -> Client {
                await eventually(within: .seconds(60)) { await running.server.admittedConnections == 0 }
                while true {
                    let client = try running.client().waitingLonger()
                    client.send(start)
                    await eventually(within: .seconds(60)) { await running.server.admittedConnections == 1 || client.hasSomethingToRead }
                    if !client.hasSomethingToRead { return client }
                    let early = await client.read()
                    try #require(early.isEmpty, "Answered part way through: \(String(decoding: early, as: UTF8.self))")
                    try retry()
                }
            }
            for _ in 0..<20 {
                let posted = try await status { try running.post(form()) }
                #expect(posted == 200)
                let listed = try await status { try listing(port: running.port, key: key) }
                #expect(listed == 200)
            }
            // And while its own upload is part way, long enough for every place for a stranger to turn over.
            let body = form(file: Data(repeating: 1, count: 10_000))
            let slow = try await admitted(running.head(length: body.count) + body.prefix(5_000))
            let during = flood.opened
            await eventually(within: .seconds(40)) { flood.opened > during + places + 100 }
            slow.send(body.dropFirst(5_000))
            #expect(try await slow.reply().status == 200)
            #expect(flood.opened > before)
            // Dropped ones are forgotten at once, however fast they come.
            #expect(await running.server.openConnections <= places + LocalAPIServer.Limits().connections)
        }
    }

    /// The default places let a client be slow with its headers while a great many connections arrive after it.
    @Test func aLateSenderOutlastsAThousandNewerConnections() async throws {
        #expect(LocalAPIOpenFiles.raise(to: 8_192) >= 8_192)
        try await withServer { running in
            let late = try running.client()
            await eventually { await running.server.openConnections == 1 }
            var newer: [Client] = []
            for count in 1...1_000 {
                newer.append(try Client(port: running.port, abortive: true))
                // The listener's backlog is short, so let the server take each few before sending more.
                if count % 50 == 0 { await eventually { await running.server.openConnections >= min(count + 1, running.server.limits.strangers) } }
            }
            let body = form()
            late.send(running.head(length: body.count) + body)
            #expect(try await late.reply().status == 200)
        }
    }

    @Test(arguments: [
        (10_000, 1_024), (1_296, 1_024), (1_295, 1_023), (400, 128), (300, 64), (256, 64), (100, 50),
    ])
    func sizesThePlacesForStrangersToTheFilesItMayOpen(_ openFiles: Int, _ strangers: Int) {
        #expect(LocalAPIOpenFiles.needed(strangers: 1_024, connections: 8) == 1_296)
        #expect(LocalAPIOpenFiles.strangers(openFiles: openFiles, wanted: 1_024, connections: 8) == strangers)
        // Asking for fewer than 64 gets what was asked.
        #expect(LocalAPIOpenFiles.strangers(openFiles: openFiles, wanted: 3, connections: 8) == 3)
    }

    /// The soft limit afterwards, when the system accepts no more than `most`, and every value it was asked for.
    private func raised(from soft: rlim_t, hard: rlim_t, most: rlim_t, needed: Int) -> (limit: Int, asked: [rlim_t]) {
        var asked: [rlim_t] = []
        let limit = LocalAPIOpenFiles.raise(
            to: needed, read: { rlimit(rlim_cur: soft, rlim_max: hard) },
            write: {
                asked.append($0.rlim_cur)
                #expect($0.rlim_max == hard)
                return $0.rlim_cur <= most
            })
        return (limit, asked)
    }

    @Test func raisesTheLimitOnlyAsFarAsNeededAndNeverLowersIt() {
        let unlimited = rlim_t(Int64.max)
        #expect(raised(from: 256, hard: unlimited, most: unlimited, needed: 1_296) == (1_296, [1_296]))
        #expect(raised(from: 4_000, hard: unlimited, most: unlimited, needed: 1_296) == (4_000, []))
        #expect(raised(from: 256, hard: 600, most: unlimited, needed: 1_296) == (600, [600]))
        // Refused under the hard limit, as macOS can be: it settles for less, and for what it had if need be.
        #expect(raised(from: 256, hard: unlimited, most: 1_000, needed: 1_296) == (776, [1_296, 776]))
        let refused = raised(from: 256, hard: unlimited, most: 0, needed: 1_296)
        #expect(refused.limit == 256 && refused.asked.allSatisfy { $0 > 256 } && refused.asked.count < 20)
        #expect(LocalAPIOpenFiles.raise(to: 1_296, read: { nil }, write: { _ in true }) == 256)
    }

    @Test func serveAsksForTheFilesItNeedsAndSizesToWhatItGets() async {
        var asked: [Int] = []
        let (stop, stopped) = AsyncStream.makeStream(of: Void.self)
        var strangers = 0
        _ = await LocalAPICommand.serve(
            port: 0, environment: [:], stop: stop, folderParent: directory, enabled: { true }, model: { "m" },
            transcribe: { _, _ in throw CancellationError() },
            openFiles: {
                asked.append($0)
                return 500
            },
            listening: { server, _ in
                strangers = server.limits.strangers
                stopped.yield()
            }, report: { _ in })
        #expect(asked == [1_296])
        #expect(strangers == 228)
    }

    @Test func keepsTheDropOrderNoLongerThanWhatIsOpen() async throws {
        try await withServer { running in
            for _ in 0..<40 {
                var batch: [Client] = try (0..<20).map { _ in try Client(port: running.port, abortive: true) }
                await eventually { await running.server.openConnections == 20 }
                batch.removeAll()
                await eventually { await running.server.openConnections == 0 }
            }
            // 800 came and went. Without sweeping, both orders would still hold all of them.
            #expect(await running.server.queuedNumbers < 600)
        }
    }

    @Test func countsEightOnlyForRequestsThatShowedTheKey() async throws {
        try await withServer { running in
            let silent = try (0..<20).map { _ in try running.client() }
            let body = form()
            var uploads = try (0..<8).map { _ in
                let client = try running.client()
                client.send(running.head(length: body.count) + body.prefix(5))
                return client
            }
            await eventually { await running.server.admittedConnections == 8 }
            let ninth = try await running.post(body).reply()
            #expect(ninth.status == 503)
            #expect(try await models(port: running.port, key: key) == 503)
            uploads.removeLast().close()
            await eventually { await running.server.admittedConnections == 7 }
            #expect(try await running.post(body).reply().status == 200)
            #expect(silent.count == 20)
        }
    }

    @Test func aFullSetOfStrangersDropsTheOneThatSaidNothing() async throws {
        var limits = LocalAPIServer.Limits()
        limits.strangers = 3
        limits.silence = .zero
        try await withServer(limits: limits) { running in
            let trickling = try running.client()
            trickling.send(Data("POST /v1/aud".utf8))
            await eventually { await running.server.heardConnections == 1 }
            let first = try running.client()
            await eventually { await running.server.openConnections == 2 }
            let second = try running.client()
            await eventually { await running.server.openConnections == 3 }
            let newest = try running.client()
            #expect(await first.read().isEmpty)
            #expect(!trickling.hasSomethingToRead)
            #expect(!second.hasSomethingToRead)
            #expect(!newest.hasSomethingToRead)
        }
    }

    @Test func aFullSetOfStrangersDropsAnAnsweredOneBeforeAnyOther() async throws {
        var limits = LocalAPIServer.Limits()
        limits.strangers = 3
        limits.silence = .zero
        limits.linger = .seconds(20)
        try await withServer(limits: limits) { running in
            let first = try running.client()
            await eventually { await running.server.openConnections == 1 }
            let answered = try running.client()
            answered.send(running.head(authorization: "Bearer nope", length: 10))
            #expect(!(await answered.read(until: "invalid_api_key")).isEmpty)
            let second = try running.client()
            await eventually { await running.server.openConnections == 3 }
            #expect(await running.server.heardConnections == 1)
            let newest = try running.client()
            await eventually { await running.server.heardConnections == 0 }
            #expect(!first.hasSomethingToRead)
            #expect(!second.hasSomethingToRead)
            #expect(!newest.hasSomethingToRead)
        }
    }

    /// A busy Mac can accept a connection and not get round to reading it for longer than `silence`.
    @Test func aClientNotReadYetIsNotTakenForASilentOne() async throws {
        let busy = DispatchQueue(label: "local-api-tests.busy")
        var limits = LocalAPIServer.Limits()
        limits.strangers = 2
        limits.silence = .milliseconds(50)
        try await withServer(limits: limits, connectionTarget: busy) { running in
            let trickling = try running.client()
            trickling.send(Data("POST /v1/aud".utf8))
            await eventually { await running.server.heardConnections == 1 }
            busy.suspend()
            // Its request is sent at once, and waits unread.
            let client = try running.post(form())
            await eventually { await running.server.arrivedConnections == 2 }
            try await Task.sleep(for: limits.silence * 2)
            let newest = try running.client()
            await eventually { await running.server.arrivedConnections == 3 }
            busy.resume()
            #expect(try await client.reply().status == 200)
            newest.close()
        }
    }

    @Test func aRefusedStrangerThatKeepsSendingIsCutOff() async throws {
        try await withServer(limits: quick) { running in
            let client = try running.client()
            client.send(running.head(authorization: "Bearer nope", length: 1_000_000_000))
            #expect(!(await client.read(until: "invalid_api_key")).isEmpty)
            await eventually { !client.send(Data(repeating: 1, count: 100)) }
            await eventually { await running.server.openConnections == 0 }
        }
    }

    /// One refused part way through its upload, and one refused by its headers. Both showed the key.
    @Test(arguments: [true, false])
    func aRefusedKeyHolderCanFinishSendingPastTheShortLimits(automationOn: Bool) async throws {
        var limits = LocalAPIServer.Limits()
        limits.linger = .milliseconds(150)
        limits.idle = .seconds(5)
        try await withServer(limits: limits) { running in
            running.fake.enabled = automationOn
            let body = form(file: Data(repeating: 1, count: 60_000), filename: "take.txt")
            let client = try running.client()
            #expect(client.send(running.head(length: body.count) + body.prefix(1_000)))
            // Six more pieces, over several times the linger limit, before the client reads anything.
            let rest = Data(body.dropFirst(1_000))
            for piece in 0..<6 {
                try await Task.sleep(for: .milliseconds(100))
                #expect(client.send(rest[(piece * rest.count / 6)..<((piece + 1) * rest.count / 6)]), "piece \(piece)")
            }
            #expect(try await client.reply().status == (automationOn ? 400 : 403))
            client.close()
            await eventually { await running.server.openConnections == 0 }
        }
    }

    @Test func manySmallWritesStillEndInTheStallLimit() async throws {
        try await withServer(limits: quick) { running in
            let body = form(file: Data(repeating: 1, count: 10_000))
            let client = try running.client()
            client.send(running.head(length: body.count))
            for byte in body.prefix(500) { client.send(Data([byte])) }
            #expect(try await client.reply().status == 408)
            #expect(running.files.isEmpty)
        }
    }

    @Test(arguments: [("filename*=UTF-8''take%20one.wav", 200), ("filename*=UTF-8''take%2.wav", 400)])
    func takesAnEncodedFilename(_ parameter: String, _ status: Int) async throws {
        try await withServer { running in
            var body = form(file: nil, closed: false)
            body.append(Data("--XyZ\r\nContent-Disposition: form-data; name=\"file\"; \(parameter)\r\n\r\nsound\r\n--XyZ--\r\n".utf8))
            let reply = try await running.post(body).reply()
            #expect(reply.status == status)
            #expect(running.fake.seen.first?.file.pathExtension == (status == 200 ? "wav" : nil))
            #expect(running.files.isEmpty)
        }
    }

    /// The addresses this process's sockets on `port` are bound to, taken from the kernel. Ask before any client connects:
    /// then only a listening socket has that port and no peer.
    private func boundAddresses(port: UInt16) -> [String] {
        (0..<getdtablesize()).compactMap { descriptor in
            var peer = sockaddr_storage()
            var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let connected = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(descriptor, $0, &peerLength) }
            }
            guard connected != 0 else { return nil }
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let named = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            var service = [CChar](repeating: 0, count: Int(NI_MAXSERV))
            let resolved = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, length, &host, socklen_t(host.count), &service, socklen_t(service.count), NI_NUMERICHOST | NI_NUMERICSERV)
                }
            }
            let text = { (characters: [CChar]) in String(decoding: characters.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
            guard named == 0, resolved == 0, text(service) == String(port) else { return nil }
            return text(host)
        }
    }

    private var otherAddresses: [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { entry -> String? in
            guard let address = entry?.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            let text = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
            return text.hasPrefix("127.") ? nil : text
        }
    }

    @Test func isBoundToLoopbackAndNothingElse() async throws {
        try await withServer { running in
            #expect(boundAddresses(port: running.port) == ["127.0.0.1"])
            _ = try running.client()
            for address in otherAddresses {
                #expect(throws: Client.Refused.self, "\(address)") { _ = try Client(port: running.port, address: address) }
            }
        }
    }

    @Test func stoppingDropsWorkInFlightAndItsFiles() async throws {
        try await withServer { running in
            running.fake.holding = true
            let working = try running.post(form())
            let held = try #require(await next(running.fake.started))
            let body = form()
            let uploading = try running.client()
            uploading.send(running.head(length: body.count) + body.prefix(body.count - 5))
            await eventually { running.files.count == 2 }
            await running.server.stop()
            #expect(await held.wasCancelled() == true)
            #expect(await working.read().isEmpty)
            #expect(await uploading.read().isEmpty)
            #expect(running.files.isEmpty)
            #expect(await running.server.openConnections == 0)
            #expect(throws: Client.Refused.self) { _ = try running.client() }
        }
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ line: String) { lock.withLock { all.append(line) } }
        var text: [String] { lock.withLock { all } }
    }

    /// Runs the command until it listens, hands over its port and what it printed, then stops it.
    private func serve(
        port: UInt16 = 0, environment: [String: String] = [:], lines: Lines = Lines(), whileListening: (UInt16, [String]) async throws -> Void = { _, _ in },
        ending: @escaping @Sendable (LocalAPIServer) -> Void = { _ in }, stops: Bool = true
    ) async -> Int32 {
        let (stop, stopped) = AsyncStream.makeStream(of: Void.self)
        return await LocalAPICommand.serve(
            port: port, environment: environment, stop: stop, folderParent: directory, enabled: { true }, model: { "m" },
            transcribe: { _, _ in throw CancellationError() },
            listening: { server, bound in
                do { try await whileListening(bound, lines.text) } catch { Issue.record(error) }
                ending(server)
                if stops { stopped.yield() }
            }, report: { lines.add($0) })
    }

    private var leftBehind: [String] { (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] }

    private func listing(port: UInt16, key: String) throws -> Client {
        let client = try Client(port: port)
        client.send(Data("GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(key)\r\n\r\n".utf8))
        return client
    }

    private func models(port: UInt16, key: String) async throws -> Int {
        try await listing(port: port, key: key).reply().status
    }

    @Test func printsAKeyItMadeOnceAndCleansUpWhenStopped() async throws {
        let lines = Lines()
        var port: UInt16 = 0
        let status = await serve(lines: lines) { bound, printed in
            port = bound
            #expect(printed.count == 2)
            #expect(printed.first == "Listening on http://127.0.0.1:\(bound)/v1. Press Ctrl-C to stop.")
            let made = try #require(printed.last?.split(separator: " ").last.map(String.init))
            #expect(printed.last == "API key for this run: \(made)")
            #expect(made.count == 64)
            #expect(try await self.models(port: bound, key: made) == 200)
            #expect(self.leftBehind.count == 1)
        }
        #expect(status == 0)
        #expect(lines.text.count == 2)
        #expect(leftBehind.isEmpty)
        #expect(throws: Client.Refused.self) { _ = try Client(port: port) }
    }

    @Test func neverPrintsAKeyItWasGiven() async throws {
        let lines = Lines()
        let status = await serve(environment: ["MOUTHTYPE_API_KEY": key], lines: lines) { bound, _ in
            let answered = try await self.models(port: bound, key: key)
            #expect(answered == 200)
        }
        #expect(status == 0)
        #expect(lines.text.last == "Using the API key from MOUTHTYPE_API_KEY.")
        #expect(!lines.text.joined().contains(key))
    }

    @Test func refusesAWeakKeyWithoutRepeatingIt() async {
        let lines = Lines()
        let status = await serve(environment: ["MOUTHTYPE_API_KEY": "hunter2"], lines: lines) { _, _ in Issue.record("It listened") }
        #expect(status == EX_USAGE)
        #expect(!lines.text.joined().contains("hunter2"))
    }

    @Test func saysInOneLineThatThePortIsTaken() async throws {
        try await withServer { running in
            let lines = Lines()
            let status = await serve(port: running.port, lines: lines) { _, _ in Issue.record("It listened") }
            #expect(status == 1)
            #expect(lines.text == ["mouthtype: Port \(running.port) isn't available. Choose another with --port."])
        }
    }

    @Test func saysSoAndExitsWhenTheListenerFails() async throws {
        let lines = Lines()
        var port: UInt16 = 0
        let status = await serve(
            lines: lines, whileListening: { bound, _ in port = bound },
            ending: { $0.listenerChanged(.failed(.posix(.ENETDOWN))) }, stops: false)
        #expect(status == 1)
        #expect(lines.text.last == "mouthtype: The server stopped listening.")
        #expect(leftBehind.isEmpty)
        #expect(throws: Client.Refused.self) { _ = try Client(port: port) }
    }

    @Test func makesItsFolderAgainWhenMacOSHasClearedIt() async throws {
        try await withServer { running in
            try FileManager.default.removeItem(at: running.folder)
            #expect(try await running.post(form()).reply().status == 200)
            #expect(running.fake.seen.first?.folderMode == 0o700)
            #expect(running.files.isEmpty)
        }
    }

    @Test func clearsOnlyTheLeftoversOfRunsThatEnded() throws {
        let manager = FileManager.default
        // Above the highest process ID macOS hands out, so it is never running.
        let dead = directory.appendingPathComponent("mouthtype-api-999999-old")
        let live = directory.appendingPathComponent("mouthtype-api-\(getpid())-live")
        let elsewhere = directory.appendingPathComponent("elsewhere")
        for folder in [dead, live, elsewhere] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: folder.appendingPathComponent("a.wav"))
        }
        let link = directory.appendingPathComponent("mouthtype-api-999999-link")
        try manager.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        let made = try LocalAPIFolder(in: directory)
        #expect(!manager.fileExists(atPath: dead.path))
        #expect(manager.fileExists(atPath: live.appendingPathComponent("a.wav").path))
        #expect(manager.fileExists(atPath: elsewhere.appendingPathComponent("a.wav").path))
        #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == elsewhere.path)
        #expect(try manager.attributesOfItem(atPath: made.url.path)[.posixPermissions] as? Int == 0o700)
        made.remove()
        #expect(!manager.fileExists(atPath: made.url.path))
    }
}
