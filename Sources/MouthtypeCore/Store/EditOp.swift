import Foundation

public struct EditOp: Sendable, Equatable {
    public enum Kind: String, Sendable { case delete, replace, insert }

    public var stage: String  // filler, self-correction, spoken command, number format, dictionary, snippet, profanity, blend, llm
    public var kind: Kind
    public var fromText: String?
    public var toText: String?
    public var wordDelta: Int
    public var position: Int

    public init(stage: String, kind: Kind, fromText: String? = nil, toText: String? = nil, wordDelta: Int = 0, position: Int = 0) {
        self.stage = stage
        self.kind = kind
        self.fromText = fromText
        self.toText = toText
        self.wordDelta = wordDelta
        self.position = position
    }
}
