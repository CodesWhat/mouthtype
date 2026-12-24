import CoreFoundation
import Darwin
import Foundation
import MouthtypeCore

@MainActor
public final class MCPServer {
    private typealias Object = [String: Any]
    private enum Phase { case fresh, initializing, ready }
    private var phase = Phase.fresh
    /// Transcriptions accepted and not yet finished, by request ID. A string ID never equals a number.
    private(set) var transcriptions: [NSObject: Task<Void, Never>] = [:]
    private let enabled: () -> Bool
    private let store: () throws -> TranscriptStore
    private let vocabulary: () -> FileVocabulary
    private let transcribe: (URL) async throws -> String
    private let progressPause: @MainActor () async throws -> Void

    init(
        enabled: @escaping () -> Bool, store: @escaping () throws -> TranscriptStore,
        vocabulary: @escaping () -> FileVocabulary, transcribe: @escaping (URL) async throws -> String,
        progressPause: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    ) {
        self.enabled = enabled
        self.store = store
        self.vocabulary = vocabulary
        self.transcribe = transcribe
        self.progressPause = progressPause
    }

    public static func run() async -> Int32 {
        guard CommandLine.arguments.count == 2 else { return EX_USAGE }
        // A client that closes the pipe should surface as a failed write, not kill the process.
        signal(SIGPIPE, SIG_IGN)
        // Reserve the original pipe for JSON-RPC. Speech libraries can print during model preparation.
        let descriptor = dup(STDOUT_FILENO)
        guard descriptor >= 0 else { return EX_IOERR }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else { return EX_IOERR }
        let server = MCPServer(
            enabled: {
                let domain = (Bundle.main.bundleIdentifier ?? "com.codeswhat.mouthtype") as CFString
                CFPreferencesAppSynchronize(domain)
                return CFPreferencesGetAppBooleanValue(AutomationRouter.enabledKey as CFString, domain, nil)
            },
            store: { try TranscriptStore() }, vocabulary: { FileVocabulary() },
            transcribe: { url in
                let result = try await FileTranscriptionCommand.transcribe(url, speakers: false)
                return result.transcription.text
            })
        let (lines, input) = AsyncStream.makeStream(of: String.self)
        // readLine() blocks, so it gets its own thread instead of the main actor or the shared pool.
        Thread.detachNewThread {
            while let line = readLine() { input.yield(line) }
            input.finish()
        }
        return await server.serve(lines) { try output.write(contentsOf: Data($0.utf8)) }
    }

    /// Answers lines as they arrive. Transcriptions run one at a time beside the loop, so a long one
    /// doesn't hold up `ping` or `notifications/cancelled`.
    func serve(_ lines: AsyncStream<String>, write: @escaping (String) throws -> Void) async -> Int32 {
        var status: Int32 = 0
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        var reader: Task<Void, Never>?
        var last: Task<Void, Never>?
        func send(_ reply: String?) {
            guard status == 0, let reply else { return }
            do { try write(reply + "\n") } catch {
                status = EX_IOERR
                reader?.cancel()
                transcriptions.values.forEach { $0.cancel() }
                // Nobody is left to answer, so don't wait for cancelled work to stop.
                finish.finish()
            }
        }
        reader = Task {
            for await line in lines {
                switch receive(line) {
                case .reply(let reply): send(reply)
                case .transcription(let id, let progressID, let run):
                    let previous = last
                    var started = false
                    // A long file, or the wait behind one, can outlast a client's request timeout. A client that sent a
                    // progress credential hears from the server until its reply, which restarts that timeout where allowed.
                    let progress = progressID.map { progressID in
                        Task {
                            var count = 0
                            // Cancelled work can be slow to stop, and a pause can end just as the reply goes out.
                            while (try? await progressPause()) != nil, !Task.isCancelled, transcriptions[id]?.isCancelled == false {
                                count += 1
                                send(Self.progress(progressID, count, started ? "Transcribing" : "Waiting"))
                            }
                        }
                    }
                    last = Task {
                        await previous?.value
                        started = true
                        let reply = Task.isCancelled ? nil : await run()
                        progress?.cancel()
                        transcriptions[id] = nil
                        if !Task.isCancelled { send(reply) }
                    }
                    transcriptions[id] = last
                }
                if status != 0 { break }
            }
            // End of input: finish what was accepted.
            await last?.value
            finish.finish()
        }
        for await _ in finished {}
        return status
    }

    private enum Tool: String, CaseIterable {
        case search = "search_history"
        case last = "last_take"
        case spelling = "add_spelling"
        case file = "transcribe_file"

        var fields: [String: String] {
            switch self {
            case .search: ["query": "Words to find in saved takes"]
            case .last: [:]
            case .spelling: ["heard": "Phrase as heard", "written": "Correct spelling"]
            case .file: ["path": "Absolute path to a local audio or video file"]
            }
        }

        var description: String {
            switch self {
            case .search: "Search up to 20 matching saved transcripts, newest first."
            case .last: "Read the last delivered take still in history."
            case .spelling: "Add a saved spelling without replacing an existing entry."
            case .file: "Transcribe a local audio or video file without saving it in history."
            }
        }

        var definition: Object {
            let schema: Object = [
                "type": "object", "additionalProperties": false, "required": fields.keys.sorted(),
                "properties": fields.mapValues { ["type": "string", "description": $0] },
            ]
            return ["name": rawValue, "description": description, "inputSchema": schema]
        }
    }

    private func call(_ tool: Tool, arguments: [String: String]) throws -> String {
        switch tool {
        case .search:
            guard let query = arguments["query"] else { throw CocoaError(.coderValueNotFound) }
            let takes = try store().recentTakes(limit: 20, query: query)
            let texts = takes.compactMap(\.finalText)
            return texts.isEmpty ? "No matching takes." : texts.joined(separator: "\n\n")
        case .last:
            return try store().lastTranscript() ?? "No saved take."
        case .spelling:
            guard let heard = arguments["heard"], let written = arguments["written"] else { throw CocoaError(.coderValueNotFound) }
            try vocabulary().save(original: nil, rule: DictionaryRule(heard: heard, written: written))
            return "Spelling added."
        case .file:
            throw CocoaError(.featureUnsupported)  // `transcribeFile` runs this one.
        }
    }

    private func transcribeFile(_ arguments: [String: String]) async throws -> String {
        guard let path = arguments["path"], path.hasPrefix("/"), !path.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
        let url = try FileTranscriptionCommand.Options(["--", path]).inputURL()
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        return try await transcribe(url)
    }

    private enum Incoming {
        case reply(String?)
        case transcription(id: NSObject, progressID: Any?, run: () async -> String?)
    }

    func respond(to line: String) async -> String? {
        switch receive(line) {
        case .reply(let reply): reply
        case .transcription(_, _, let run): await run()
        }
    }

    private static func requestID(_ value: Any?) -> NSObject? {
        if let string = value as? NSString { return string }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    private static func message(_ id: Any, _ key: String, _ value: Object) -> String? {
        let message: Object = ["jsonrpc": "2.0", "id": id, key: value]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func progress(_ progressID: Any, _ count: Int, _ text: String) -> String? {
        let message: Object = [
            "jsonrpc": "2.0", "method": "notifications/progress",
            "params": ["progressToken": progressID, "progress": count, "message": text],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func failure(_ id: Any, _ code: Int, _ text: String) -> String? {
        message(id, "error", ["code": code, "message": text])
    }

    private func disabled(_ id: Any) -> String? {
        phase = .fresh
        return Self.failure(id, -32001, "Mouthtype automation is off.")
    }

    private func result(_ id: Any, _ tool: Tool, _ outcome: Result<String, Error>) -> String? {
        guard enabled() else { return disabled(id) }
        let text: String
        let failed: Bool
        switch outcome {
        case .success(let value):
            text = value
            failed = false
        case .failure:
            text = tool == .spelling ? "Could not add spelling. Check for a duplicate or invalid entry." : "Could not complete the requested operation."
            failed = true
        }
        return Self.message(id, "result", ["content": [["type": "text", "text": text]], "isError": failed])
    }

    /// Handles one line. Everything is answered here except `transcribe_file`, which is returned to run.
    private func receive(_ line: String) -> Incoming {
        var id: Any = NSNull()
        func reply(_ key: String, _ value: Object) -> Incoming { .reply(Self.message(id, key, value)) }
        func error(_ code: Int, _ message: String) -> Incoming { .reply(Self.failure(id, code, message)) }
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) else {
            return error(-32700, "Parse error")
        }
        guard let request = json as? Object, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else {
            return error(-32600, "Invalid request")
        }
        var requestID: NSObject?
        if let supplied = request["id"] {
            guard let valid = Self.requestID(supplied) else { return error(-32600, "Invalid request ID") }
            requestID = valid
            id = valid
        }
        // Cancelling only stops work, so it applies even once automation has been turned off.
        if requestID == nil, method == "notifications/cancelled",
            let target = Self.requestID((request["params"] as? Object)?["requestId"])
        {
            transcriptions[target]?.cancel()
        }
        // Ahead of the switch, so a reused ID is never answered as if it were the request in flight.
        if let requestID, transcriptions[requestID] != nil { return error(-32600, "Request ID already in use") }
        guard enabled() else {
            phase = .fresh
            return requestID == nil ? .reply(nil) : .reply(disabled(id))
        }
        guard let requestID else {
            if method == "notifications/initialized", phase == .initializing { phase = .ready }
            return .reply(nil)
        }
        guard let params = (request["params"] ?? Object()) as? Object else { return error(-32602, "Invalid parameters") }
        if method == "ping" { return reply("result", [:]) }
        if method == "initialize" {
            guard phase == .fresh else { return error(-32600, "Already initialized") }
            guard let requested = params["protocolVersion"] as? String, params["capabilities"] is Object, params["clientInfo"] is Object else {
                return error(-32602, "Invalid initialization parameters")
            }
            let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            phase = .initializing
            return reply(
                "result",
                [
                    "protocolVersion": versions.contains(requested) ? requested : versions[0],
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": "mouthtype", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"],
                ])
        }
        guard phase == .ready else { return error(-32002, "Initialize the client first.") }
        if method == "tools/list" { return reply("result", ["tools": Tool.allCases.map(\.definition)]) }
        guard method == "tools/call" else { return error(-32601, "Method not found") }
        guard let name = params["name"] as? String, let tool = Tool(rawValue: name),
            let arguments = (params["arguments"] ?? Object()) as? [String: String],
            Set(arguments.keys) == Set(tool.fields.keys),
            arguments.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return error(-32602, "Unknown tool or invalid arguments") }
        guard tool == .file else { return .reply(result(id, tool, Result { try call(tool, arguments: arguments) })) }
        // The same rule as a request ID: a string or a number, not a boolean.
        let progressID = Self.requestID((params["_meta"] as? Object)?["progressToken"])
        return .transcription(id: requestID, progressID: progressID) { [id] in
            // It may have waited behind another transcription.
            guard self.enabled() else { return self.disabled(id) }
            do {
                return self.result(id, tool, .success(try await self.transcribeFile(arguments)))
            } catch {
                return self.result(id, tool, .failure(error))
            }
        }
    }
}
