import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
@Suite final class MCPServerTests {
    private typealias Object = [String: Any]
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let store: TranscriptStore
    private let vocabulary: FileVocabulary
    private var audio: URL { directory.appendingPathComponent("test take.wav") }
    private var enabled = true
    private var transcribed: [URL] = []
    private var nextID = 0
    private var notifications: [String] = []
    private var slow = false
    private lazy var server = MCPServer(
        enabled: { [unowned self] in self.enabled },
        store: { [unowned self] in self.store },
        vocabulary: { [unowned self] in self.vocabulary },
        transcribe: { [unowned self] url in
            self.transcribed.append(url)
            try await self.holdWhileSlow()
            return "Synthetic transcription"
        },
        notify: { [unowned self] in self.notifications.append($0) },
        progressInterval: .milliseconds(5))

    /// Keeps a slow transcription running until two progress reports have gone out.
    private func holdWhileSlow() async throws {
        while slow, notifications.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    }

    init() throws {
        store = try TranscriptStore(url: directory.appendingPathComponent("history.sqlite"))
        vocabulary = FileVocabulary(url: directory.appendingPathComponent("dictionary.json"))
        try Data("fixture".utf8).write(to: audio)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test(.timeLimit(.minutes(1))) func aLongTranscriptionReportsProgressToAClientThatAskedForIt() async throws {
        try await initialize()
        slow = true
        _ = try await request(
            "tools/call", ["name": "transcribe_file", "arguments": ["path": audio.path], "_meta": ["progressToken": "take-1"]])
        let sent = try notifications.map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object) }
        #expect(sent.count >= 2 && sent.allSatisfy { $0["method"] as? String == "notifications/progress" && $0["id"] == nil })
        let values = sent.compactMap { $0["params"] as? Object }
        #expect(values.allSatisfy { $0["progressToken"] as? String == "take-1" })
        #expect(values.compactMap { $0["progress"] as? Int } == Array(1...sent.count))

        // The reports stop with the reply, and a request without the credential gets none.
        let count = notifications.count
        slow = false
        _ = try await request("tools/call", ["name": "transcribe_file", "arguments": ["path": audio.path]])
        try await Task.sleep(for: .milliseconds(40))
        #expect(notifications.count == count)
    }

    private var handshake: Object {
        ["protocolVersion": "2025-11-25", "capabilities": Object(), "clientInfo": ["name": "Tests", "version": "1"]]
    }

    private func request(_ method: String, _ params: Object = [:]) async throws -> Object {
        nextID += 1
        let message: Object = ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: message)
        let reply = await server.respond(to: String(decoding: data, as: UTF8.self))
        let line = try #require(reply, "Missing response to \(method)")
        let decoded = try JSONSerialization.jsonObject(with: Data(line.utf8))
        let response = try #require(decoded as? Object)
        #expect(response["jsonrpc"] as? String == "2.0")
        #expect(response["id"] as? Int == nextID)
        return response
    }

    private func initialize() async throws {
        let response = try await request("initialize", handshake)
        let result = try #require(response["result"] as? Object)
        #expect(result["protocolVersion"] as? String == "2025-11-25")
        let reply = await server.respond(to: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(reply == nil)
    }

    private func call(_ name: String, _ arguments: Object = [:]) async throws -> String {
        let response = try await request("tools/call", ["name": name, "arguments": arguments])
        let result = try #require(response["result"] as? Object, "\(name) failed: \(response)")
        #expect(result["isError"] as? Bool != true)
        let content = try #require(result["content"] as? [Object])
        let texts = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        try #require(!texts.isEmpty, "Missing text for \(name)")
        return texts.joined(separator: "\n")
    }

    @Test func listsAndCallsAllTools() async throws {
        for (index, text) in ["Orchid garden", "Latest take"].enumerated() {
            let id = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 1_790_000_000 + Double(index))))
            try store.recordInsertion(id, InsertionRecord(finalText: text))
        }
        try await initialize()
        let response = try await request("tools/list")
        let result = try #require(response["result"] as? Object)
        let tools = try #require(result["tools"] as? [Object])
        #expect(tools.compactMap { $0["name"] as? String }.sorted() == ["add_spelling", "last_take", "search_history", "transcribe_file"])

        let search = try await call("search_history", ["query": "Orchid"])
        #expect(search.contains("Orchid garden"))
        #expect(!search.contains("Latest take"))
        let last = try await call("last_take")
        #expect(last.contains("Latest take"))
        #expect(!last.contains("Orchid garden"))
        let added = try await call("add_spelling", ["heard": "mouth type", "written": "Mouthtype"])
        #expect(added == "Spelling added.")
        #expect(try vocabulary.allRules() == [DictionaryRule(heard: "mouth type", written: "Mouthtype")])
        let transcript = try await call("transcribe_file", ["path": audio.path])
        #expect(transcript.contains("Synthetic transcription"))
        #expect(transcribed.map(\.path) == [audio.path])
    }

    @Test(arguments: [false, true])
    func refusesEveryRequestWhenDisabled(afterInitialization: Bool) async throws {
        if afterInitialization { try await initialize() }
        enabled = false
        let requests: [(String, Object)] = [
            ("initialize", handshake),
            ("tools/list", [:]),
            ("tools/call", ["name": "search_history", "arguments": ["query": "Orchid"]]),
            ("tools/call", ["name": "last_take", "arguments": Object()]),
            ("tools/call", ["name": "add_spelling", "arguments": ["heard": "mouth type", "written": "Mouthtype"]]),
            ("tools/call", ["name": "transcribe_file", "arguments": ["path": audio.path]]),
        ]
        for (method, params) in requests {
            let response = try await request(method, params)
            let error = try #require(response["error"] as? Object, "\(method) \(params)")
            #expect(error["code"] as? Int == -32001)
            #expect(response["result"] == nil)
        }
        #expect(transcribed.isEmpty)
        #expect(try vocabulary.allRules().isEmpty)
    }

    private func expectFailure(_ name: String, _ arguments: Object) async throws {
        let response = try await request("tools/call", ["name": name, "arguments": arguments])
        if let error = response["error"] as? Object {
            #expect(error["code"] as? Int == -32602)
        } else {
            let result = try #require(response["result"] as? Object)
            #expect(result["isError"] as? Bool == true, "\(name) accepted \(arguments)")
        }
    }

    @Test func notificationsCannotRunToolsAndMalformedLinesDoNotBreakTheSession() async throws {
        let before = try await request("tools/list")
        #expect((before["error"] as? Object)?["code"] as? Int == -32002)
        try await initialize()
        let broken = await server.respond(to: "{")
        #expect(broken?.contains("-32700") == true)
        let ignored = await server.respond(to: #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"add_spelling","arguments":{"heard":"a","written":"b"}}}"#)
        #expect(ignored == nil)
        #expect(try vocabulary.allRules().isEmpty)
        let ping = try await request("ping")
        #expect(ping["result"] != nil)
    }

    @Test func rejectsInvalidArgumentsWithoutSideEffects() async throws {
        try await initialize()
        try await expectFailure("search_history", [:])
        try await expectFailure("search_history", ["query": 42])
        try await expectFailure("add_spelling", ["heard": "mouth type"])
        try await expectFailure("add_spelling", ["heard": " ", "written": "Mouthtype"])
        try await expectFailure("transcribe_file", ["path": "relative.wav"])
        #expect(transcribed.isEmpty)
        #expect(try vocabulary.allRules().isEmpty)
    }

    @Test func duplicateSpellingCannotReplaceExistingRule() async throws {
        try vocabulary.save(heard: "mouth type", written: "Mouthtype")
        try await initialize()
        try await expectFailure("add_spelling", ["heard": "Mouth Type", "written": "Replacement"])
        #expect(try vocabulary.allRules() == [DictionaryRule(heard: "mouth type", written: "Mouthtype")])
    }
}
