import CryptoKit
import Foundation
import MouthtypeCore

/// One answer. It is also what a refused request throws.
struct LocalAPIResponse: Error, Equatable, Sendable {
    var status: Int
    var contentType = "application/json"
    var body: Data
    var headers: [String] = []

    static func json(_ value: some Encodable, status: Int = 200) -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let body = try? encoder.encode(value) else { return .error(500, "Transcription failed.") }
        return Self(status: status, body: body)
    }

    static func text(_ text: String) -> Self {
        Self(status: 200, contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
    }

    /// OpenAI's error shape. The message is always one of ours, never anything the client sent.
    static func error(_ status: Int, _ message: String, param: String? = nil, code: String? = nil, headers: [String] = []) -> Self {
        var response = Self.json(
            ErrorBody(error: .init(message: message, type: status >= 500 ? "server_error" : "invalid_request_error", param: param, code: code)),
            status: status)
        response.headers = headers
        return response
    }

    private struct ErrorBody: Encodable {
        struct Detail: Encodable {
            let message: String
            let type: String
            let param: String?
            let code: String?

            enum CodingKeys: CodingKey { case message, type, param, code }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(message, forKey: .message)
                try container.encode(type, forKey: .type)
                // OpenAI sends these as null rather than leaving them out.
                try container.encode(param, forKey: .param)
                try container.encode(code, forKey: .code)
            }
        }
        let error: Detail
    }

    private var reason: String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 417: "Expectation Failed"
        case 503: "Service Unavailable"
        default: "Internal Server Error"
        }
    }

    /// The bytes to send. Every response closes its connection, and none carries a CORS header.
    func serialized(includingBody: Bool = true) -> Data {
        var lines = [
            "HTTP/1.1 \(status) \(reason)", "Content-Type: \(contentType)", "Content-Length: \(body.count)", "Connection: close",
            "Cache-Control: no-store", "X-Content-Type-Options: nosniff",
        ]
        lines += headers
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if includingBody { data.append(body) }
        return data
    }
}

struct LocalAPITranscript: Sendable {
    let result: AudioFileTranscript
    /// What the engine was asked for, which settles the language a `verbose_json` answer names.
    let language: DictationLanguageRequest
}

/// Transcribes the file at a URL. A nil language means the one chosen in Mouthtype.
typealias LocalAPITranscriber = @Sendable (URL, DictationLanguage?) async throws -> LocalAPITranscript

struct LocalAPITranscriptionRequest: Equatable, Sendable {
    enum Format: String, Sendable {
        case json, text, srt, vtt
        case verboseJSON = "verbose_json"
    }

    var file: URL
    var language: DictationLanguage?
    var format: Format
    var words: Bool
}

/// Decides what each request gets. It has no socket, so every rule here can be tested on values.
struct LocalAPIRouter: Sendable {
    static let transcriptionPath = "/v1/audio/transcriptions"
    static let modelsPath = "/v1/models"
    /// Room for the multipart framing and the text fields on top of the file.
    static let maximumOverheadBytes = 1 << 20

    private let keyDigest: [UInt8]
    private let enabled: @Sendable () -> Bool
    private let model: @Sendable () -> String
    let maximumFileBytes: Int

    init(
        key: String, enabled: @escaping @Sendable () -> Bool, model: @escaping @Sendable () -> String,
        maximumFileBytes: Int = AudioFileLimits.standard.maximumSourceBytes
    ) {
        keyDigest = Array(SHA256.hash(data: Data(key.utf8)))
        self.enabled = enabled
        self.model = model
        self.maximumFileBytes = maximumFileBytes
    }

    enum Admission: Equatable {
        case respond(LocalAPIResponse)
        /// Read this many body bytes as a form with this boundary.
        case upload(length: Int, boundary: String)
    }

    private static let off = LocalAPIResponse.error(403, "Mouthtype automation is off.", code: "automation_off")

    /// The refusal for a request that may not be here at all: the wrong Host, a web page, or no key. Nil means the
    /// client has shown the key.
    func turnAway(_ head: HTTPRequestHead, port: UInt16) -> LocalAPIResponse? {
        // A web page that points its own name at 127.0.0.1 still sends that name here.
        let hosts = head.values("host").map { $0.lowercased() }
        guard hosts == ["127.0.0.1:\(port)"] || hosts == ["localhost:\(port)"] else {
            return .error(403, "Use 127.0.0.1 or localhost with this server's port.", code: "invalid_host")
        }
        guard head.values("origin").isEmpty else {
            return .error(403, "Requests from web pages aren't allowed.", code: "origin_not_allowed")
        }
        guard authorized(head.values("authorization")) else {
            return .error(401, "Missing or incorrect API key.", code: "invalid_api_key", headers: ["WWW-Authenticate: Bearer"])
        }
        return nil
    }

    /// Decides from the headers alone, before a byte of the body is stored.
    func admit(_ head: HTTPRequestHead, port: UInt16) -> Admission {
        if let refusal = turnAway(head, port: port) { return .respond(refusal) }
        guard enabled() else { return .respond(Self.off) }
        switch head.path {
        case Self.modelsPath:
            guard head.method == "GET" else { return .respond(Self.wrongMethod(allow: "GET")) }
            return .respond(.json(ModelList(data: [.init(id: model())])))
        case Self.transcriptionPath:
            guard head.method == "POST" else { return .respond(Self.wrongMethod(allow: "POST")) }
        default:
            return .respond(.error(404, "Unknown path."))
        }
        guard !head.chunked, let length = head.contentLength else {
            return .respond(.error(411, "Send a Content-Length. Chunked uploads aren't supported."))
        }
        guard length <= maximumFileBytes + Self.maximumOverheadBytes else { return .respond(Self.tooLarge) }
        let types = head.values("content-type")
        guard types.count == 1, let boundary = MultipartParser.boundary(contentType: types[0]) else {
            return .respond(.error(400, "Send multipart/form-data with a boundary."))
        }
        guard head.values("expect").allSatisfy({ $0.lowercased() == "100-continue" }) else {
            return .respond(.error(417, "Unsupported Expect header."))
        }
        return .upload(length: length, boundary: boundary)
    }

    static var tooLarge: LocalAPIResponse { .error(413, AudioFileError.tooLarge.localizedDescription, param: "file") }

    private static func wrongMethod(allow: String) -> LocalAPIResponse {
        .error(405, "Method not allowed.", headers: ["Allow: \(allow)"])
    }

    /// Digests are compared in full whatever differs, so neither the key nor its length shows in the timing.
    private func authorized(_ values: [String]) -> Bool {
        guard values.count == 1, values[0].prefix(7).lowercased() == "bearer " else { return false }
        let digest = SHA256.hash(data: Data(values[0].dropFirst(7).utf8))
        return zip(digest, keyDigest).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Checks a finished form's fields. `prompt`, `temperature`, `include` and `chunking_strategy` never get here.
    func request(from form: LocalAPIForm) throws -> LocalAPITranscriptionRequest {
        guard form.values("stream").allSatisfy({ $0.lowercased() == "false" }) else {
            throw LocalAPIResponse.error(400, "Streaming isn't supported. Leave stream out.", param: "stream")
        }
        guard !form.values("model").isEmpty else { throw LocalAPIResponse.error(400, "Send a model.", param: "model") }
        var format = LocalAPITranscriptionRequest.Format.json
        if let name = form.values("response_format").first {
            guard let chosen = LocalAPITranscriptionRequest.Format(rawValue: name) else {
                throw LocalAPIResponse.error(400, "response_format must be json, text, srt, vtt or verbose_json.", param: "response_format")
            }
            format = chosen
        }
        var language: DictationLanguage?
        if let code = form.values("language").first {
            guard let chosen = DictationLanguage(rawValue: code) else {
                throw LocalAPIResponse.error(400, "Mouthtype doesn't support that language.", param: "language")
            }
            language = chosen
        }
        let granularities = form.values("timestamp_granularities[]")
        guard granularities.allSatisfy({ $0 == "segment" || $0 == "word" }) else {
            throw LocalAPIResponse.error(400, "timestamp_granularities[] must be segment or word.", param: "timestamp_granularities[]")
        }
        guard granularities.isEmpty || format == .verboseJSON else {
            throw LocalAPIResponse.error(400, "Timestamps need response_format verbose_json.", param: "timestamp_granularities[]")
        }
        return LocalAPITranscriptionRequest(file: form.file, language: language, format: format, words: granularities.contains("word"))
    }

    /// Runs one accepted request. The switch is read before the model is touched and again before anything is returned.
    func respond(to request: LocalAPITranscriptionRequest, transcribe: LocalAPITranscriber) async -> LocalAPIResponse {
        guard enabled() else { return Self.off }
        do {
            let transcript = try await transcribe(request.file, request.language)
            guard enabled() else { return Self.off }
            return try Self.render(transcript, as: request)
        } catch let error as AudioFileError {
            guard enabled() else { return Self.off }
            switch error {
            case .tooLarge: return Self.tooLarge
            case .busy: return .error(503, "The transcriber is busy. Try again.")
            case .noWordTimings: return .error(400, "This transcript has no word timings. Ask for json or text.", param: "response_format")
            default: return .error(400, error.localizedDescription, param: "file")
            }
        } catch {
            // Other errors can name files, so none of their words are passed on.
            return enabled() ? .error(500, "Transcription failed.") : Self.off
        }
    }

    private static func render(_ transcript: LocalAPITranscript, as request: LocalAPITranscriptionRequest) throws -> LocalAPIResponse {
        let result = transcript.result
        let text = result.transcription.text
        switch request.format {
        case .json:
            return .json(["text": text])
        case .text:
            return .text(try FileTranscriptionCommand.render(result, format: .txt))
        case .srt:
            return .text(try FileTranscriptionCommand.render(result, format: .srt))
        case .vtt:
            return .text(try FileTranscriptionCommand.render(result, format: .vtt))
        case .verboseJSON:
            let spoken = LanguageResolver(detector: NLLanguageDetector()).resolve(
                transcript.language, text: text, engine: result.transcription.language)
            let segments = SubtitleFormatter.cues(from: result.transcription.words).enumerated().map { index, cue in
                VerboseTranscript.Segment(id: index, start: cue.start, end: cue.end, text: cue.text)
            }
            let words = result.transcription.words.map { VerboseTranscript.Word(word: $0.word, start: $0.start, end: $0.end) }
            return .json(
                VerboseTranscript(
                    language: spoken.englishName.lowercased(), duration: result.durationSeconds, text: text, segments: segments,
                    words: request.words ? words : nil))
        }
    }

    private struct VerboseTranscript: Encodable {
        struct Segment: Encodable {
            let id: Int
            let start: Double
            let end: Double
            let text: String
        }
        struct Word: Encodable {
            let word: String
            let start: Double
            let end: Double
        }
        let task = "transcribe"
        let language: String
        let duration: Double
        let text: String
        let segments: [Segment]
        let words: [Word]?
    }

    private struct ModelList: Encodable {
        struct Model: Encodable {
            let id: String
            let object = "model"
            let created = 0
            let owned_by = "mouthtype"
        }
        let object = "list"
        let data: [Model]
    }
}
