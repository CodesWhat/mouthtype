import Foundation
import HuggingFace
import MLX
import MLXLLM
import MLXLMCommon
import MouthtypeCore
import Tokenizers

/// A local model the `clean` and `language-cleanup` commands can load from disk without the network.
protocol LocalBenchCleaner: MeasuredCleaner {
    var isDownloaded: Bool { get }
    func load() async throws
}

extension MLXCleaner: LocalBenchCleaner {}

/// The app's cleaners plus the bench-only candidates. Nothing added here is in `CleanerCatalog`, so the app is untouched.
enum BenchCleaners {
    static let extraIDs = [Cleanup1Cleaner.cleanerID]

    static func make(id: String) throws -> any MeasuredCleaner {
        id == Cleanup1Cleaner.cleanerID ? Cleanup1Cleaner() : try CleanerCatalog.make(id: id)
    }
}

/// Spokenly Cleanup 1 (Qwen3 0.6B fine-tune, Apache-2.0, 16-bit safetensors) in the raw prompt format of its model card:
/// `key: value` lines, then `out:`. It takes no system prompt, chat markup or vocabulary.
actor Cleanup1Cleaner: LocalBenchCleaner {
    static let cleanerID = "spokenly-cleanup-1"
    static let repo = "spokenly/cleanup-1"
    /// The `main` commit on 2026-12-23.
    static let revision = "cd95b5028cefd3a8cee4cefb4cdf159c88676f91"
    static let files = ["config.json", "generation_config.json", "model.safetensors", "model.safetensors.index.json", "tokenizer.json", "tokenizer_config.json"]

    nonisolated let id = Cleanup1Cleaner.cleanerID
    nonisolated let displayName = "Spokenly Cleanup 1 (16-bit, native prompt)"
    nonisolated let usesSharedPrompt = false
    nonisolated let usesNativeControls = true
    nonisolated let license: String? = "Apache 2.0 with a NOTICE that asks for the name \"Spokenly Cleanup 1 by Spokenly\""
    nonisolated var modelDirectory: URL? {
        Repo.ID(rawValue: Self.repo).map { HubCache.default.repoDirectory(repo: $0, kind: .model) }
    }
    private var container: ModelContainer?

    static func prompt(_ transcript: String, context: CleanupContext) -> String {
        let lines = [("app", context.appName), ("before", context.before), ("after", context.after), ("text", transcript)]
        return lines.compactMap { key, value in value.map { "\(key): \($0)\n" } }.joined() + "out:"
    }

    private nonisolated var snapshot: URL? {
        guard let repo = Repo.ID(rawValue: Self.repo),
            let url = try? HubCache.default.snapshotPath(repo: repo, kind: .model, commitHash: Self.revision),
            Self.files.allSatisfy({ FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) })
        else { return nil }
        return url
    }

    nonisolated var isDownloaded: Bool { snapshot != nil }

    func load() async throws {
        if container != nil { return }
        guard let snapshot else { throw CleanerError.unavailable(reason: "\(Self.repo) is not downloaded") }
        container = try await LLMModelFactory.shared.loadContainer(from: snapshot, using: BenchTokenizerLoader())
    }

    func prepareMeasured() async throws -> PrepareTimings {
        if container != nil { return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false) }
        let clock = ContinuousClock()
        let alreadyPresent = isDownloaded
        let downloadTime = try await clock.measure {
            guard !alreadyPresent else { return }
            guard let repo = Repo.ID(rawValue: Self.repo) else { throw CleanerError.failed("Invalid repository id") }
            _ = try await HubClient(cache: .default).downloadSnapshot(of: repo, revision: Self.revision, matching: Self.files)
        }
        let loadTime = try await clock.measure { try await load() }
        _ = try? await cleanMeasured("warm up the model before the first take", context: CleanupContext())
        return PrepareTimings(
            downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds, loadSeconds: loadTime.seconds, downloaded: !alreadyPresent)
    }

    func cleanMeasured(_ transcript: String, context: CleanupContext) async throws -> CleanupResult {
        guard let container else { throw CleanerError.notPrepared(id: id) }
        if context.transform != nil || context.voiceEdit != nil {
            throw CleanerError.unavailable(reason: "\(displayName) only cleans dictation.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        try Task.checkCancellation()
        let prompt = Self.prompt(transcript, context: context)
        let (promptIDs, inputCount) = await container.perform { model in
            (model.tokenizer.encode(text: prompt, addSpecialTokens: false), model.tokenizer.encode(text: transcript, addSpecialTokens: false).count)
        }
        // The same output cap the app's MLX cleaners use.
        let maxTokens = max(TextMetrics.wordCount(transcript) * 3 + 48, inputCount * 2 + 64)
        let stream = try await container.generate(
            input: LMInput(tokens: MLXArray(promptIDs)), parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0))
        var text = ""
        var firstOutput: Double?
        var info: GenerateCompletionInfo?
        for await event in stream {
            switch event {
            case let .chunk(chunk):
                text += chunk
                if firstOutput == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    firstOutput = (clock.now - start).seconds
                }
            case let .info(completion):
                info = completion
            default:
                break
            }
        }
        try Task.checkCancellation()
        let total = (clock.now - start).seconds
        if info?.stopReason == .length { throw CleanerError.outputTruncated }
        return CleanupResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines), firstOutputSeconds: firstOutput ?? total, totalSeconds: total,
            outputTokens: info?.generationTokenCount, generationSeconds: info?.generateTime)
    }
}

private struct BenchTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        BenchTokenizer(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct BenchTokenizer: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
