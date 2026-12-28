import CryptoKit
import Darwin
import Foundation
import MouthtypeCore

/// Keeps one prepared engine between requests, and makes another only when the language picks a different one.
actor LocalAPIEngine {
    private let make: @Sendable (String) throws -> any Transcriber
    private var kept: (any Transcriber)?

    init(make: @escaping @Sendable (String) throws -> any Transcriber = { try EngineCatalog.make(id: $0) }) {
        self.make = make
    }

    func engine(id: String) throws -> any Transcriber {
        if let kept, kept.id == id { return kept }
        // Let the old model go before the next one loads.
        kept = nil
        let engine = try make(id)
        kept = engine
        return engine
    }
}

/// `mouthtype serve`: the local, OpenAI-compatible transcription API, in the foreground until Ctrl-C.
public enum LocalAPICommand {
    static let usage = "Usage: mouthtype serve [--port 8787]"
    static let keyVariable = "MOUTHTYPE_API_KEY"
    static let defaultPort: UInt16 = 8787
    static let minimumKeyLength = 16

    struct UsageError: Error, Equatable {
        let message: String
    }

    static func port(_ arguments: [String]) throws -> UInt16 {
        if arguments.isEmpty { return defaultPort }
        guard arguments.count == 2, arguments[0] == "--port" else { throw UsageError(message: "Only --port can be set.") }
        guard let port = UInt16(arguments[1]), port > 0 else { throw UsageError(message: "Choose a port from 1 to 65535.") }
        return port
    }

    /// The key from the environment, or a new one for this run. It is never an argument, which other processes can read.
    static func key(_ environment: [String: String]) throws -> (value: String, generated: Bool) {
        if let supplied = environment[keyVariable], !supplied.isEmpty {
            guard supplied.utf8.count >= minimumKeyLength, supplied.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
                throw UsageError(message: "\(keyVariable) must be at least \(minimumKeyLength) letters, digits or symbols, with no spaces.")
            }
            return (supplied, false)
        }
        let random = SymmetricKey(size: .bits256).withUnsafeBytes { DigestHex.string($0) }
        return (random, true)
    }

    public static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--help"] || arguments == ["-h"] {
            print(usage)
            return 0
        }
        let requested: UInt16
        do {
            requested = try port(arguments)
        } catch {
            report(usageFailure(error))
            return EX_USAGE
        }
        // A client that hangs up should surface as a failed send, not kill the server.
        signal(SIGPIPE, SIG_IGN)
        let (stop, stopped) = AsyncStream.makeStream(of: Void.self)
        // Closing the terminal sends SIGHUP, and an upload in progress shouldn't outlive that either.
        let sources = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { stopped.yield() }
            source.resume()
            return source
        }
        defer { sources.forEach { $0.cancel() } }
        // Speech libraries can print while they work, so nothing on stdout is kept.
        let discard = Darwin.open("/dev/null", O_WRONLY)
        if discard >= 0 {
            dup2(discard, STDOUT_FILENO)
            close(discard)
        }

        let engine = LocalAPIEngine()
        return await serve(
            port: requested, environment: ProcessInfo.processInfo.environment, stop: stop,
            enabled: { AutomationRouter.enabledOutsideApp() }, model: { languageSetting().speechEngineID },
            transcribe: { url, chosen in
                let language = chosen.map(DictationLanguageRequest.explicit) ?? languageSetting()
                let prepared = try await engine.engine(id: language.speechEngineID)
                let result = try await FileTranscriptionCommand.transcribe(url, speakers: false, language: language, engine: prepared)
                return LocalAPITranscript(result: result, language: language)
            },
            report: report)
    }

    private static func report(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    private static func usageFailure(_ error: any Error) -> String {
        "mouthtype: " + ((error as? UsageError)?.message ?? "Invalid arguments.") + "\n" + usage
    }

    private static func languageSetting() -> DictationLanguageRequest {
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        return DictationLanguageSetting.load().request()
    }

    /// The command with its surroundings passed in. It returns once `stop` yields. Port 0 takes any free port.
    static func serve(
        port requested: UInt16, environment: [String: String], stop: AsyncStream<Void>,
        folderParent: URL = FileManager.default.temporaryDirectory,
        enabled: @escaping @Sendable () -> Bool, model: @escaping @Sendable () -> String,
        transcribe: @escaping LocalAPITranscriber, openFiles: (Int) -> Int = { LocalAPIOpenFiles.raise(to: $0) },
        listening: (LocalAPIServer, UInt16) async -> Void = { _, _ in },
        report: (String) -> Void
    ) async -> Int32 {
        let key: (value: String, generated: Bool)
        do {
            key = try self.key(environment)
        } catch {
            report(usageFailure(error))
            return EX_USAGE
        }
        let folder: LocalAPIFolder
        do {
            folder = try LocalAPIFolder(in: folderParent)
        } catch {
            report("mouthtype: Could not make a private temporary folder.")
            return 1
        }
        defer { folder.remove() }
        let router = LocalAPIRouter(key: key.value, enabled: enabled, model: model)
        var limits = LocalAPIServer.Limits()
        let allowed = openFiles(LocalAPIOpenFiles.needed(strangers: limits.strangers, connections: limits.connections))
        limits.strangers = LocalAPIOpenFiles.strangers(openFiles: allowed, wanted: limits.strangers, connections: limits.connections)
        let server = LocalAPIServer(router: router, folder: folder.url, limits: limits, transcribe: transcribe)
        let bound: UInt16
        do {
            bound = try await server.start(port: requested)
        } catch {
            report("mouthtype: Port \(requested) isn't available. Choose another with --port.")
            return 1
        }
        report("Listening on http://127.0.0.1:\(bound)/v1. Press Ctrl-C to stop.")
        if key.generated {
            report("API key for this run: \(key.value)")
        } else {
            report("Using the API key from \(keyVariable).")
        }
        await listening(server, bound)
        let failed = await failsFirst(server.failures, stop: stop)
        await server.stop()
        if failed { report("mouthtype: The server stopped listening.") }
        return failed ? 1 : 0
    }

    /// Waits for the server to fail or to be told to stop, whichever comes first.
    private static func failsFirst(_ failures: AsyncStream<Void>, stop: AsyncStream<Void>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stop { break }
                return false
            }
            group.addTask {
                for await _ in failures { break }
                return true
            }
            let failed = await group.next() ?? false
            group.cancelAll()
            return failed
        }
    }
}
