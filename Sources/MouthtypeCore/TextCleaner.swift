import Foundation

public struct CleanupContext: Sendable, Equatable, Hashable {
    /// Custom terms the output must spell exactly.
    public var vocabulary: [String]
    /// The app the text will be pasted into, when known.
    public var appName: String?
    /// The control line for S1-mini. Other cleaners ignore it.
    public var s1Controls: S1MiniControls
    public var level: CleanupLevel
    public var before: String?
    public var after: String?
    public var correctionsOnly: Bool
    /// An explicit selected-text edit. Only the shared-prompt models run it.
    public var transform: TextTransform?
    /// The Formal tone: the shared prompt asks the model to leave swearing out.
    public var omitProfanity: Bool
    /// The language of the transcript. Nil means English, which keeps the English prompt.
    public var language: DictationLanguage?
    /// The Excited tone: the shared prompt asks for exclamation marks where the speaker sounds enthusiastic.
    public var excited: Bool
    /// The user's own instructions for tone and formatting, already normalized. Only the shared prompt carries them, so Fast
    /// (S1-mini, which takes fixed controls) ignores them.
    public var instructions: String?
    /// A voice-directed edit of selected text. Carries its own prompt; only the shared-prompt models run it.
    public var voiceEdit: VoiceEditPrompt?
    /// One call for a meeting's notes. Carries its own prompt and output limit; only the shared-prompt models run it.
    public var meetingNotes: MeetingNotesPrompt?

    public init(
        vocabulary: [String] = [], appName: String? = nil, s1Controls: S1MiniControls = .benchmark,
        level: CleanupLevel = .light, before: String? = nil, after: String? = nil, correctionsOnly: Bool = false,
        transform: TextTransform? = nil, omitProfanity: Bool = false, language: DictationLanguage? = nil,
        excited: Bool = false, instructions: String? = nil, voiceEdit: VoiceEditPrompt? = nil, meetingNotes: MeetingNotesPrompt? = nil
    ) {
        self.vocabulary = vocabulary
        self.appName = appName
        self.s1Controls = s1Controls
        self.level = level
        self.before = before.flatMap { value in
            let bounded = String(value.suffix(600))
            return bounded.allSatisfy(\.isWhitespace) ? nil : bounded
        }
        self.after = after.flatMap { value in
            let bounded = String(value.prefix(300))
            return bounded.allSatisfy(\.isWhitespace) ? nil : bounded
        }
        self.correctionsOnly = correctionsOnly
        self.transform = transform
        self.omitProfanity = omitProfanity
        self.language = language
        self.excited = excited
        self.instructions = CleanupInstructions.normalize(instructions)
        self.voiceEdit = voiceEdit
        self.meetingNotes = meetingNotes
    }
}

public protocol TextCleaner: Sendable {
    var id: String { get }  // stable slug, e.g. "gemma-4-e2b-it-4bit"
    var displayName: String { get }
    var usesNativeControls: Bool { get }
    func clean(_ transcript: String, context: CleanupContext) async throws -> String
}

extension TextCleaner {
    public var usesNativeControls: Bool { false }
}

public struct CleanupResult: Sendable, Equatable {
    public var text: String
    /// Seconds from the start of the call to the first non-empty output. Equal to `totalSeconds` for non-streaming cleaners.
    public var firstOutputSeconds: Double
    public var totalSeconds: Double
    public var outputTokens: Int?
    /// Seconds spent decoding after the prompt was processed, when the backend reports it.
    public var generationSeconds: Double?

    public init(text: String, firstOutputSeconds: Double, totalSeconds: Double, outputTokens: Int? = nil, generationSeconds: Double? = nil) {
        self.text = text
        self.firstOutputSeconds = firstOutputSeconds
        self.totalSeconds = totalSeconds
        self.outputTokens = outputTokens
        self.generationSeconds = generationSeconds
    }
}

/// Implemented by cleaners that stream, so the bench can time first output and total latency.
public protocol MeasuredCleaner: TextCleaner {
    /// Where the model lives on disk, or nil when there is no local model.
    var modelDirectory: URL? { get }
    /// True when the timing columns do not describe an API call (for example a CLI round trip).
    var timingsAreRepresentative: Bool { get }
    /// Whether this cleaner receives the shared system prompt. False for models that need their own native prompt.
    var usesSharedPrompt: Bool { get }
    var license: String? { get }
    func prepareMeasured() async throws -> PrepareTimings
    func cleanMeasured(_ transcript: String, context: CleanupContext) async throws -> CleanupResult
}

extension MeasuredCleaner {
    public var timingsAreRepresentative: Bool { true }
    public var usesSharedPrompt: Bool { true }
    public var license: String? { nil }

    public func clean(_ transcript: String, context: CleanupContext) async throws -> String {
        try await cleanMeasured(transcript, context: context).text
    }
}

public enum CleanerError: Error, LocalizedError, Equatable {
    case notPrepared(id: String)
    /// The cleaner cannot run on this machine right now. Reported as a status, not as a failure.
    case unavailable(reason: String)
    case failed(String)
    /// Generation hit its output limit, so the text is a fragment and must not be used.
    case outputTruncated
    /// The output is implausibly longer than the input, so it is not an edit of it.
    case outputTooLong

    public var errorDescription: String? {
        switch self {
        case let .notPrepared(id): return "Cleaner '\(id)' used before prepare()"
        case let .unavailable(reason): return reason
        case let .failed(message): return message
        case .outputTruncated: return "The model hit its length limit before it finished."
        case .outputTooLong: return "The model returned far more text than it was given."
        }
    }
}

enum CleanupLimits {
    /// Cap on generated tokens: a small multiple of the input length, with a floor for tiny inputs.
    static func maxOutputTokens(for transcript: String) -> Int {
        TextMetrics.wordCount(transcript) * 3 + 48
    }

    /// Hard ceiling on any single generation.
    static let outputTokenCeiling = 16_384

    /// Sizes the allowance from the encoded input as well as its word count, because text without spaces (Japanese,
    /// Chinese) has few whitespace words but many tokens. Never below the word-based allowance.
    static func maxOutputTokens(for transcript: String, inputTokens: Int) -> Int {
        min(outputTokenCeiling, max(maxOutputTokens(for: transcript), inputTokens * 2 + 64))
    }

    /// A transform's output more than four times the input plus 200 characters is not an edit of it.
    static func isImplausiblyLong(output: String, input: String) -> Bool {
        output.count > input.count * 4 + 200
    }
}
