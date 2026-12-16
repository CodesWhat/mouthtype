import Foundation
import MLXLMCommon
import Synchronization
import Testing

@testable import MouthtypeCore

/// The parts of `MLXCleaner` that run without a model: the S1-mini prompt, finalizing raw output, the unloaded state and
/// the download wiring through a fake `Downloader`.
@Suite struct MLXCleanerBehaviorTests {
    private static let revision = String(repeating: "b", count: 40)

    private func cleaner(
        _ format: MLXCleaner.PromptFormat = .shared, license: String? = nil, downloadSizeMB: Int = 0,
        disablesThinking: Bool = false, downloader: any Downloader = HubDownloader(offline: true)
    ) -> MLXCleaner {
        MLXCleaner(
            spec: MLXCleaner.Spec(
                id: "behavior-model", displayName: "Behavior model", repo: "behavior/model", revision: Self.revision,
                quantization: "4bit", promptFormat: format, license: license, downloadSizeMB: downloadSizeMB,
                disablesThinking: disablesThinking),
            downloadSource: downloader)
    }

    private func contents(_ input: UserInput) -> [String] {
        guard case let .chat(messages) = input.prompt else { return [] }
        return messages.map { "\($0.role): \($0.content)" }
    }

    private struct FakeDownloadError: Error, Equatable {}

    /// Records what it was asked for, optionally reports progress, then fails so no model is ever resolved.
    private final class FailingDownloader: Downloader, @unchecked Sendable {
        private let recorded = Mutex<[(id: String, revision: String?, useLatest: Bool)]>([])
        let reportsProgress: Bool

        init(reportsProgress: Bool = false) { self.reportsProgress = reportsProgress }

        var requests: [(id: String, revision: String?, useLatest: Bool)] { recorded.withLock { $0 } }

        func download(
            id: String, revision: String?, matching patterns: [String], useLatest: Bool,
            progressHandler: @Sendable @escaping (Progress) -> Void
        ) async throws -> URL {
            recorded.withLock { $0.append((id, revision, useLatest)) }
            if reportsProgress {
                let progress = Progress(totalUnitCount: 100)
                progress.completedUnitCount = 40
                progressHandler(progress)
            }
            throw FakeDownloadError()
        }
    }

    private final class Collector<Value: Sendable>: @unchecked Sendable {
        private let recorded = Mutex<[Value]>([])
        func add(_ value: Value) { recorded.withLock { $0.append(value) } }
        var values: [Value] { recorded.withLock { $0 } }
    }

    // MARK: Identity

    @Test func identityComesFromTheSpec() {
        let shared = cleaner(.shared, license: "apache-2.0")
        #expect(shared.id == "behavior-model")
        #expect(shared.displayName == "Behavior model")
        #expect(shared.license == "apache-2.0")
        #expect(shared.usesSharedPrompt)
        #expect(!shared.usesNativeControls)
        #expect(shared.spec.repo == "behavior/model")
        #expect(shared.isDownloaded == false)
        #expect(shared.modelDirectory != nil)

        let s1 = cleaner(.s1Mini)
        #expect(!s1.usesSharedPrompt)
        #expect(s1.usesNativeControls)
        #expect(s1.license == nil)
    }

    @Test func aSpecDefaultsToNoDownloadSizeAndThinkingLeftOn() {
        let spec = MLXCleaner.Spec(
            id: "a", displayName: "A", repo: "a/a", revision: Self.revision, quantization: "4bit", promptFormat: .shared,
            license: nil)
        #expect(spec.downloadSizeMB == 0)
        #expect(!spec.disablesThinking)
    }

    // MARK: Prompts

    @Test func s1MiniUsesItsFixedSystemPromptAndTheControlLine() throws {
        let controls = S1MiniControls.benchmark
        let input = try cleaner(.s1Mini).promptInput("hello there", context: CleanupContext(s1Controls: controls))
        #expect(contents(input) == ["system: \(S1MiniPrompt.system)", "user: \(controls.line)\nhello there"])
        #expect(input.additionalContext?["enable_thinking"] as? Bool == false)
    }

    @Test func s1MiniDisablesThinkingEvenWhenTheSpecDoesNotAsk() throws {
        let input = try cleaner(.s1Mini, disablesThinking: false).promptInput("hi", context: CleanupContext())
        #expect(input.additionalContext?["enable_thinking"] as? Bool == false)
    }

    @Test func theS1MiniDefaultsMatchTheBenchmarkControls() {
        #expect(S1MiniPrompt.controlLine == S1MiniControls.benchmark.line)
        #expect(S1MiniPrompt.user("hi") == "\(S1MiniControls.benchmark.line)\nhi")
        #expect(S1MiniPrompt.system.hasPrefix("You are a text normalizer for speech-to-text transcripts."))
    }

    @Test func theSharedPromptCarriesVocabularyAppNearbyTextAndInstructions() throws {
        let context = CleanupContext(
            vocabulary: ["Quokka", "Mouthtype"], appName: "Notes", before: "Earlier text. ", after: " Later text.",
            excited: true, instructions: "Keep it short.")
        let input = try cleaner(.shared).promptInput("um hello", context: context)
        #expect(
            contents(input) == [
                "system: \(CleanupPrompt.system(for: context))", "user: \(CleanupPrompt.user("um hello", context: context))",
            ])
    }

    @Test func aThinkingModelSetsEnableThinkingFalseOnEverySharedShape() throws {
        let model = cleaner(.shared, disablesThinking: true)
        let voiceEdit = VoiceEditPrompt(system: "s", user: "u")
        let contexts = [
            CleanupContext(), CleanupContext(transform: .shorter), CleanupContext(voiceEdit: voiceEdit),
        ]
        for context in contexts {
            let input = try model.promptInput("hi", context: context)
            #expect(input.additionalContext?["enable_thinking"] as? Bool == false)
        }
    }

    @Test func aVoiceEditWinsOverATransformOnTheSharedPrompt() throws {
        let context = CleanupContext(transform: .shorter, voiceEdit: VoiceEditPrompt(system: "edit sys", user: "edit user"))
        let input = try cleaner(.shared).promptInput("ignored", context: context)
        #expect(contents(input) == ["system: edit sys", "user: edit user"])
    }

    @Test func s1MiniRefusesAVoiceEditEvenWithATransform() {
        let context = CleanupContext(transform: .shorter, voiceEdit: VoiceEditPrompt(system: "s", user: "u"))
        #expect(throws: CleanerError.unavailable(reason: "Behavior model can't run voice edits.")) {
            _ = try cleaner(.s1Mini).promptInput("hi", context: context)
        }
    }

    // MARK: Finalizing output

    @Test func aVoiceEditResultIsKeptRawForTheGuardToJudge() throws {
        let raw = "  Sure! Here you go: <transcript>fixed</transcript>\n"
        #expect(try MLXCleaner.finalize(raw, input: "in", transform: nil, truncated: false, voiceEdit: true) == raw)
    }

    @Test func aTruncatedVoiceEditIsStillRefused() {
        #expect(throws: CleanerError.outputTruncated) {
            try MLXCleaner.finalize("part", input: "in", transform: nil, truncated: true, voiceEdit: true)
        }
    }

    @Test func dictationOutputLosesTranscriptTagsAndOuterWhitespace() throws {
        let cleaned = try MLXCleaner.finalize(
            "\n<transcript>Hello there.</transcript>\n", input: "hello there", transform: nil, truncated: false)
        #expect(cleaned == "Hello there.")
    }

    @Test func dictationOutputIsNotLengthCheckedLikeATransform() throws {
        let long = String(repeating: "a", count: 5_000)
        #expect(try MLXCleaner.finalize(long, input: "hi", transform: nil, truncated: false) == long)
    }

    @Test func aTransformWithinTheLengthLimitPasses() throws {
        let cleaned = try MLXCleaner.finalize("Much longer reply here.", input: "short", transform: .moreFormal, truncated: false)
        #expect(cleaned == TextTransform.sanitize("Much longer reply here.", input: "short"))
    }

    // MARK: Unloaded state

    @Test func cleaningBeforePrepareThrowsNotPrepared() async {
        let model = cleaner()
        await #expect(throws: CleanerError.notPrepared(id: "behavior-model")) {
            _ = try await model.cleanMeasured("hello", context: CleanupContext())
        }
        await #expect(throws: CleanerError.notPrepared(id: "behavior-model")) {
            _ = try await model.clean("hello", context: CleanupContext())
        }
    }

    @Test func unloadingAnUnloadedModelIsHarmlessAndKeepsItUnprepared() async {
        let model = cleaner()
        await model.unload()
        await #expect(throws: CleanerError.notPrepared(id: "behavior-model")) {
            _ = try await model.cleanMeasured("hello", context: CleanupContext())
        }
    }

    // MARK: Download wiring

    @Test func aFailedDownloadPropagatesAndAsksForThePinnedRevisionAtItsLatest() async {
        let downloader = FailingDownloader()
        let model = cleaner(downloader: downloader)
        await #expect(throws: FakeDownloadError.self) {
            try await model.download(progress: { _ in })
        }
        let request = downloader.requests.first
        #expect(request?.id == "behavior/model")
        #expect(request?.revision == Self.revision)
        #expect(request?.useLatest == true)
    }

    @Test func downloadReportingHandsProgressThroughBeforeItFails() async {
        let downloader = FailingDownloader(reportsProgress: true)
        let model = cleaner(downloadSizeMB: 10, downloader: downloader)
        let reports = Collector<ModelDownloadProgress>()
        await #expect(throws: FakeDownloadError.self) {
            try await model.downloadReporting(report: { reports.add($0) })
        }
        #expect(downloader.requests.count == 1)
        #expect(!reports.values.isEmpty)
    }

    @Test func downloadProgressIsReportedAsAFraction() async {
        let downloader = FailingDownloader(reportsProgress: true)
        let model = cleaner(downloadSizeMB: 10, downloader: downloader)
        let fractions = Collector<Double>()
        await #expect(throws: FakeDownloadError.self) {
            try await model.download(progress: { fractions.add($0) })
        }
        #expect(fractions.values.allSatisfy { $0 >= 0 && $0 <= 1 })
    }
}
