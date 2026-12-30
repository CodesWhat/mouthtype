import Foundation
import MLX
import MLXLLM
import MLXLMCommon

/// A local instruction model run through mlx-swift-lm.
public actor MLXCleaner: MeasuredCleaner {
    public enum PromptFormat: Sendable, Equatable {
        /// The shared cleanup system prompt, with the transcript in a user turn.
        case shared
        /// Superwhisper S1-mini's native format: its fixed system prompt, a control line, thinking disabled.
        case s1Mini
    }

    public struct Spec: Sendable {
        public let id: String
        public let displayName: String
        public let repo: String
        /// Exact 40-hex Hugging Face commit this model is pinned to, never a moving ref like main.
        public let revision: String
        public let quantization: String
        public let promptFormat: PromptFormat
        public let license: String?
        /// Size of the snapshot on disk, to show before a download.
        public var downloadSizeMB: Int = 0
        /// Passes `enable_thinking: false` to the chat template on the shared prompt, for models that reason by default.
        public var disablesThinking: Bool = false
    }

    public nonisolated let id: String
    public nonisolated let displayName: String
    public nonisolated let modelDirectory: URL?
    public nonisolated let usesSharedPrompt: Bool
    public nonisolated var usesNativeControls: Bool { spec.promptFormat == .s1Mini }
    public nonisolated let license: String?
    public nonisolated let spec: Spec

    private var container: ModelContainer?
    private let prefixCaches = PrefixCaches()
    /// Token IDs of the shared part of recent prompts, so a repeated context doesn't template and tokenize it again.
    private var promptTokens = PromptTokenMemo()
    private let downloadSource: any Downloader

    init(spec: Spec, downloadSource: any Downloader = HubDownloader()) {
        self.downloadSource = downloadSource
        self.spec = spec
        id = spec.id
        displayName = spec.displayName
        license = spec.license
        usesSharedPrompt = spec.promptFormat == .shared
        modelDirectory = HubDownloader.cacheDirectory(for: spec.repo)
    }

    public nonisolated var isDownloaded: Bool { HubDownloader.isCached(id: spec.repo, revision: spec.revision) }

    /// The commit of the cached snapshot.
    public nonisolated var revision: String? { HubDownloader.cachedRevision(id: spec.repo, revision: spec.revision) }

    /// The registry configuration for the repo, with its revision set to the pinned commit.
    private var pinnedConfiguration: ModelConfiguration {
        var configuration = LLMModelFactory.shared.configuration(id: spec.repo)
        configuration.id = .id(spec.repo, revision: spec.revision)
        return configuration
    }

    /// Fetches the snapshot from Hugging Face. A partial download resumes where it stopped.
    public func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await downloadReporting(report: { progress($0.fraction) })
    }

    /// The same download with byte progress. The Hub client's aggregate `Progress` is weighted by file size, so its units
    /// are bytes when the repo tree declared sizes and file counts when it didn't.
    public func downloadReporting(report: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        let configuration = pinnedConfiguration
        let known = Int64(spec.downloadSizeMB) * 1_000_000
        _ = try await resolve(
            configuration: configuration, from: downloadSource, useLatest: true,
            progressHandler: {
                report(
                    ModelDownloadProgress(
                        hubCompletedUnits: $0.completedUnitCount, hubTotalUnits: $0.totalUnitCount, knownTotalBytes: known))
            })
    }

    /// After a cancelled download, deletes the partial snapshot. A complete one is left alone.
    public nonisolated func discardPartialDownload() {
        guard !isDownloaded, let directory = modelDirectory, HubDownloader.isCommitHash(spec.revision) else { return }
        HubDownloader.discardPartialSnapshot(repoDirectory: directory, commit: spec.revision)
    }

    /// Loads a downloaded snapshot into memory without touching the network.
    public func load() async throws {
        if container != nil { return }
        let downloader = HubDownloader(offline: true)
        let configuration = pinnedConfiguration
        container = try await LLMModelFactory.shared.loadContainer(
            from: downloader, using: TransformersTokenizerLoader(), configuration: configuration)
    }

    /// One generation of the real prompt shape for the benchmark's prepare step, which loads the model itself. The app
    /// warms up after `load()` in `CleanerHost`. Without it the first take pays for kernel compilation and for building
    /// the shared-prefix cache (about 0.5 s extra on Gemma). A failure here is harmless.
    private func warmUp() async {
        _ = try? await cleanMeasured("warm up the model before the first take", context: CleanupContext())
    }

    /// Drops the weights and returns MLX's buffer cache, so the memory goes back to the system.
    public func unload() {
        container = nil
        prefixCaches.clear()
        promptTokens.clear()
        Memory.clearCache()
    }

    public func prepareMeasured() async throws -> PrepareTimings {
        if container != nil {
            return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false)
        }
        let clock = ContinuousClock()
        let alreadyPresent = HubDownloader.isCached(id: spec.repo, revision: spec.revision)
        let downloader = HubDownloader()
        let configuration = pinnedConfiguration

        let downloadTime = try await clock.measure {
            _ = try await resolve(configuration: configuration, from: downloader, useLatest: false, progressHandler: { _ in })
        }
        var loaded: ModelContainer?
        let loadTime = try await clock.measure {
            loaded = try await LLMModelFactory.shared.loadContainer(
                from: downloader, using: TransformersTokenizerLoader(), configuration: configuration)
        }
        container = loaded
        await warmUp()
        return PrepareTimings(
            downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds,
            loadSeconds: loadTime.seconds,
            downloaded: !alreadyPresent
        )
    }

    public func cleanMeasured(_ transcript: String, context: CleanupContext) async throws -> CleanupResult {
        guard let container else { throw CleanerError.notPrepared(id: id) }
        // The same prompt with an empty transcript and no nearby text: where it stops matching the real prompt marks
        // the end of the part every take shares.
        var stableContext = context
        stableContext.before = nil
        stableContext.after = nil

        let clock = ContinuousClock()
        let start = clock.now
        try Task.checkCancellation()
        let input = try await container.prepare(input: promptInput(transcript, context: context))
        // A voice edit's or a meeting's prompt carries a per-run nonce and ignores the transcript, so no part of it is shared with
        // a later take. An empty stable prefix keeps it from building a cache that would only push out a dictation one.
        let stableTokens =
            context.voiceEdit != nil || context.meetingNotes != nil ? [] : try await sharedTokens(for: stableContext, container: container)
        // The prompt up to the end of the vocabulary, before the app, tone and instruction lines. Another app, tone or
        // instruction set shares this much with it, so its KV state is kept as a checkpoint of its own.
        let vocabularyTokens: [Int]
        if let vocabularyContext = Self.vocabularyContext(stableContext, format: spec.promptFormat) {
            vocabularyTokens = try await sharedTokens(for: vocabularyContext, container: container)
        } else {
            vocabularyTokens = []
        }
        let prefixCaches = prefixCaches
        let (stream, generation) = try await container.perform(nonSendable: input) { model, prepared in
            try Task.checkCancellation()
            let inputTokens = model.tokenizer.encode(text: transcript, addSpecialTokens: false).count
            let parameters = GenerateParameters(
                maxTokens: context.meetingNotes?.maxOutputTokens
                    ?? CleanupLimits.maxOutputTokens(for: transcript, inputTokens: inputTokens), temperature: 0)
            let iterator = try Self.makeIterator(
                prepared: prepared, stableTokens: stableTokens, vocabularyTokens: vocabularyTokens, model: model.model, parameters: parameters,
                caches: prefixCaches)
            return generateTask(
                promptTokenCount: prepared.text.tokens.size,
                modelConfiguration: model.configuration, tokenizer: model.tokenizer, iterator: iterator,
                toolCallPolicy: parameters.toolCallPolicy)
        }

        var text = ""
        var firstOutput: Double?
        var info: GenerateCompletionInfo?
        var truncated = false
        try await withTaskCancellationHandler {
            for await event in stream {
                switch event {
                case let .chunk(chunk):
                    text += chunk
                    if firstOutput == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        firstOutput = (clock.now - start).seconds
                    }
                case let .info(completion):
                    info = completion
                    truncated = completion.stopReason == .length
                default:
                    break
                }
            }
            // Stream cancellation can finish the consumer before its producer settles GPU work.
            await generation.value
            try Task.checkCancellation()
        } onCancel: {
            generation.cancel()
        }
        let total = (clock.now - start).seconds
        let cleaned = try Self.finalize(
            text, input: transcript, transform: context.transform, truncated: truncated,
            voiceEdit: context.voiceEdit != nil || context.meetingNotes != nil)
        return CleanupResult(
            text: cleaned,
            firstOutputSeconds: firstOutput ?? total,
            totalSeconds: total,
            outputTokens: info?.generationTokenCount,
            generationSeconds: info?.generateTime
        )
    }

    /// The token IDs of the prompt for `context` with an empty transcript, from the memo when this context was seen
    /// before. The key is the whole context, so a changed dictionary, app, tone, language or cleanup mode misses.
    private func sharedTokens(for context: CleanupContext, container: ModelContainer) async throws -> [Int] {
        if let tokens = promptTokens.tokens(for: context) { return tokens }
        let tokens = try await container.prepare(input: promptInput("", context: context)).text.tokens.asArray(Int.self)
        promptTokens.store(tokens, for: context)
        return tokens
    }

    /// The context whose prompt ends where the vocabulary does: no app, tone or instruction lines. Nil when the prompt
    /// has no such boundary of its own (S1-mini, transforms, corrections-only) or it would equal `stable`.
    nonisolated static func vocabularyContext(_ stable: CleanupContext, format: PromptFormat) -> CleanupContext? {
        guard format == .shared, stable.transform == nil, stable.voiceEdit == nil, stable.meetingNotes == nil, !stable.correctionsOnly else {
            return nil
        }
        var context = stable
        context.appName = nil
        context.omitProfanity = false
        context.excited = false
        context.instructions = nil
        return context == stable ? nil : context
    }

    nonisolated func promptInput(_ transcript: String, context: CleanupContext) throws -> UserInput {
        let sharedContext: [String: any Sendable]? = spec.disablesThinking ? ["enable_thinking": false] : nil
        switch spec.promptFormat {
        case .shared where context.voiceEdit != nil:
            return UserInput(
                chat: [.system(context.voiceEdit!.system), .user(context.voiceEdit!.user)], additionalContext: sharedContext)
        case .s1Mini where context.voiceEdit != nil:
            throw CleanerError.unavailable(reason: "\(displayName) can't run voice edits.")
        case .shared where context.meetingNotes != nil:
            return UserInput(
                chat: [.system(context.meetingNotes!.system), .user(context.meetingNotes!.user)], additionalContext: sharedContext)
        case .s1Mini where context.meetingNotes != nil:
            throw CleanerError.unavailable(reason: "\(displayName) can't make meeting notes.")
        case .shared where context.transform != nil:
            return UserInput(
                chat: [.system(context.transform!.systemPrompt()), .user(TextTransform.userMessage(transcript))],
                additionalContext: sharedContext)
        case .s1Mini where context.transform != nil:
            throw CleanerError.unavailable(reason: "\(displayName) can't run text transforms.")
        case .shared:
            return UserInput(
                chat: [.system(CleanupPrompt.system(for: context)), .user(CleanupPrompt.user(transcript, context: context))],
                additionalContext: sharedContext)
        case .s1Mini:
            return UserInput(
                chat: [.system(S1MiniPrompt.system), .user(S1MiniPrompt.user(transcript, controls: context.s1Controls))],
                additionalContext: ["enable_thinking": false])
        }
    }

    /// Fewer tokens than this aren't worth a cache of their own.
    static let minimumPrefixTokens = 16

    /// Builds the generator for a take, starting from a cached prefix when the prompt shares one. The system prompt and
    /// the dictionary text ahead of the transcript are the same every take, so their KV state is computed once and each
    /// take prefills only what comes after. Two checkpoints are kept: the end of the vocabulary, which another app or
    /// tone still shares, and the end of the whole stable prompt. A cache is only reused when its tokens are exactly the
    /// start of this prompt, so a changed dictionary, app or model just misses and builds a new one.
    static func makeIterator(
        prepared: LMInput, stableTokens: [Int], vocabularyTokens: [Int] = [], model: any LanguageModel,
        parameters: GenerateParameters, caches: PrefixCaches
    ) throws -> TokenIterator {
        guard prepared.text.mask == nil, prepared.image == nil, prepared.video == nil else {
            return try TokenIterator(input: prepared, model: model, parameters: parameters)
        }
        let tokens = prepared.text.tokens.asArray(Int.self)
        // At least one token has to be left to prefill, so the iterator has something to sample from.
        let boundaries = checkpointBoundaries(
            tokens: tokens, vocabularyTokens: vocabularyTokens, stableTokens: stableTokens)
        var warm = parameters
        warm.maxTokens = 1
        let best = try buildCheckpoints(
            tokens: tokens, boundaries: boundaries, caches: caches,
            newCache: { try model.newCache(parameters: parameters) },
            prefill: { extra, cache in
                // Constructing the iterator prefills `extra` into `cache`.
                _ = try TokenIterator(input: LMInput(tokens: MLXArray(extra)), model: model, cache: cache, parameters: warm)
            })
        guard let best else { return try TokenIterator(input: prepared, model: model, parameters: parameters) }
        let rest = LMInput(tokens: MLXArray(Array(tokens[best.tokens.count...])))
        return try TokenIterator(input: rest, model: model, cache: best.cache.map { $0.copy() }, parameters: parameters)
    }

    /// Where this prompt's KV state is worth keeping, ascending: the end of the vocabulary and the end of the stable
    /// prompt, each as far as it matches the real tokens, and never the whole prompt.
    static func checkpointBoundaries(tokens: [Int], vocabularyTokens: [Int], stableTokens: [Int]) -> [Int] {
        let limit = tokens.count - 1
        var boundaries: [Int] = []
        for shared in [vocabularyTokens, stableTokens] {
            let length = min(commonPrefixLength(tokens, shared), limit)
            if length >= minimumPrefixTokens, boundaries.last.map({ length > $0 }) ?? true { boundaries.append(length) }
        }
        return boundaries
    }

    /// Returns the longest usable entry for `tokens`, building the missing checkpoints on top of the best stored one.
    /// Each build prefills into a copy and is stored only after the prefill returns, so a prefill that throws (a
    /// cancelled take) leaves no half-written cache behind and never touches a stored one.
    static func buildCheckpoints(
        tokens: [Int], boundaries: [Int], caches: PrefixCaches, newCache: () throws -> [KVCache],
        prefill: ([Int], [KVCache]) throws -> Void
    ) throws -> PrefixCaches.Entry? {
        var best = caches.longestPrefix(of: tokens, upTo: tokens.count - 1)
        for boundary in boundaries where (best?.tokens.count ?? 0) < boundary {
            let base = try best?.cache.map { $0.copy() } ?? newCache()
            try prefill(Array(tokens[(best?.tokens.count ?? 0)..<boundary]), base)
            let entry = PrefixCaches.Entry(tokens: Array(tokens[0..<boundary]), cache: base)
            caches.insert(entry)
            best = entry
        }
        return best
    }

    static func commonPrefixLength(_ a: [Int], _ b: [Int]) -> Int {
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        return i
    }

    /// Turns raw generation into the result, or throws when the output can't be trusted. A generation that stopped at
    /// its length limit is a fragment, so dictation cleanup (which falls back to the uncleaned text on any error) and
    /// transforms (which keep Accept disabled) both refuse it.
    static func finalize(_ text: String, input: String, transform: TextTransform?, truncated: Bool, voiceEdit: Bool = false) throws -> String {
        if truncated { throw CleanerError.outputTruncated }
        // A voice edit's output is judged raw by VoiceEditGuard, which refuses chatter instead of peeling it. So are a
        // meeting's notes, by `MeetingNotesPrompt.parse`.
        if voiceEdit { return text }
        guard transform != nil else { return CleanupPrompt.sanitize(text) }
        let cleaned = TextTransform.sanitize(text, input: input)
        if CleanupLimits.isImplausiblyLong(output: cleaned, input: input) { throw CleanerError.outputTooLong }
        return cleaned
    }
}

public enum S1MiniPrompt {
    /// Required verbatim by the model card.
    public static let system =
        "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."

    public static let controlLine = S1MiniControls.benchmark.line

    public static func user(_ transcript: String, controls: S1MiniControls = .benchmark) -> String {
        "\(controls.line)\n\(transcript)"
    }
}

/// KV caches holding the shared start of recent prompts. Touched only inside `ModelContainer.perform`, which runs one
/// generation at a time, so access is serialized.
final class PrefixCaches: @unchecked Sendable {
    struct Entry {
        let tokens: [Int]
        let cache: [KVCache]
    }

    static let capacity = 4
    private var entries: [Entry] = []

    /// The longest stored entry that starts the prompt. A hit also refreshes every shorter entry it extends, so a
    /// vocabulary checkpoint that several apps share isn't pushed out by their longer entries.
    func longestPrefix(of prompt: [Int], upTo limit: Int) -> Entry? {
        guard
            let hit = entries.filter({ $0.tokens.count <= limit && prompt.starts(with: $0.tokens) })
                .max(by: { $0.tokens.count < $1.tokens.count })
        else { return nil }
        let used = entries.filter { hit.tokens.starts(with: $0.tokens) }
        entries = used.sorted { $0.tokens.count < $1.tokens.count } + entries.filter { !hit.tokens.starts(with: $0.tokens) }
        return hit
    }

    func insert(_ entry: Entry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.capacity { entries.removeLast() }
    }

    func clear() { entries = [] }
}

/// Token IDs of recent shared prompts by the context that produced them. The key is the whole context, so any change to
/// the dictionary, app, tone, language or cleanup mode is a miss rather than a stale hit.
struct PromptTokenMemo {
    static let capacity = 8
    private var entries: [(key: CleanupContext, tokens: [Int])] = []

    mutating func tokens(for key: CleanupContext) -> [Int]? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: 0)
        return entry.tokens
    }

    mutating func store(_ tokens: [Int], for key: CleanupContext) {
        entries.removeAll { $0.key == key }
        entries.insert((key, tokens), at: 0)
        if entries.count > Self.capacity { entries.removeLast() }
    }

    mutating func clear() { entries = [] }
}
