import Foundation
import MouthtypeCore
import Observation
import Translation

/// Turns a take's cleaned text into another language before delivery, on this Mac.
protocol TakeTranslating: Sendable {
    func translate(_ text: String, from: Locale.Language, to: Locale.Language) async throws -> String
}

enum TakeTranslationError: Error, Equatable, CaseIterable {
    case notInstalled, unsupported, failed, timedOut

    /// The delivery's failure reason, which also picks its Copy card.
    var reason: String {
        switch self {
        case .notInstalled: "Translation isn't ready"
        case .unsupported: "Translation isn't supported"
        case .failed: "Translation failed"
        case .timedOut: "Translation took too long"
        }
    }

    /// The card's second line.
    var advice: String {
        switch self {
        case .notInstalled: "Download the language under Style, Cleanup tab, then try again."
        case .unsupported: "Apple can't translate between these languages. Copy it from here."
        case .failed, .timedOut: "Nothing was pasted. Copy it from here."
        }
    }
}

/// Apple's Translation framework. Only installed languages are used, because a session made this way can't ask for a
/// download, and a take is no place to start one.
struct AppleTakeTranslator: TakeTranslating {
    struct Session: Sendable {
        var translate: @Sendable (String) async throws -> String
        var cancel: @Sendable () -> Void
    }

    var status: @Sendable (Locale.Language, Locale.Language) async -> LanguageAvailability.Status = {
        await LanguageAvailability().status(from: $0, to: $1)
    }
    var session: @Sendable (Locale.Language, Locale.Language) -> Session = { source, target in
        let box = SessionBox(TranslationSession(installedSource: source, target: target))
        return Session(translate: { try await box.session.translate($0).targetText }, cancel: { box.session.cancel() })
    }
    /// For the availability check, and the least any translation gets. A long text gets more, see `budget`.
    var limit: Duration = .seconds(10)

    /// For the whole translation, the availability check included. The rate per character is an estimate, not a
    /// measurement: Apple's translator couldn't be timed from a command-line program.
    static func budget(base: Duration, characters: Int) -> Duration {
        min(base + .milliseconds(2) * characters, max(base, .seconds(120)))
    }

    /// `cancel()` is meant to be called while `translate` is still running, which is the only sharing done here.
    private final class SessionBox: @unchecked Sendable {
        nonisolated(unsafe) let session: TranslationSession
        init(_ session: TranslationSession) { self.session = session }
    }

    /// Same language and script: there is nothing to translate. Foundation fills in the script a code implies.
    static func isSameLanguage(_ source: Locale.Language, _ target: Locale.Language) -> Bool {
        source.languageCode == target.languageCode && source.script == target.script
    }

    func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String {
        guard !Self.isSameLanguage(source, target) else { return text }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let range = text.range(of: body) else { return text }
        let started = ContinuousClock.now
        let deadline = started.advanced(by: Self.budget(base: limit, characters: body.count))
        do {
            let check = status
            switch try await Self.bounded(until: started.advanced(by: limit), { await check(source, target) }) {
            case .installed: break
            case .supported: throw TakeTranslationError.notInstalled
            case .unsupported: throw TakeTranslationError.unsupported
            @unknown default: throw TakeTranslationError.unsupported
            }
            let session = session(source, target)
            let translated = try await Self.bounded(until: deadline, cancel: session.cancel) { try await session.translate(body) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !translated.isEmpty else { throw TakeTranslationError.failed }
            return String(text[..<range.lowerBound]) + translated + String(text[range.upperBound...])
        } catch {
            // A cancelled take isn't a translation failure.
            try Task.checkCancellation()
            if let error = error as? TakeTranslationError { throw error }
            if TranslationError.notInstalled ~= error { throw TakeTranslationError.notInstalled }
            throw TakeTranslationError.failed
        }
    }

    /// Runs `work`, giving up at `deadline` or on cancellation without waiting for it to return: `cancel` tells the
    /// framework to stop, and work that ignores it is abandoned.
    private static func bounded<Value: Sendable>(
        until deadline: ContinuousClock.Instant, cancel: @escaping @Sendable () -> Void = {},
        _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let race = Race<Value>()
        let worker = Task {
            do { race.finish(.success(try await work())) } catch { race.finish(.failure(error)) }
        }
        let abandon: @Sendable (any Error) -> Void = { error in
            guard race.finish(.failure(error)) else { return }
            cancel()
            worker.cancel()
        }
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            abandon(TakeTranslationError.timedOut)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { race.wait($0) }
        } onCancel: {
            abandon(CancellationError())
        }
    }

    /// The first result wins, whether or not the waiter is there yet.
    private final class Race<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Value, any Error>?
        private var waiter: CheckedContinuation<Value, any Error>?

        @discardableResult
        func finish(_ result: Result<Value, any Error>) -> Bool {
            let (won, waiting) = lock.withLock { () -> (Bool, CheckedContinuation<Value, any Error>?) in
                guard self.result == nil else { return (false, nil) }
                self.result = result
                defer { waiter = nil }
                return (true, waiter)
            }
            waiting?.resume(with: result)
            return won
        }

        func wait(_ continuation: CheckedContinuation<Value, any Error>) {
            let ready = lock.withLock { () -> Result<Value, any Error>? in
                if result == nil { waiter = continuation }
                return result
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
}

/// The source languages of takes whose translation wasn't installed, kept for this run of the app. Match keyboard can give
/// an Auto take a language the Auto-detect list doesn't have, and Settings still has to offer its download.
@MainActor @Observable final class MissingTranslationSources {
    private(set) var languages: [DictationLanguage] = []

    func note(_ language: DictationLanguage) {
        if !languages.contains(language) { languages.append(language) }
    }
}

/// What Settings knows about translating one language into another.
enum TranslationPairState: Equatable, Sendable {
    case installed, needsDownload, unsupported
}

/// The lookups Settings makes, handed in so tests never touch the framework.
struct TranslationAvailability: Sendable {
    var languages: @Sendable () async -> [Locale.Language]
    var state: @Sendable (Locale.Language, Locale.Language) async -> TranslationPairState

    static let none = TranslationAvailability(languages: { [] }, state: { _, _ in .unsupported })
    static let apple = TranslationAvailability(
        languages: { await LanguageAvailability().supportedLanguages },
        state: { source, target in
            switch await LanguageAvailability().status(from: source, to: target) {
            case .installed: .installed
            case .supported: .needsDownload
            default: .unsupported
            }
        })
}
