import Foundation
@testable import MouthtypeCore
import Testing
@testable import MouthtypeMac

@Suite(.timeLimit(.minutes(1))) struct LocalAPIRouterTests {
    private let key = "test-key-aaaaaaaaaa"
    private let port: UInt16 = 4321

    private func router(enabled: Bool = true, maximumFileBytes: Int = 1_000) -> LocalAPIRouter {
        LocalAPIRouter(key: key, enabled: { enabled }, model: { "parakeet-tdt-v3" }, maximumFileBytes: maximumFileBytes)
    }

    private func head(
        _ method: String = "POST", _ path: String = LocalAPIRouter.transcriptionPath, host: [String] = ["127.0.0.1:4321"], origin: [String] = [],
        authorization: [String]? = nil, type: [String] = ["multipart/form-data; boundary=abc"], length: Int? = 10, chunked: Bool = false,
        expect: String? = nil
    ) -> HTTPRequestHead {
        var headers = host.map { (name: "host", value: $0) }
        headers += origin.map { ("origin", $0) }
        headers += (authorization ?? ["Bearer \(key)"]).map { ("authorization", $0) }
        headers += type.map { ("content-type", $0) }
        if let expect { headers.append(("expect", expect)) }
        return HTTPRequestHead(method: method, path: path, headers: headers, contentLength: length, chunked: chunked)
    }

    private func refusal(_ head: HTTPRequestHead, _ router: LocalAPIRouter? = nil) -> (status: Int, body: String)? {
        guard case .respond(let response) = (router ?? self.router()).admit(head, port: port) else { return nil }
        return (response.status, String(decoding: response.body, as: UTF8.self))
    }

    @Test(arguments: ["127.0.0.1:4321", "localhost:4321", "LocalHost:4321"])
    func takesAnUploadFromALoopbackName(_ host: String) {
        #expect(router().admit(head(host: [host]), port: port) == .upload(length: 10, boundary: "abc"))
    }

    @Test(arguments: [
        [], ["evil.example:4321"], ["127.0.0.1"], ["localhost"], ["127.0.0.1:4322"], ["127.0.0.1:4321.evil.example"], ["127.0.0.1.nip.io:4321"],
        ["localhost.:4321"], ["[::1]:4321"], ["0.0.0.0:4321"], ["127.0.0.1:4321", "evil.example"], ["127.0.0.1:4321", "127.0.0.1:4321"],
    ])
    func refusesEveryOtherHost(_ hosts: [String]) {
        #expect(refusal(head(host: hosts))?.status == 403)
        #expect(refusal(head(host: hosts))?.body.contains("invalid_host") == true)
    }

    @Test(arguments: [["https://evil.example"], ["null"], [""], ["http://127.0.0.1:4321"], ["http://localhost:4321"]])
    func refusesAnyOrigin(_ origin: [String]) {
        #expect(refusal(head(origin: origin))?.status == 403)
        #expect(refusal(head(origin: origin))?.body.contains("origin_not_allowed") == true)
        #expect(refusal(head("OPTIONS", origin: origin, authorization: []))?.status == 403)
    }

    @Test(arguments: [
        [], [""], ["Bearer "], ["Bearer test-key-aaaaaaaaa"], ["Bearer test-key-aaaaaaaaaax"], ["Bearer TEST-KEY-AAAAAAAAAA"],
        ["Bearer  test-key-aaaaaaaaaa"], ["test-key-aaaaaaaaaa"], ["Basic test-key-aaaaaaaaaa"],
        ["Bearer test-key-aaaaaaaaaa", "Bearer test-key-aaaaaaaaaa"],
    ])
    func refusesAMissingOrWrongKeyWithoutRepeatingIt(_ authorization: [String]) throws {
        let refused = try #require(refusal(head(authorization: authorization)))
        #expect(refused.status == 401)
        #expect(refused.body.contains("invalid_api_key"))
        #expect(!refused.body.contains("test-key"))
        // Nothing about the server shows before the key does.
        #expect(refusal(head("GET", "/nowhere", authorization: authorization))?.status == 401)
        #expect(refusal(head(authorization: authorization), router(enabled: false))?.status == 401)
    }

    @Test func takesTheSchemeInAnyCase() {
        #expect(refusal(head(authorization: ["bearer \(key)"])) == nil)
    }

    @Test func refusesEverythingWhileAutomationIsOff() {
        for request in [head(), head("GET", LocalAPIRouter.modelsPath), head("GET", "/nowhere")] {
            let refused = refusal(request, router(enabled: false))
            #expect(refused?.status == 403)
            #expect(refused?.body.contains("automation_off") == true)
        }
    }

    @Test func listsOnlyTheCurrentModel() throws {
        let body = try #require(refusal(head("GET", LocalAPIRouter.modelsPath, type: [], length: nil)))
        #expect(body.status == 200)
        #expect(body.body == #"{"data":[{"created":0,"id":"parakeet-tdt-v3","object":"model","owned_by":"mouthtype"}],"object":"list"}"#)
    }

    @Test func answersUnknownPathsAndWrongMethods() {
        for path in ["/", "/v1", "/v1/models/parakeet-tdt-v3", "/v1/models/", "/v1/audio/speech", "/v1/audio/translations", "/v1/chat/completions"] {
            #expect(refusal(head("GET", path))?.status == 404, "\(path)")
        }
        #expect(refusal(head("GET"))?.status == 405)
        #expect(refusal(head("PUT"))?.status == 405)
        #expect(refusal(head("POST", LocalAPIRouter.modelsPath))?.status == 405)
        #expect(refusal(head("HEAD", LocalAPIRouter.modelsPath))?.status == 405)
        guard case .respond(let response) = router().admit(head("GET"), port: port) else {
            Issue.record("A GET was taken as an upload")
            return
        }
        #expect(response.headers == ["Allow: POST"])
    }

    @Test func checksTheBodyBeforeReadingIt() {
        #expect(refusal(head(length: nil))?.status == 411)
        #expect(refusal(head(length: nil, chunked: true))?.status == 411)
        let most = 1_000 + LocalAPIRouter.maximumOverheadBytes
        #expect(refusal(head(length: most)) == nil)
        #expect(refusal(head(length: most + 1))?.status == 413)
        #expect(refusal(head(type: []))?.status == 400)
        #expect(refusal(head(type: ["application/json"]))?.status == 400)
        #expect(refusal(head(type: ["multipart/form-data; boundary=a", "multipart/form-data; boundary=b"]))?.status == 400)
        #expect(refusal(head(expect: "100-Continue")) == nil)
        #expect(refusal(head(expect: "a-miracle"))?.status == 417)
    }

    @Test func allowsTheWholeFileLimit() {
        let standard = LocalAPIRouter(key: key, enabled: { true }, model: { "m" })
        #expect(standard.maximumFileBytes == 4 * 1024 * 1024 * 1024)
    }

    @Test(arguments: [
        ("Das ist ein ganz normaler deutscher Satz, nur länger.", DictationLanguage.english, "german"),
        ("はい", DictationLanguage.japanese, "japanese"),
    ])
    func verboseJSONReadsTheTextBeforeTheEnginesLanguage(text: String, engine: DictationLanguage, expected: String) async throws {
        let request = LocalAPITranscriptionRequest(file: URL(filePath: "/tmp/a.wav"), language: nil, format: .verboseJSON, words: false)
        let response = await router().respond(to: request) { _, _ in
            LocalAPITranscript(
                result: AudioFileTranscript(
                    transcription: Transcription(text: text, processingSeconds: 0, engineID: "test", language: engine), durationSeconds: 1),
                language: .auto(candidates: [.english, .german, .japanese]))
        }
        #expect(response.status == 200)
        #expect(String(decoding: response.body, as: UTF8.self).contains(#""language":"\#(expected)""#))
    }

    private func form(_ fields: [(String, String)]) -> LocalAPIForm {
        LocalAPIForm(file: URL(filePath: "/tmp/a.wav"), fields: fields.map { (name: $0.0, value: $0.1) })
    }

    @Test func readsTheFieldsItUses() throws {
        let plain = try router().request(from: form([("model", "anything at all")]))
        #expect(plain == LocalAPITranscriptionRequest(file: URL(filePath: "/tmp/a.wav"), language: nil, format: .json, words: false))
        let full = try router().request(
            from: form([
                ("model", "whisper-1"), ("language", "fr"), ("response_format", "verbose_json"), ("stream", "False"),
                ("timestamp_granularities[]", "segment"), ("timestamp_granularities[]", "word"),
            ]))
        #expect(full.language == .french)
        #expect(full.format == .verboseJSON)
        #expect(full.words)
        for name in ["json", "text", "srt", "vtt"] {
            #expect(try router().request(from: form([("model", "m"), ("response_format", name)])).format.rawValue == name)
        }
    }

    @Test(arguments: [("zh", DictationLanguage.chinese), ("no", .norwegian), ("nb", .norwegian), ("iw", .hebrew), ("in", .indonesian)])
    func takesALanguageCode(code: String, language: DictationLanguage) throws {
        #expect(try router().request(from: form([("model", "m"), ("language", code)])).language == language)
    }

    @Test(arguments: [
        ("stream", "true"), ("stream", "1"), ("stream", ""), ("response_format", "diarized_json"), ("response_format", "JSON"),
        ("response_format", ""), ("language", "xx"), ("language", "english"), ("language", "en-US"), ("language", ""),
        ("timestamp_granularities[]", "word"), ("timestamp_granularities[]", "character"),
    ])
    func refusesAFieldItCannotHonor(_ name: String, _ value: String) {
        do {
            _ = try router().request(from: form([("model", "m"), (name, value)]))
            Issue.record("Accepted \(name)=\(value)")
        } catch {
            let response = error as? LocalAPIResponse
            #expect(response?.status == 400)
            #expect(response.map { String(decoding: $0.body, as: UTF8.self).contains("\"param\":\"\(name)\"") } == true)
        }
    }

    @Test func requiresAModel() {
        #expect(throws: LocalAPIResponse.self) { _ = try router().request(from: form([])) }
    }

    @Test func errorsHaveOpenAIsShape() throws {
        let response = LocalAPIResponse.error(404, "Unknown path.")
        #expect(
            String(decoding: response.body, as: UTF8.self)
                == #"{"error":{"code":null,"message":"Unknown path.","param":null,"type":"invalid_request_error"}}"#)
        let sent = String(decoding: response.serialized(), as: UTF8.self)
        #expect(sent.hasPrefix("HTTP/1.1 404 Not Found\r\n"))
        #expect(sent.contains("\r\nConnection: close\r\n"))
        #expect(!sent.lowercased().contains("access-control"))
    }

    @Test func takesThePortAndKeyWhereTheyBelong() throws {
        typealias Command = LocalAPICommand
        #expect(try Command.port([]) == 8787)
        #expect(try Command.port(["--port", "9000"]) == 9000)
        for arguments in [["--port"], ["--port", "0"], ["--port", "65536"], ["--port", "x"], ["--host", "0.0.0.0"], ["--key", "a"], ["9000"]] {
            #expect(throws: Command.UsageError.self) { _ = try Command.port(arguments) }
        }
        let made = try Command.key([:])
        #expect(made.generated)
        #expect(made.value.count == 64 && made.value.allSatisfy(\.isHexDigit))
        #expect(try Command.key([:]).value != made.value)
        #expect(try Command.key(["MOUTHTYPE_API_KEY": ""]).generated)
        let given = try Command.key(["MOUTHTYPE_API_KEY": "aaaabbbbccccdddd"])
        #expect(!given.generated && given.value == "aaaabbbbccccdddd")
        for weak in ["short", "aaaabbbbccccddd", "aaaabbbbcc ccdddd", "aaaabbbbccccdddd\n", "aaaabbbbccccddéd"] {
            #expect(throws: Command.UsageError.self) { _ = try Command.key(["MOUTHTYPE_API_KEY": weak]) }
        }
    }

    private struct FakeEngine: Transcriber {
        let id: String
        let displayName = "Fake"
        func prepare() async throws {}
        func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
    }

    private final class Made: @unchecked Sendable {
        var ids: [String] = []
    }

    @Test func keepsOneEngineUntilTheLanguagePicksAnother() async throws {
        let made = Made()
        let engines = LocalAPIEngine { id in
            made.ids.append(id)
            return FakeEngine(id: id)
        }
        let english = DictationLanguageRequest.explicit(.english).speechEngineID
        let japanese = DictationLanguageRequest.explicit(.japanese).speechEngineID
        for id in [english, english, japanese, japanese, english] { #expect(try await engines.engine(id: id).id == id) }
        #expect(made.ids == [english, japanese, english])
    }
}
