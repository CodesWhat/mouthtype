import Foundation
import MLXLMCommon
import Testing

@testable import MouthtypeCore

@Suite struct MLXCleanerPromptTests {
    private func cleaner(_ format: MLXCleaner.PromptFormat, disablesThinking: Bool = false) -> MLXCleaner {
        MLXCleaner(
            spec: MLXCleaner.Spec(
                id: "test-model", displayName: "Test model", repo: "test/model",
                revision: String(repeating: "a", count: 40), quantization: "4bit", promptFormat: format, license: nil,
                disablesThinking: disablesThinking))
    }

    private let voiceEdit = VoiceEditPrompt(system: "edit system", user: "edit user")

    /// Each message as "role: content", so a prompt sent under the wrong role fails the comparison.
    private func contents(_ input: UserInput) -> [String] {
        guard case let .chat(messages) = input.prompt else { return [] }
        return messages.map { "\($0.role): \($0.content)" }
    }

    @Test func s1MiniRefusesAVoiceEdit() {
        let model = cleaner(.s1Mini)
        #expect(throws: CleanerError.unavailable(reason: "Test model can't run voice edits.")) {
            _ = try model.promptInput("hi", context: CleanupContext(voiceEdit: voiceEdit))
        }
    }

    @Test func s1MiniRefusesATransform() {
        let model = cleaner(.s1Mini)
        #expect(throws: CleanerError.unavailable(reason: "Test model can't run text transforms.")) {
            _ = try model.promptInput("hi", context: CleanupContext(transform: .shorter))
        }
    }

    @Test func sharedVoiceEditUsesItsOwnSystemAndUserText() throws {
        let input = try cleaner(.shared).promptInput("ignored", context: CleanupContext(voiceEdit: voiceEdit))
        #expect(contents(input) == ["system: edit system", "user: edit user"])
    }

    @Test func sharedTransformUsesTheTransformPrompt() throws {
        let input = try cleaner(.shared).promptInput("me and him goes", context: CleanupContext(transform: .fixGrammar))
        #expect(contents(input) == ["system: \(TextTransform.fixGrammar.systemPrompt())", "user: \(TextTransform.userMessage("me and him goes"))"])
    }

    @Test func sharedPlainUsesTheCleanupPrompt() throws {
        let context = CleanupContext()
        let input = try cleaner(.shared).promptInput("um hello", context: context)
        #expect(contents(input) == ["system: \(CleanupPrompt.system(for: context))", "user: \(CleanupPrompt.user("um hello", context: context))"])
    }

    @Test func aSpecThatDisablesThinkingSetsEnableThinkingFalse() throws {
        let off = try cleaner(.shared, disablesThinking: true).promptInput("hi", context: CleanupContext())
        #expect(off.additionalContext?["enable_thinking"] as? Bool == false)
        let untouched = try cleaner(.shared).promptInput("hi", context: CleanupContext())
        #expect(untouched.additionalContext == nil)
    }
}
