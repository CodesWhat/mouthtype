import Foundation
import MouthtypeCore
import os

/// Intervals for the stages between key-up and text, for Instruments (Points of Interest-style signposts, no behaviour).
private let takeSignposter = OSSignposter(subsystem: "com.codeswhat.mouthtype", category: "take-stages")

/// One dictation's identity and key-down anchor. Every stage time is ms from `keyDownAt`.
struct DictationSession: Sendable {
    var id: String
    var startedAt: Date
    var keyDownAt: UInt64  // host nanoseconds (`HostClock`)
    var startFocus: FocusSnapshot?
    /// Settled at the press and at the release.
    var lockScreen = LockScreenRule.whenAway
    /// The screen's away epoch at a press made with the session locked. Nil otherwise.
    var lockedPressEpoch: Int?
    /// The key came up in a password field.
    var releasedInPasswordField = false
    /// Secure Input was on at the start or the release.
    var sawSecureInput = false
    /// The Scratchpad had focus at the press.
    var startedInScratchpad = false
    /// It had focus at the release, or at the Undo or Insert that ran the take.
    var releasedInScratchpad = false
    /// The pad's `generation` at the press.
    var scratchpadGeneration = 0
    /// Secure Input was on for a take the pad is part of, and a focus read couldn't rule out a password field.
    var passwordPossible = false
    var touchesScratchpad: Bool { startedInScratchpad || releasedInScratchpad }
    /// Only such a take goes into the pad.
    var forScratchpad: Bool { startedInScratchpad && releasedInScratchpad }
    /// The take was meant for a password field, or may have been, or started on the lock screen. Its audio stays in memory
    /// and is never saved, even when it is delivered. Its words are written only once it has gone into a field.
    var meantSecure: Bool {
        lockScreen == .counts || releasedInPasswordField || passwordPossible || startFocus?.isSecure == true
    }
    var cleanupStyle: StyleOptions?
    /// The tone of the shortcut that started this take, for the take only. A spoken tone phrase wins over it.
    var shortcutTone: StylePreset?
    /// Set when the translate shortcut started this take: its cleaned text is translated into this before delivery.
    var translationTarget: Locale.Language?
    /// A rule's cleanup level; nil uses the global one.
    var cleanupLevel: CleanupLevel?
    /// A rule's instructions for Thorough; nil uses the global ones.
    var cleanupInstructions: String?
    /// The language chosen when recording started. Nil supports older recovery and direct pipeline callers.
    var languageRequest: DictationLanguageRequest?
    /// How long this take may record, settled when it starts.
    var limit = DictationController.Limits.standard.take(readBy: DictationLanguageRequest.english.speechEngineID)
    /// True when the dictation goes into a terminal, code editor or agent app or site, so spoken slash commands are typed.
    var codingTarget = false
    /// False when the store is missing or `begin` failed; later writes are then skipped.
    var rowOpen = false
    /// True when History was paused as the take started. The row then keeps the counts Stats reads and nothing the take
    /// said: no text, no audio, no page details. One take sees one value, whatever the setting does mid-take.
    var historyPaused = false
    /// True when this is a recovery of a take older than the text retention limit. Its text is returned to the user and
    /// never written back: the row keeps counts and nothing the take said, like a paused one, but its audio is still archived.
    var textExpired = false
    /// The row keeps no words, page details or edit text.
    var scrubsText: Bool { historyPaused || textExpired }
    /// What was on the clipboard once recording started, read only when a saved phrase uses `{clipboard}`.
    /// Held in memory only. `clipboardCaptured` tells an empty clipboard from no snapshot at all.
    var startClipboard: String?
    var clipboardCaptured = false
    /// Code names read from the editor for this dictation (see `EditorHintsGatherer`). Held in memory only: never
    /// stored, logged or written to history. Nil when the setting is off or the app isn't one it covers.
    var editorHints: Task<[VocabularyBias.Term], Never>?
    /// Set when the take starts in a listed app; the paste waits on it so a just-enabled Electron app can be read back.
    var sendReadiness: SendTargetReadiness?
    /// Set once the take reported `started`; a take without it reports nothing.
    var report: TakeReport?
}

struct TranscribedDictation: Sendable {
    /// What the cleanup pass starts from: the engine's text after the guard.
    var text: String
    /// The engine's text exactly.
    var rawText: String
    var asrDoneMs: Int
    var words: [WordTiming]
    /// Words and tags the guard dropped.
    var guardEdits: [EditOp] = []
    /// The language the take was settled as. Nil reads as English.
    var language: DictationLanguage?
    /// The take ended with a spoken send phrase. `text` and `rawText` no longer hold it.
    var sendRequested = false
    /// The words the cut took off the end, as the guard left them ("send it."). A take held for the screen puts them back.
    var sendPhrase = ""
    /// The take began with a spoken tone phrase. `text` and `rawText` no longer hold it, and cleanup uses this tone for the
    /// take only. Nothing saved changes.
    var toneOverride: StylePreset?
    /// What a secure take's row hasn't been given. It is written only if the take goes into a field.
    var heldBack: TranscriptionRecord?
}

/// What a dictation's cleanup needs, read once so one dictation sees one set of switches.
struct CleanupInputs: Sendable {
    var settings: CleanupSettings
    var dictionary: [DictionaryRule]
    var snippets: [Snippet]
    var now: Date

    var needsClipboard: Bool { settings.enabled && settings.pipelineOptions.snippets && usesClipboardPhrase }

    /// Some saved phrase expands `{clipboard}`, whatever the cleanup level.
    var usesClipboardPhrase: Bool {
        snippets.contains { $0.expansion.localizedCaseInsensitiveContains("{clipboard}") }
    }
}

extension DictationSession {
    /// The target as the row stores it. A paused take drops the page title and domain, which say what the text was about;
    /// the app stays, because Stats group by it.
    func storedTarget(_ target: DictationTarget) -> DictationTarget {
        guard scrubsText else { return target }
        var kept = target
        kept.urlDomain = nil
        kept.windowTitle = nil
        return kept
    }
}

/// The text to deliver and what to store about how it got there.
struct CleanedDictation: Sendable {
    var text: String
    var edits: [EditOp]
    var cleanup: CleanupRecord
    /// The deterministic pass's output, when the model pass changed it. Otherwise `text` is that output. For a translated
    /// take, the cleaned text that was translated.
    var deterministicText: String?
    /// BCP 47 code `text` was translated into. Nil when it wasn't translated.
    var translatedTo: String?
}

/// How many takes are between "audio in hand" and "engine done". The engine holds one bias for all takes, so a key-down
/// warm-up for a new take must not replace it while an earlier take is still being recognised or boosted. A warm-up claims
/// the engine only while nothing is transcribing, and a take that arrives during the write waits for it to land, so the
/// take then sets its own bias after it rather than being overwritten in flight.
final class TranscribeActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var warming = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        await withCheckedContinuation { continuation in
            let admitted = lock.withLock { () -> Bool in
                if warming { waiters.append(continuation); return false }
                active += 1
                return true
            }
            if admitted { continuation.resume() }
        }
        // A waiter was counted when released by `endWarm`.
    }

    func leave() { lock.withLock { active -= 1 } }

    /// True when nothing is transcribing and the caller now holds the warm-up claim; it must call `endWarm`.
    func beginWarm() -> Bool {
        lock.withLock {
            guard active == 0, !warming else { return false }
            warming = true
            return true
        }
    }

    func endWarm() {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            warming = false
            active += waiters.count
            defer { waiters = [] }
            return waiters
        }
        for waiter in released { waiter.resume() }
    }
}

/// Whether the last `begin` failed, so a success is reported only when it ends a failure.
private final class HistoryWriteHealth: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false

    /// True for every failure, and for the first success after one.
    func set(failed: Bool) -> Bool {
        lock.withLock {
            guard failed || failing else { return false }
            failing = failed
            return true
        }
    }
}

/// Everything after the audio is in hand, off the main actor: features, the WAV, the trim, the engine call, the
/// timing shift and the store writes. The controller adds the paste; `--pipeline-selftest` runs it without one.
/// A store or archive failure is logged and never stops the dictation.
struct DictationPipeline: Sendable {
    let store: (any DictationStoring)?
    let archive: (any DictationArchiving)?
    let engine: any DictationEngine
    let clock: any DictationClock
    let transcribing = TranscribeActivity()
    /// Told when a take's history row can't be opened, and again when the next one can. Main actor, off the dictation path.
    var historyWriteFailureChanged: (@MainActor @Sendable (Bool) -> Void)?
    private let historyWriteHealth = HistoryWriteHealth()

    var audioRetention: @Sendable () -> AudioRetentionPolicy = { AudioRetentionPreference.load() }
    /// Whether History is paused. Read once as a take starts.
    var historyPaused: @Sendable () -> Bool = { HistoryPauseSetting.isPaused() }
    var vocabulary: any VocabularyProviding = EmptyVocabulary()
    var boostSavedWords: @Sendable () -> Bool = { VocabularyBoostSetting.isEnabled() }
    var editorHints: @Sendable () -> Bool = { EditorHintsSetting.isEnabled() }
    var contextNames: @Sendable () -> Bool = { ContextNamesSetting.isEnabled() }
    /// What the engine is told about the take's language. English until the setting feeds it.
    var languageRequest: @Sendable () -> DictationLanguageRequest = { .english }
    /// Settles an Auto take's language from its transcript. Without a detector Auto falls back to its first candidate.
    var languageResolver = LanguageResolver(detector: nil)
    var settings: @Sendable () -> CleanupSettings = { CleanupSettings.load() }
    var appStyles: @Sendable () -> AppCleanupStyles = { (try? AppCleanupStyles.load()) ?? AppCleanupStyles() }
    var textPipeline = TextPipeline()
    /// The local model pass for light and medium. Nil runs everything as basic.
    var smart: (any SmartCleaning)?
    var smartDiagnostic: @Sendable (String) -> Void = { message in
        Log.cleaner.info("\(message, privacy: .public)")
    }
    var cleanupDiagnostic: @Sendable (String) -> Void = { message in
        Log.app.info("\(message, privacy: .public)")
    }

    /// Cleanup slower than this is thrown away and the guarded text (after TranscriptGuard, before cleanup) goes out.
    /// The base covers a short take; each word of the take adds `cleanupBudgetPerWordMs`, because the deterministic
    /// pass scales with length and a flat 50 ms threw cleanup away on long takes.
    static let cleanupBudgetMs = 50.0
    static let cleanupBudgetPerWordMs = 0.25
    var cleanupBudget = Self.cleanupBudgetMs
    var cleanupBudgetPerWord = Self.cleanupBudgetPerWordMs

    func begin(_ session: DictationSession, target: DictationTarget) async -> Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let start = DictationStart(
            id: session.id, startedAt: session.startedAt, mode: .hold, trigger: .fn, target: session.storedTarget(target),
            appVersion: AppInfo.version,
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            language: session.languageRequest?.resolved?.code,
            languageCandidates: Self.unresolvedCandidates(session.languageRequest)
        )
        guard let store else { return false }
        do {
            try await store.begin(start)
            await reportHistoryWrite(failed: false)
            return true
        } catch {
            Log.app.error("store begin failed: \(String(describing: error), privacy: .public)")
            await reportHistoryWrite(failed: true)
            return false
        }
    }

    private func reportHistoryWrite(failed: Bool) async {
        guard let changed = historyWriteFailureChanged, historyWriteHealth.set(failed: failed) else { return }
        await changed(failed)
    }

    /// Adds the next stretch of a recording in progress to its in-progress copy. False when it couldn't be written.
    func appendPartial(_ samples: [Float], session: DictationSession) async -> Bool {
        guard let archive, archive.writesPartials, !session.historyPaused, !session.meantSecure else { return false }
        return await Task.detached {
            do {
                try archive.appendPartial(samples: samples, id: session.id)
                return true
            } catch {
                Log.app.error("partial audio write failed: \(String(describing: error), privacy: .public)")
                return false
            }
        }.value
    }

    /// For a take only its end shows to be secure, which has had an ordinary row and an in-progress copy until now. Marks
    /// the row, then drops the copy once the save under way has finished, so nothing writes it back. With `reading`, returns
    /// what the copy held, in memory, for a stop that comes back with nothing. Only a lost microphone can run those samples,
    /// and reading a long take holds up whatever waits on this, so no other ending asks.
    @discardableResult
    func secureEndedTake(
        _ session: DictationSession, after saving: Task<Void, Never>?, reading: Bool = false
    ) async -> CapturedAudio? {
        await markSecure(session)
        await saving?.value
        let held = reading ? await recoverPartial(session) : nil
        discardPartial(session)
        return held
    }

    /// A recording that was thrown away takes its in-progress copy with it.
    func discardPartial(_ session: DictationSession) {
        archive?.discardPartial(id: session.id)
    }

    func recoverPartial(_ session: DictationSession) async -> CapturedAudio? {
        guard let archive else { return nil }
        return await Task.detached {
            do {
                let samples = try archive.readPartial(id: session.id)
                guard !samples.isEmpty else { return nil as CapturedAudio? }
                return CapturedAudio(
                    samples: samples, sampleRate: Double(AudioArchive.sampleRate),
                    deviceUID: nil, deviceName: nil, deviceTransport: "recovered",
                    firstSampleMs: nil, firstNonzeroMs: nil, captureStartMs: 0,
                    audioMs: Double(samples.count) * 1000 / Double(AudioArchive.sampleRate)
                )
            } catch {
                Log.app.error("partial audio recovery failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }.value
    }

    /// Features on the untrimmed samples, the WAV before any transcribing, then the capture row.
    func recordCapture(_ audio: CapturedAudio, session: DictationSession, keyUpMs: Int) async -> AudioFeatures {
        await recordCaptureAndArchive(audio, session: session, keyUpMs: keyUpMs).features
    }

    func preserveForTermination(_ audio: CapturedAudio, session: DictationSession, keyUpMs: Int) async -> Bool {
        // Nothing of a take meant for a password field waits for the next launch.
        if session.meantSecure {
            await finish(session, .failed, errorMessage: DictationRecovery.interruptedMessage)
            return true
        }
        if audio.samples.isEmpty {
            await finish(session, .empty)
            return true
        }
        let capture = await recordCaptureAndArchive(audio, session: session, keyUpMs: keyUpMs)
        // The row stays `recorded` on purpose: the next launch's scan only offers unfinished rows, and it ends
        // the row as failed ("interrupted") itself once it has offered it.
        // A paused take keeps no audio by design, so there is nothing to wait for.
        return capture.durable || session.historyPaused
    }

    /// Starts the editor-name bias building once the hints are in, so the key-up `transcribe` finds the model built
    /// (or already part way) instead of starting it. Never waits for the build; `transcribe` still applies its own
    /// settle cap, which then covers only what is left. Does nothing without editor names, or while an earlier take is still being transcribed.
    @discardableResult
    func warmEditorBias(_ hints: Task<[VocabularyBias.Term], Never>?, language: DictationLanguageRequest? = nil) -> Task<Void, Never>? {
        guard let hints else { return nil }
        let request = language ?? languageRequest()
        return Task {
            let editorTerms = await hints.value
            guard !editorTerms.isEmpty, !Task.isCancelled, request.allowsVocabularyBoost else { return }
            let bias = VocabularyBoostSetting.bias(enabled: boostSavedWords(), rules: vocabulary.dictionary(), editorTerms: editorTerms)
            // An earlier take still in recognition or boosting would be rescored with these names (or lose its own
            // while this build starts), so this take falls back to the release-time path.
            guard transcribing.beginWarm() else { return }
            defer { transcribing.endWarm() }
            await engine.setVocabularyBias(bias, settleWithin: nil)
        }
    }

    func recordCaptureAndArchive(_ audio: CapturedAudio, session: DictationSession, keyUpMs: Int) async -> (features: AudioFeatures, durable: Bool) {
        let featuresInterval = takeSignposter.beginInterval("features")
        let features = AudioFeatures.compute(samples: audio.samples, sampleRate: Int(audio.sampleRate))
        takeSignposter.endInterval("features", featuresInterval)
        var audioPath: String?
        // The row is marked so a launch after a crash scrubs it. A secure take's audio stays in memory, and a copy saved
        // before the take was known to be one goes.
        if session.meantSecure {
            await markSecure(session)
            archive?.discardPartial(id: session.id)
        }
        // A paused take leaves no audio behind: nothing is archived and the row carries no path.
        if let archive, !session.historyPaused, !session.meantSecure {
            let archiveInterval = takeSignposter.beginInterval("wav-archive")
            defer { takeSignposter.endInterval("wav-archive", archiveInterval) }
            do {
                audioPath = try archive.archive(samples: audio.samples, id: session.id).path
            } catch {
                Log.app.error("audio archive write failed: \(String(describing: error), privacy: .public)")
            }
        }
        func rounded(_ ms: Double?) -> Int? { ms.map { Int($0.rounded()) } }
        // A soft take's voiced count is far under the time spoken, so none is stored and Stats goes by the take's length.
        let spokenMs: Double? = features.quiet ? nil : features.voicedMs
        let recorded = await write(session, "recordCapture") { store in
            try await store.recordCapture(
                session.id,
                CaptureRecord(
                    captureStartMs: rounded(audio.captureStartMs), firstSampleMs: rounded(audio.firstSampleMs),
                    firstNonzeroMs: rounded(audio.firstNonzeroMs), keyUpMs: keyUpMs, audioMs: rounded(audio.audioMs),
                    voicedMs: rounded(spokenMs), audioPath: audioPath,
                    audioExpiresAt: audioPath == nil ? nil : audioRetention().expiration(from: clock.now()),
                    inputDeviceUID: audio.deviceUID, inputDeviceName: audio.deviceName, inputTransport: audio.deviceTransport,
                    sampleRateHz: Int(audio.sampleRate), rmsDb: features.rmsDb, peakDb: features.peakDb,
                    noiseFloorDb: features.noiseFloorDb, language: session.languageRequest?.resolved?.code,
                    languageCandidates: Self.unresolvedCandidates(session.languageRequest)
                ))
        }
        return (features, audioPath != nil && (recorded || store == nil || !session.rowOpen))
    }

    /// Marks the row as a password field's, which drops any text it holds.
    func markSecure(_ session: DictationSession) async {
        await write(session, "markSecure") { try await $0.markSecure(session.id) }
    }

    /// Removes a take's audio and leaves its row as it is.
    func removeAudio(of id: String) {
        archive?.remove(id: id)
    }

    /// The candidate codes of an Auto request that still has to choose among several languages. Nil otherwise.
    private static func unresolvedCandidates(_ request: DictationLanguageRequest?) -> [String]? {
        guard let request, request.resolved == nil, case .auto = request else { return nil }
        return request.possibleLanguages.map(\.code)
    }

    /// Edits as stored: while History is paused the stage, kind and word delta stay for the counts and the words go.
    private func storedEdits(_ edits: [EditOp], session: DictationSession) -> [EditOp] {
        guard session.scrubsText else { return edits }
        return edits.map { EditOp(stage: $0.stage, kind: $0.kind, wordDelta: $0.wordDelta, position: $0.position) }
    }

    /// Nil when nothing was voiced or the engine heard nothing; the row is then already finished as `.empty`.
    /// `voicedMs` is the capture's voiced audio, for the guard against empty and stray output. `prepareEngine` loads the
    /// take's engine once the audio is known to hold speech, for recovery of a take the loaded engine can't read. `rules` is
    /// the saved dictionary a caller already read for its own use, so the boost terms come from the same snapshot.
    func transcribe(
        _ audio: CapturedAudio, session: DictationSession, voicedMs: Double? = nil, prepareEngine: Bool = false,
        spokenSend: SpokenSend? = nil, spokenTone: SpokenTone? = nil, rules suppliedRules: [DictionaryRule]? = nil
    ) async throws -> TranscribedDictation? {
        await transcribing.enter()
        defer { transcribing.leave() }
        let voicedInterval = takeSignposter.beginInterval("voiced-range")
        let voiced = SilenceTrimmer.voicedRange(audio.samples)
        takeSignposter.endInterval("voiced-range", voicedInterval)
        guard voiced != nil else {
            await finish(session, .empty)
            return nil
        }
        let language = session.languageRequest ?? languageRequest()
        if prepareEngine { try await engine.ensurePrepared(for: language) }
        let trimInterval = takeSignposter.beginInterval("trim")
        let trimmed = SilenceTrimmer.trim(audio.samples, to: voiced)
        takeSignposter.endInterval("trim", trimInterval)
        let rules = suppliedRules ?? vocabulary.dictionary()
        let editorTerms = await session.editorHints?.value ?? []
        // Only a take with editor names waits for the model rebuild they cause. Saved words alone build in the background.
        // The boost model is English, so a take that can't be English gets no bias.
        let biasInterval = takeSignposter.beginInterval("set-bias")
        await engine.setVocabularyBias(
            language.allowsVocabularyBoost
                ? VocabularyBoostSetting.bias(enabled: boostSavedWords(), rules: rules, editorTerms: editorTerms) : nil,
            settleWithin: editorTerms.isEmpty ? nil : VocabularyBias.editorSettle
        )
        takeSignposter.endInterval("set-bias", biasInterval)
        let engineInterval = takeSignposter.beginInterval("engine")
        var transcription: Transcription
        do {
            transcription = try await engine.transcribe(samples: trimmed.samples, language: language)
        } catch {
            takeSignposter.endInterval("engine", engineInterval)
            throw error
        }
        takeSignposter.endInterval("engine", engineInterval)
        // Auto with several candidates is settled from the transcript, once per take. Live preview never detects.
        let resolvedLanguage = languageResolver.resolve(language, text: transcription.text, engine: transcription.language)
        transcription.language = resolvedLanguage
        // Editor names help this take and nothing else: they never reach the stored record.
        transcription.boostTermsApplied = VocabularyBoostSetting.withoutEditorTerms(
            transcription.boostTermsApplied, editorTerms: editorTerms, rules: rules
        )
        let asrDoneMs = clock.milliseconds(from: session.keyDownAt, to: clock.nowNanos())

        // The engine's times are relative to the trimmed audio; put them back on the untrimmed capture.
        let head = trimmed.headTrimmedMs / 1000
        var shifted = transcription
        shifted.words = transcription.words.map { word in
            var word = word
            word.start += head
            word.end += head
            return word
        }
        let onset = shifted.words.first.map { Int(((audio.firstSampleMs ?? 0) + $0.start * 1000).rounded()) }
        let original = shifted
        func runGuard() -> GuardedTranscript {
            TranscriptGuard(language: resolvedLanguage).apply(original, voicedMs: voicedMs, clean: session.cleanupLevel.map { $0 != .off } ?? settings().enabled)
        }
        // With spoken send off the guard runs after the transcription is stored, as it always did. Only a take that may send
        // runs it first: the phrase must end what the engine said and what the guard kept, and it is cut before anything is
        // stored, so the saved Original and the spelling suggester never see the command words.
        // A spoken tone phrase at the start goes the same way, before the send phrase: it must open what the engine said and
        // what the guard kept, and it is cut before anything is stored.
        let earlyGuard = spokenSend == nil && spokenTone == nil ? nil : runGuard()
        var storedRaw = transcription.text
        var guardedText = earlyGuard?.text
        var sendRequested = false
        var sendPhrase = ""
        var toneOverride: StylePreset?
        if let spokenTone, let early = earlyGuard, let raw = spokenTone.match(storedRaw), let kept = spokenTone.match(early.text),
            raw.preset == kept.preset
        {
            toneOverride = raw.preset
            storedRaw = raw.text
            guardedText = kept.text
            shifted.text = raw.text
            shifted.words = SpokenTone.trimmed(shifted.words, phrase: raw.phrase)
        }
        if let spokenSend, let guarded = guardedText, let raw = spokenSend.match(storedRaw), let kept = spokenSend.match(guarded) {
            sendRequested = true
            sendPhrase = String(Array(guarded)[kept.cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
            shifted.words = SpokenSend.trimmed(shifted.words, in: storedRaw, cut: raw.cut)
            storedRaw = raw.text
            guardedText = kept.text
            shifted.text = raw.text
        }
        let record = TranscriptionRecord(
            transcription: shifted, rawText: storedRaw, asrDoneMs: asrDoneMs, speechOnsetMs: onset,
            language: shifted.language?.code, boostTerms: transcription.boostTermsApplied,
            keepsText: !session.scrubsText
        )
        let stored = session.meantSecure ? Self.wordless(record) : record
        await write(session, "recordTranscription") { try await $0.recordTranscription(session.id, stored) }
        let guarded = earlyGuard ?? runGuard()
        guard !guarded.isEmpty else {
            // A secure take that never went into a field has no edit rows, not even their counts.
            if !guarded.edits.isEmpty, !session.meantSecure {
                let edits = storedEdits(guarded.edits, session: session)
                await write(session, "appendEdits") { try await $0.appendEdits(session.id, edits) }
            }
            await finish(session, .empty)
            return nil
        }
        return TranscribedDictation(
            text: guardedText ?? guarded.text, rawText: storedRaw, asrDoneMs: asrDoneMs, words: shifted.words,
            guardEdits: guarded.edits, language: resolvedLanguage, sendRequested: sendRequested,
            sendPhrase: sendPhrase, toneOverride: toneOverride, heldBack: session.meantSecure ? record : nil
        )
    }

    /// A secure take's record until it goes into a field: the engine's numbers and nothing that shows what was said, not
    /// even how many words.
    private static func wordless(_ record: TranscriptionRecord) -> TranscriptionRecord {
        var record = record
        record.transcription.text = ""
        record.transcription.words = []
        record.transcription.boostTermsApplied = nil
        record.rawText = ""
        record.boostTerms = nil
        record.keepsText = false
        return record
    }

    func cleanupStyle(forBundleID bundleID: String?, websiteHost: String? = nil) -> StyleOptions {
        let styles = appStyles()
        return styles.resolve(bundleID: bundleID, websiteHost: websiteHost, fallback: settings().style)
    }

    func cleanupInputs(style: StyleOptions? = nil, level: CleanupLevel? = nil, instructions: String? = nil) -> CleanupInputs {
        var chosen = settings()
        if let style { chosen.style = style }
        if let level { chosen.level = level }
        if let instructions { chosen.instructions = instructions }
        return CleanupInputs(settings: chosen, dictionary: vocabulary.dictionary(), snippets: vocabulary.snippets(), now: clock.now())
    }

    /// The cleanup. The deterministic pass cannot lose a dictation: past the time budget, or when it leaves nothing
    /// for text that had words, the guarded text is delivered instead. At light and medium the local model then works on
    /// its output, and anything it does wrong delivers the deterministic text. `context`, `clipboard` and `hintNames`
    /// (names read from the screen for this take) are used here and dropped.
    func clean(
        _ transcribed: TranscribedDictation, inputs: CleanupInputs, context: InsertionContext?, clipboard: String?,
        destination: S1MiniControls.Destination = .general, appName: String? = nil, codingTarget: Bool = false,
        hintNames: [String] = [], secure: Bool = false
    ) async -> CleanedDictation {
        let settings = inputs.settings
        guard settings.enabled else {
            return CleanedDictation(
                text: transcribed.rawText, edits: [],
                cleanup: CleanupRecord(cleanerID: Self.cleanerID, level: CleanupLevel.off.rawValue, outcome: "skipped")
            )
        }
        let clock = ContinuousClock()
        let start = clock.now
        let phrases = SnippetExpander(
            snippets: settings.pipelineOptions.snippets ? inputs.snippets : [],
            now: inputs.now, clipboard: clipboard)
        let spoken = phrases.matchingTriggers(in: transcribed.text)
        var options = settings.pipelineOptions
        options.snippets = false
        // Swearing removal must not cut into a saved spelling's heard form (even one waiting for the model to join it)
        // or a snippet trigger heard in the text.
        // The same goes for written spellings and snippet text, which the fallback passes run without the dictionary.
        let snippetsOn = settings.pipelineOptions.snippets
        let protectedPhrases =
            inputs.dictionary.flatMap { [$0.heard, $0.written] }
            + (snippetsOn ? inputs.snippets.flatMap { [$0.trigger, $0.expansion] } : [])
        let protectedWords = inputs.dictionary.map(\.written) + (snippetsOn ? inputs.snippets.map(\.expansion) : [])

        /// A take delivered as heard still loses its swearing.
        func asHeard(_ text: String) -> TextPipelineResult {
            guard options.profanity, options.style == .formal else { return TextPipelineResult(text: text) }
            var only = TextPipelineOptions.none
            only.profanity = true
            only.style = options.style
            return textPipeline.run(
                TextPipelineInput(
                    text: text, options: only, protectedPhrases: protectedPhrases, protectedWords: protectedWords,
                    language: transcribed.language))
        }

        func deterministic(_ dictionary: [DictionaryRule], startedAt start: ContinuousClock.Instant)
            -> (result: TextPipelineResult, expanded: StageResult, expected: [String], ms: Double)
        {
            var result = textPipeline.run(
                TextPipelineInput(
                    text: transcribed.text, dictionary: dictionary, snippets: [], context: context,
                    now: inputs.now, clipboard: clipboard, options: options, protectedPhrases: protectedPhrases,
                    protectedWords: protectedWords, codingTarget: codingTarget, language: transcribed.language
                ))
            // Cleanup may remove a filler or format a number that is part of a saved trigger.
            // Keep the spoken trigger intact rather than silently losing its replacement.
            if !spoken.isEmpty, phrases.matchingTriggers(in: result.text) != spoken {
                result = asHeard(transcribed.text)
            }
            let expanded = phrases.apply(result.text)
            let expected = phrases.matchingTriggers(in: result.text)
            let elapsed = clock.now - start
            let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            return (result, expanded, expected, ms)
        }

        let budget = cleanupBudget + cleanupBudgetPerWord * Double(TextMetrics.wordCount(transcribed.text))
        let dictionary = inputs.dictionary.filter { !settings.level.needsModel || smart == nil || !$0.isJoinedSpelling }
        let (result, expanded, expected, ms) = deterministic(dictionary, startedAt: start)
        var record = CleanupRecord(
            cleanerID: Self.cleanerID, level: CleanupLevel.basic.rawValue, style: settings.styleName,
            ms: Int(ms.rounded()), outcome: "ok"
        )
        func timedOut() -> CleanedDictation {
            let heard = asHeard(transcribed.text)
            let expanded = phrases.apply(heard.text)
            return CleanedDictation(
                text: expanded.text, edits: transcribed.guardEdits + heard.edits + expanded.edits, cleanup: record)
        }
        if ms > budget {
            Log.app.error("cleanup took \(ms, format: .fixed(precision: 1)) ms; delivering the guarded text")
            record.outcome = "timeout"
            return timedOut()
        }
        // A note can name a saved phrase's trigger, which says what a secure take said.
        if !secure { for note in result.notes { Log.app.info("cleanup note: \(note, privacy: .public)") } }
        let edits = transcribed.guardEdits + result.edits
        // How many edits a secure take needed says something about what it said.
        cleanupDiagnostic("cleanup ok ms=\(String(format: "%.2f", ms))" + (secure ? "" : " edits=\(edits.count)"))

        let level = settings.level
        guard level.needsModel, !result.text.isEmpty, let smart else {
            return CleanedDictation(text: expanded.text, edits: edits + expanded.edits, cleanup: record)
        }
        // Joined saved spellings were held back for the model. Whenever its text isn't used, redo the
        // deterministic pass with the full dictionary so they still apply.
        func fullDictionaryFallback(modelMs: Int = 0) -> CleanedDictation? {
            guard dictionary.count != inputs.dictionary.count else { return nil }
            let fallback = deterministic(inputs.dictionary, startedAt: clock.now)
            let totalMs = ms + fallback.ms
            record.ms = Int(totalMs.rounded()) + modelMs
            if totalMs > budget {
                Log.app.error("Basic fallback took \(totalMs, format: .fixed(precision: 1)) ms; delivering the guarded text")
                // A model that wasn't ready is the diagnosis; the retry's overrun doesn't replace it.
                if record.outcome != "model-not-ready" { record.outcome = "timeout" }
                return timedOut()
            }
            return CleanedDictation(
                text: fallback.expanded.text,
                edits: transcribed.guardEdits + fallback.result.edits + fallback.expanded.edits, cleanup: record)
        }
        // The model skips a take this long, so there is nothing to wait for it to load for. The row says what it would
        // have after that wait.
        guard TextMetrics.wordCount(result.text) <= SmartCleanup.maxWords else {
            if let model = await smart.installedCleaner(for: level) {
                record.cleanerID = model.id
                record.cleanerRev = model.revision
                record.level = level.rawValue
                record.outcome = SmartOutcome.skipped.rawValue
            } else {
                record.outcome = "model-not-ready"
            }
            if let fallback = fullDictionaryFallback() { return fallback }
            return CleanedDictation(text: expanded.text, edits: edits + expanded.edits, cleanup: record)
        }
        guard
            let delivery = await smart.runReady(
                SmartCleanupRequest(
                    text: result.text, level: level, style: settings.style, destination: destination,
                    dictionary: inputs.dictionary, snippets: [], context: context, appName: appName,
                    protectedPhrases: protectedPhrases, language: transcribed.language, contextNames: hintNames,
                    instructions: settings.instructions
                ), waitingUpTo: SmartCleanup.defaultBudget(words: TextMetrics.wordCount(result.text)))
        else {
            record.outcome = "model-not-ready"
            if let fallback = fullDictionaryFallback() { return fallback }
            return CleanedDictation(text: expanded.text, edits: edits + expanded.edits, cleanup: record)
        }
        let model = delivery.model
        let modelResult = delivery.result
        record.cleanerID = model.id
        record.cleanerRev = model.revision
        record.level = level.rawValue
        record.ms = (record.ms ?? 0) + modelResult.milliseconds
        record.outcome = modelResult.outcome.rawValue
        record.promptSha = modelResult.promptSHA
        smartDiagnostic("smart cleanup \(modelResult.outcome.rawValue) ms=\(modelResult.milliseconds)")
        if modelResult.outcome != .ok, let fallback = fullDictionaryFallback(modelMs: modelResult.milliseconds) {
            return fallback
        }
        let final = phrases.apply(modelResult.text)
        guard phrases.matchingTriggers(in: modelResult.text) == expected else {
            record.outcome = "guard-rejected"
            if let fallback = fullDictionaryFallback(modelMs: modelResult.milliseconds) { return fallback }
            return CleanedDictation(text: expanded.text, edits: edits + expanded.edits, cleanup: record)
        }
        let modelEdits = (modelResult.edit(from: result.text).map { [$0] } ?? []) + modelResult.postEdits
        return CleanedDictation(
            text: final.text, edits: edits + modelEdits + final.edits, cleanup: record,
            deterministicText: final.text == expanded.text ? nil : expanded.text)
    }

    static let cleanerID = "deterministic"

    /// The cleanup left nothing (the dictation was only fillers): the row ends as empty, its edits kept.
    func finishEmpty(_ cleaned: CleanedDictation, session: DictationSession) async {
        if !cleaned.edits.isEmpty, !session.meantSecure {
            let edits = storedEdits(cleaned.edits, session: session)
            await write(session, "appendEdits") { try await $0.appendEdits(session.id, edits) }
        }
        await finish(session, .empty)
    }

    /// Ms from the session's key-down to now, on the clock every stage time uses.
    func elapsedMs(since session: DictationSession) -> Int {
        clock.milliseconds(from: session.keyDownAt, to: clock.nowNanos())
    }

    func recordInsertion(
        _ result: DeliveryResult, session: DictationSession, cleaned: CleanedDictation? = nil, heldBack: TranscriptionRecord? = nil
    ) async {
        let insertDoneMs = clock.milliseconds(from: session.keyDownAt, to: clock.nowNanos())
        // A secure field keeps nothing of the take: the row is written with no text and scrubbed in one transaction, then its audio goes.
        // So does a take meant for one that never went into a field. Otherwise Secure Input alone (the field isn't confirmed
        // secure) is an ordinary take that didn't land, text kept.
        if result.outcome == .secureDiscard && !result.secureInputBlocked || session.meantSecure && !result.wentIn {
            await write(session, "finishSecureTake") { store in
                try await store.finishSecureTake(
                    session.id,
                    InsertionRecord(
                        finalText: "", method: result.storeMethod, outcome: result.storeOutcome, focusMoved: result.focusMoved,
                        insertDoneMs: insertDoneMs, target: result.target.map { session.storedTarget($0.target) }, keepsText: false))
            }
            archive?.remove(id: session.id)
            return
        }
        // A secure take that went in keeps its words after all. Before the insertion, which moves the row's status on.
        if let heldBack {
            await write(session, "recordTranscription") { try await $0.recordTranscription(session.id, heldBack) }
        }
        let keptText = result.secureInputBlocked ? (cleaned?.text ?? result.finalText) : result.finalText
        await write(session, "recordInsertion") { store in
            try await store.recordInsertion(
                session.id,
                InsertionRecord(
                    finalText: keptText, detText: cleaned?.deterministicText ?? cleaned?.text, cleanup: cleaned?.cleanup, method: result.storeMethod,
                    outcome: result.storeOutcome, focusMoved: result.focusMoved, pasteReceiptMs: result.pasteReceiptMs,
                    insertDoneMs: insertDoneMs,
                    target: result.target.map { session.storedTarget($0.target) },
                    keepsText: !session.scrubsText,
                    translatedTo: cleaned?.translatedTo
                ))
        }
        if let edits = cleaned?.edits, !edits.isEmpty {
            let stored = storedEdits(edits, session: session)
            await write(session, "appendEdits") { try await $0.appendEdits(session.id, stored) }
        }
    }

    /// The read-back of a paste ended: the row's outcome becomes confirmed, not landed or stays unknown.
    func recordVerdict(_ session: DictationSession, _ verification: PasteVerification) async {
        await write(session, "recordInsertVerdict") { store in
            try await store.recordInsertVerdict(
                session.id, outcome: verification.verdict.storeOutcome, pasteReceiptMs: verification.receiptMs
            )
        }
    }

    /// The hold became a hands-free recording: the row opened as hold/fn says so now.
    func recordLock(_ session: DictationSession, trigger: DictationTrigger) async {
        await write(session, "recordLock") { store in
            try await store.recordLock(session.id, mode: .handsFree, trigger: trigger)
        }
    }

    /// An Undo runs a cancelled dictation after all: its row goes back to started.
    func reopen(_ session: DictationSession) async {
        await write(session, "reopen") { store in try await store.reopen(session.id) }
    }

    /// Ends a take with no insertion. One meant for a password field keeps no text and no audio: an Undo or Insert card
    /// runs from the samples it holds in memory.
    func finish(_ session: DictationSession, _ status: DictationStatus, errorMessage: String? = nil) async {
        if session.meantSecure {
            await write(session, "finishSecure") { store in
                try await store.finishSecure(session.id, status: status, errorMessage: errorMessage)
            }
            removeAudio(of: session.id)
            return
        }
        await write(session, "finish") { store in
            try await store.finish(session.id, status: status, errorMessage: errorMessage)
        }
    }

    @discardableResult private func write(
        _ session: DictationSession, _ label: String, _ body: (any DictationStoring) async throws -> Void
    ) async -> Bool {
        guard let store, session.rowOpen else { return false }
        do {
            try await body(store)
            return true
        } catch {
            Log.app.error("store \(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
