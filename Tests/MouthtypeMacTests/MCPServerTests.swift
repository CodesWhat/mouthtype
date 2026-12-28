import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
@Suite(.timeLimit(.minutes(1))) final class MCPServerTests {
    private typealias Object = [String: Any]
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let store: TranscriptStore
    private let vocabulary: FileVocabulary
    private var audio: URL { directory.appendingPathComponent("test take.wav") }
    private var enabled = true
    private var transcribed: [URL] = []
    private var nextID = 0
    /// Set by the loop tests: each transcription waits here until the test releases it or the server cancels it.
    private var holds: AsyncStream<Hold>.Continuation?
    /// Work that is slow to stop: a cancelled hold still waits for its release.
    private var stubborn = false
    /// Each progress pause ends when the test releases it.
    private var ticks: AsyncStream<AsyncStream<Void>.Continuation>.Continuation?
    private var pauses = 0
    private lazy var server = MCPServer(
        enabled: { [unowned self] in self.enabled },
        store: { [unowned self] in self.store },
        vocabulary: { [unowned self] in self.vocabulary },
        transcribe: { [unowned self] url in try await self.transcription(of: url) },
        progressPause: { [unowned self] in try await self.pause() })

    private func pause() async throws {
        pauses += 1
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        ticks?.yield(release)
        guard await Self.next(gate) != nil else { throw CancellationError() }
    }

    private func transcription(of url: URL) async throws -> String {
        transcribed.append(url)
        guard let holds else { return "Synthetic transcription" }
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        let (stopped, stop) = AsyncStream.makeStream(of: Bool.self)
        holds.yield(Hold(name: url.lastPathComponent, release: release, stopped: stopped))
        // An unstructured task does not see the cancellation, which is what makes a stubborn hold.
        let released = stubborn ? await Task { await Self.next(gate) != nil }.value : await Self.next(gate) != nil
        stop.yield(Task.isCancelled)
        if !released { throw CancellationError() }
        return "Transcript of \(url.lastPathComponent)"
    }

    init() throws {
        store = try TranscriptStore(url: directory.appendingPathComponent("history.sqlite"))
        vocabulary = FileVocabulary(url: directory.appendingPathComponent("dictionary.json"))
        try Data("fixture".utf8).write(to: audio)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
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

    /// Home's date menu and plain questions stay on Home: a client still gets every word matched, across all dates.
    @Test func historySearchHasNoRangeAndKeepsEveryWord() async throws {
        let id = try store.begin(DictationStart(startedAt: Date(timeIntervalSince1970: 1_600_000_000)))
        try store.recordInsertion(id, InsertionRecord(finalText: "An old budget note"))
        try await initialize()
        let question = try await call("search_history", ["query": "what did I say about the budget"])
        #expect(question == "No matching takes.")
        let word = try await call("search_history", ["query": "budget"])
        #expect(word == "An old budget note")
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

    @Test func addingWhileAnotherProgramHasTheLibrarySaysSo() async throws {
        try await initialize()
        try vocabulary.save(heard: "a", written: "A")
        let held = try HeldLock(vocabulary.url.deletingLastPathComponent())
        let response = try await request("tools/call", ["name": "add_spelling", "arguments": ["heard": "b", "written": "B"]])
        held.release()
        let result = try #require(response["result"] as? Object)
        #expect(result["isError"] as? Bool == true)
        #expect((result["content"] as? [Object])?.first?["text"] as? String == "Another program is changing your library. Try again.")
        #expect(try vocabulary.allRules().map(\.heard) == ["a"])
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

    /// The next element, or nil when the stream ends or the test's time limit cancels the wait.
    private nonisolated static func next<Element: Sendable>(_ stream: AsyncStream<Element>) async -> Element? {
        for await element in stream { return element }
        return nil
    }

    private struct Hold {
        let name: String
        let release: AsyncStream<Void>.Continuation
        /// Yields once when the work ends: true if it saw cancellation.
        let stopped: AsyncStream<Bool>

        func finish() { release.yield() }
        func wasCancelled() async -> Bool? { await MCPServerTests.next(stopped) }
    }

    private struct WriteFailure: Error {}

    /// The real loop with injected input and output.
    @MainActor private final class Loop {
        private let input: AsyncStream<String>.Continuation
        private let replies: AsyncStream<String>
        private let started: AsyncStream<Hold>
        private let pauses: AsyncStream<AsyncStream<Void>.Continuation>
        let status: Task<Int32, Never>

        init(_ suite: MCPServerTests, failingOn marker: String? = nil) {
            let (lines, input) = AsyncStream.makeStream(of: String.self)
            let (replies, output) = AsyncStream.makeStream(of: String.self)
            let (started, holds) = AsyncStream.makeStream(of: Hold.self)
            let (pauses, ticks) = AsyncStream.makeStream(of: AsyncStream<Void>.Continuation.self)
            suite.holds = holds
            suite.ticks = ticks
            self.pauses = pauses
            self.input = input
            self.replies = replies
            self.started = started
            let server = suite.server
            status = Task {
                let status = await server.serve(lines) { line in
                    if let marker, line.contains(marker) { throw WriteFailure() }
                    output.yield(line)
                }
                output.finish()
                return status
            }
        }

        func send(_ message: Object) throws {
            var message = message
            message["jsonrpc"] = "2.0"
            input.yield(String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self))
        }

        func closeInput() { input.finish() }

        /// The next line written, which must be exactly one whole message.
        func reply() async throws -> Object {
            let line = try #require(await MCPServerTests.next(replies), "No reply")
            #expect(line.hasSuffix("\n") && line.filter { $0 == "\n" }.count == 1)
            return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object)
        }

        func noMoreReplies() async {
            let extra = await MCPServerTests.next(replies)
            #expect(extra == nil)
        }

        func hold() async throws -> Hold {
            try #require(await MCPServerTests.next(started), "Transcription did not start")
        }

        /// The next progress pause. Yield to it to let that interval pass.
        func pause() async throws -> AsyncStream<Void>.Continuation {
            try #require(await MCPServerTests.next(pauses), "No progress pause")
        }

        /// The next line, which must be a progress report, as "credential count message".
        func progress() async throws -> String {
            let line = try await reply()
            #expect(line["method"] as? String == "notifications/progress" && line["id"] == nil, "\(line)")
            let params = try #require(line["params"] as? Object, "\(line)")
            let credential = try #require(params["progressToken"])
            let count = try #require(params["progress"] as? Int)
            let message = try #require(params["message"] as? String)
            return "\(credential) \(count) \(message)"
        }

        func ping(_ id: Any) async throws {
            try send(["id": id, "method": "ping"])
            let reply = try await reply()
            #expect(same(reply["id"], id), "Expected the ping reply, got \(reply)")
            #expect(reply["result"] != nil)
        }

        func transcribe(_ id: Any, _ file: URL, progress: Any? = nil) throws {
            var params: Object = ["name": "transcribe_file", "arguments": ["path": file.path]]
            if let progress { params["_meta"] = ["progressToken": progress] }
            try send(["id": id, "method": "tools/call", "params": params])
        }

        func cancel(_ id: Any) throws {
            try send(["method": "notifications/cancelled", "params": ["requestId": id]])
        }

        func transcript(_ id: Any, _ file: URL) async throws {
            let reply = try await reply()
            #expect(same(reply["id"], id), "\(reply)")
            let content = (reply["result"] as? Object)?["content"] as? [Object]
            #expect(content?.first?["text"] as? String == "Transcript of \(file.lastPathComponent)", "\(reply)")
        }

        private func same(_ lhs: Any?, _ rhs: Any) -> Bool {
            (lhs as? NSObject)?.isEqual(rhs) == true
        }
    }

    private func file(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("fixture".utf8).write(to: url)
        return url
    }

    private func startLoop(failingOn marker: String? = nil) async throws -> Loop {
        let loop = Loop(self, failingOn: marker)
        try loop.send(["id": "start", "method": "initialize", "params": handshake])
        _ = try await loop.reply()
        try loop.send(["method": "notifications/initialized"])
        return loop
    }

    @Test func answersPingWhileTranscribing() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try await loop.ping(2)
        try loop.send(["id": 3, "method": "tools/list"])
        #expect(try await loop.reply()["result"] != nil)
        held.finish()
        try await loop.transcript(1, audio)
        loop.closeInput()
        #expect(await loop.status.value == 0)
    }

    @Test func cancellingARunningTranscriptionStopsItWithoutAReply() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.cancel(1)
        #expect(await held.wasCancelled() == true)
        try await loop.ping(2)
        let next = try file("next.wav")
        try loop.transcribe(3, next)
        try await loop.hold().finish()
        try await loop.transcript(3, next)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test func cancellingAWaitingTranscriptionNeverStartsIt() async throws {
        let loop = try await startLoop()
        let second = try file("second.wav")
        let third = try file("third.wav")
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.transcribe(2, second)
        try loop.transcribe(3, third)
        try loop.cancel(2)
        try await loop.ping(4)
        held.finish()
        try await loop.transcript(1, audio)
        let last = try await loop.hold()
        #expect(last.name == third.lastPathComponent)
        last.finish()
        try await loop.transcript(3, third)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
        #expect(transcribed.map(\.lastPathComponent) == [audio.lastPathComponent, third.lastPathComponent])
    }

    @Test(arguments: [true, false])
    func stringAndNumberIDsAreDistinct(cancelString: Bool) async throws {
        let loop = try await startLoop()
        let second = try file("second.wav")
        try loop.transcribe(1, audio)
        let first = try await loop.hold()
        try loop.transcribe("1", second)
        try loop.cancel(cancelString ? "1" : 1)
        try await loop.ping(2)
        if cancelString {
            first.finish()
            try await loop.transcript(1, audio)
        } else {
            #expect(await first.wasCancelled() == true)
            try await loop.hold().finish()
            try await loop.transcript("1", second)
        }
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
        #expect(transcribed.count == (cancelString ? 1 : 2))
    }

    @Test func ignoresUnknownFinishedAndMalformedCancellations() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.cancel(99)
        try loop.cancel(true)
        try loop.cancel(["id": 1])
        try loop.send(["method": "notifications/cancelled"])
        try loop.send(["method": "notifications/cancelled", "params": [1]])
        try await loop.ping(2)
        held.finish()
        try await loop.transcript(1, audio)
        try loop.cancel(1)
        try await loop.ping(3)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test func refusesAnIDAlreadyInFlight() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.transcribe(1, audio)
        try loop.send(["id": 1, "method": "ping"])
        for _ in 0..<2 {
            let reply = try await loop.reply()
            #expect(reply["id"] as? Int == 1)
            #expect((reply["error"] as? Object)?["code"] as? Int == -32600)
        }
        held.finish()
        try await loop.transcript(1, audio)
        try await loop.ping(1)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
        #expect(transcribed.count == 1)
    }

    @Test func transcribesOneAtATimeInOrderAndFinishesAfterEndOfInput() async throws {
        let loop = try await startLoop()
        let second = try file("second.wav")
        try loop.transcribe(1, audio)
        try loop.transcribe(2, second)
        loop.closeInput()
        let first = try await loop.hold()
        #expect(first.name == audio.lastPathComponent)
        #expect(transcribed.count == 1)
        first.finish()
        try await loop.transcript(1, audio)
        let next = try await loop.hold()
        #expect(next.name == second.lastPathComponent)
        next.finish()
        try await loop.transcript(2, second)
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test(arguments: [true, false])
    func failedWriteOfALateReplyExitsWithAnIOError(inputEnded: Bool) async throws {
        let loop = try await startLoop(failingOn: "Transcript of")
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.transcribe(2, try file("second.wav"))
        try await loop.ping(3)
        let queued = try #require(server.transcriptions[NSNumber(value: 2)])
        // If the queued work runs after all, it returns at once and is counted.
        holds = nil
        if inputEnded { loop.closeInput() }
        held.finish()
        #expect(await loop.status.value == EX_IOERR)
        await loop.noMoreReplies()
        await queued.value
        #expect(transcribed.count == 1)
    }

    @Test func failedWriteCancelsTheRunningTranscription() async throws {
        let loop = try await startLoop(failingOn: #""id":2"#)
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.send(["id": 2, "method": "ping"])
        #expect(await loop.status.value == EX_IOERR)
        #expect(await held.wasCancelled() == true)
    }

    @Test func turningAutomationOffDuringARunWithholdsResults() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        try loop.transcribe(2, try file("second.wav"))
        try await loop.ping(3)
        enabled = false
        held.finish()
        for id in [1, 2] {
            let reply = try await loop.reply()
            #expect(reply["id"] as? Int == id)
            #expect((reply["error"] as? Object)?["code"] as? Int == -32001)
            #expect(reply["result"] == nil)
        }
        #expect(transcribed.count == 1)
        enabled = true
        try loop.send(["id": 4, "method": "tools/list"])
        #expect((try await loop.reply()["error"] as? Object)?["code"] as? Int == -32002)
        loop.closeInput()
        #expect(await loop.status.value == 0)
    }

    @Test func cancellingAfterAutomationIsTurnedOffStopsTheWorkWithoutAReply() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        enabled = false
        try loop.cancel(1)
        try loop.send(["id": 2, "method": "ping"])
        #expect(try await loop.reply()["id"] as? Int == 2)
        // Releases the work if the cancel was dropped, so that fails here instead of hanging.
        held.finish()
        #expect(await held.wasCancelled() == true)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test func refusesAnIDAlreadyInFlightAfterAutomationIsTurnedOff() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio)
        let held = try await loop.hold()
        enabled = false
        try loop.send(["id": 1, "method": "ping"])
        let refused = try await loop.reply()
        #expect((refused["error"] as? Object)?["code"] as? Int == -32600)
        held.finish()
        let original = try await loop.reply()
        #expect((original["error"] as? Object)?["code"] as? Int == -32001)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test func aLongTranscriptionReportsProgressToAClientThatAskedForItUntilTheReply() async throws {
        let loop = try await startLoop()
        try loop.transcribe(1, audio, progress: "take-1")
        let held = try await loop.hold()
        for count in 1...2 {
            try await loop.pause().yield()
            #expect(try await loop.progress() == "take-1 \(count) Transcribing")
        }
        let pending = try await loop.pause()
        held.finish()
        try await loop.transcript(1, audio)
        pending.yield()
        try await loop.ping(2)

        try loop.transcribe(3, audio)
        try await loop.hold().finish()
        try await loop.transcript(3, audio)
        #expect(pauses == 3, "A request without the credential gets no reports")
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test func aWaitingTranscriptionReportsItsOwnProgressAlsoAfterEndOfInput() async throws {
        let loop = try await startLoop()
        let second = try file("second.wav")
        try loop.transcribe(1, audio, progress: "first")
        try loop.transcribe(2, second, progress: 7)
        loop.closeInput()
        let held = try await loop.hold()
        var pending = [try await loop.pause(), try await loop.pause()]
        for count in 1...2 {
            var reports: Set<String> = []
            for pause in pending {
                pause.yield()
                reports.insert(try await loop.progress())
            }
            #expect(reports == ["first \(count) Transcribing", "7 \(count) Waiting"])
            pending = [try await loop.pause(), try await loop.pause()]
        }
        held.finish()
        try await loop.transcript(1, audio)
        let next = try await loop.hold()
        // One of these belongs to the answered request and must stay silent.
        pending.forEach { $0.yield() }
        #expect(try await loop.progress() == "7 3 Transcribing")
        next.finish()
        try await loop.transcript(2, second)
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
    }

    @Test func noProgressFollowsACancelWhileTheWorkIsStillStopping() async throws {
        stubborn = true
        let loop = try await startLoop()
        try loop.transcribe(1, audio, progress: "take-1")
        let held = try await loop.hold()
        let pending = try await loop.pause()
        try loop.cancel(1)
        try await loop.ping(2)
        pending.yield()
        try await loop.ping(3)
        held.finish()
        #expect(await held.wasCancelled() == true)
        loop.closeInput()
        #expect(await loop.status.value == 0)
        await loop.noMoreReplies()
        #expect(pauses == 1)
    }

    @Test(arguments: [true, false])
    func failedProgressWriteExitsWithAnIOErrorWithoutWaitingForTheWork(inputEnded: Bool) async throws {
        stubborn = true
        let loop = try await startLoop(failingOn: "progressToken")
        try loop.transcribe(1, audio, progress: "take-1")
        let held = try await loop.hold()
        let pending = try await loop.pause()
        if inputEnded { loop.closeInput() }
        pending.yield()
        #expect(await loop.status.value == EX_IOERR)
        held.finish()
        #expect(await held.wasCancelled() == true)
        await loop.noMoreReplies()
    }
}
