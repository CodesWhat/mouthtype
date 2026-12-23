import CoreFoundation
import Darwin
import Foundation
import MouthtypeCore

@MainActor
public final class MCPServer {
    private typealias Object = [String: Any]
    private enum Phase { case fresh, initializing, ready }
    private var phase = Phase.fresh
    private let enabled: () -> Bool
    private let store: () throws -> TranscriptStore
    private let vocabulary: () -> FileVocabulary
    private let transcribe: (URL) async throws -> String

    init(
        enabled: @escaping () -> Bool, store: @escaping () throws -> TranscriptStore,
        vocabulary: @escaping () -> FileVocabulary, transcribe: @escaping (URL) async throws -> String
    ) {
        self.enabled = enabled
        self.store = store
        self.vocabulary = vocabulary
        self.transcribe = transcribe
    }

    public static func run() async -> Int32 {
        guard CommandLine.arguments.count == 2 else { return EX_USAGE }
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
        while let line = readLine() {
            guard let reply = await server.respond(to: line) else { continue }
            do { try output.write(contentsOf: Data((reply + "\n").utf8)) } catch { return EX_IOERR }
        }
        return 0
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
            case .file: ["path": "Absolute path to a local audio file"]
            }
        }

        var description: String {
            switch self {
            case .search: "Search up to 20 matching saved transcripts, newest first."
            case .last: "Read the last delivered take still in history."
            case .spelling: "Add a saved spelling without replacing an existing entry."
            case .file: "Transcribe a local audio file without saving it in history."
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

    private func call(_ tool: Tool, arguments: [String: String]) async throws -> String {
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
            guard let path = arguments["path"], path.hasPrefix("/"), !path.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
            let url = try FileTranscriptionCommand.Options(["--", path]).inputURL()
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
            return try await transcribe(url)
        }
    }

    func respond(to line: String) async -> String? {
        var id: Any = NSNull()
        func reply(_ key: String, _ value: Object) -> String? {
            let message: Object = ["jsonrpc": "2.0", "id": id, key: value]
            guard let data = try? JSONSerialization.data(withJSONObject: message) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        func error(_ code: Int, _ message: String) -> String? {
            reply("error", ["code": code, "message": message])
        }
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) else {
            return error(-32700, "Parse error")
        }
        guard let request = json as? Object, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else {
            return error(-32600, "Invalid request")
        }
        if let supplied = request["id"] {
            guard supplied is String || (supplied is NSNumber && CFGetTypeID(supplied as CFTypeRef) != CFBooleanGetTypeID()) else {
                return error(-32600, "Invalid request ID")
            }
            id = supplied
        }
        guard enabled() else {
            phase = .fresh
            return request["id"] == nil ? nil : error(-32001, "Mouthtype automation is off.")
        }
        guard request["id"] != nil else {
            if method == "notifications/initialized", phase == .initializing { phase = .ready }
            return nil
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
        let text: String
        let failed: Bool
        do {
            text = try await call(tool, arguments: arguments)
            failed = false
        } catch {
            text = tool == .spelling ? "Could not add spelling. Check for a duplicate or invalid entry." : "Could not complete the requested operation."
            failed = true
        }
        guard enabled() else {
            phase = .fresh
            return error(-32001, "Mouthtype automation is off.")
        }
        return reply("result", ["content": [["type": "text", "text": text]], "isError": failed])
    }
}
