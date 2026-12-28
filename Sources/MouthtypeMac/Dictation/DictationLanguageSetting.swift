import Foundation
import MouthtypeCore

/// "Dictation language": Auto-detect (the default) or one of the languages the engine covers.
enum DictationLanguageSetting: Equatable, Sendable {
    case auto
    case explicit(DictationLanguage)

    static let key = "dictationLanguage"
    private static let autoValue = "auto"

    static func load(_ defaults: UserDefaults = .standard) -> DictationLanguageSetting {
        guard let value = defaults.string(forKey: key), value != autoValue,
            let language = DictationLanguage(rawValue: value)
        else { return .auto }
        return .explicit(language)
    }

    static func set(_ setting: DictationLanguageSetting, in defaults: UserDefaults = .standard) {
        switch setting {
        case .auto: defaults.set(autoValue, forKey: key)
        case let .explicit(language): defaults.set(language.code, forKey: key)
        }
    }

    static let autoDetectKey = "autoDetectLanguages"

    /// The in-app Auto-detect list, as saved. Nil when none has been saved, so the Mac's list applies.
    static func savedAutoDetectLanguages(_ defaults: UserDefaults = .standard) -> [DictationLanguage]? {
        guard let codes = defaults.stringArray(forKey: autoDetectKey) else { return nil }
        var seen = Set<DictationLanguage>()
        let languages = codes.compactMap(DictationLanguage.init(code:)).filter { seen.insert($0).inserted }
        return languages.isEmpty ? nil : languages
    }

    /// Saves the in-app list in the order given. An empty list is ignored: Auto-detect always keeps one language, so
    /// there is no cleared state for a relaunch to re-seed over.
    static func setAutoDetectLanguages(_ languages: [DictationLanguage], in defaults: UserDefaults = .standard) {
        guard !languages.isEmpty else { return }
        defaults.set(languages.map(\.code), forKey: autoDetectKey)
    }

    /// One-time migration: an upgrading user's list starts as their Mac's candidates, so Auto-detect behaves as before.
    /// Does nothing once a list is saved.
    static func seedAutoDetectLanguages(
        _ defaults: UserDefaults = .standard, preferredLanguages: [String] = Locale.preferredLanguages
    ) {
        guard defaults.object(forKey: autoDetectKey) == nil else { return }
        setAutoDetectLanguages(macCandidates(preferredLanguages: preferredLanguages), in: defaults)
    }

    /// The Mac's preferred languages the engine supports, in order and without repeats. English is added last when the
    /// Mac doesn't list it, so a Mac that doesn't prefer English still recognizes it. The first entry is the primary
    /// language, the fallback for a take that can't be told apart. English-only Macs get `[.english]`.
    static func macCandidates(preferredLanguages: [String] = Locale.preferredLanguages) -> [DictationLanguage] {
        var seen = Set<DictationLanguage>()
        var result = preferredLanguages.compactMap(DictationLanguage.init(code:)).filter { seen.insert($0).inserted }
        if !seen.contains(.english) { result.append(.english) }
        return result
    }

    /// What Auto-detect chooses among: the in-app list when one is saved, the Mac's list otherwise.
    static func candidates(
        preferredLanguages: [String] = Locale.preferredLanguages, defaults: UserDefaults = .standard
    ) -> [DictationLanguage] {
        savedAutoDetectLanguages(defaults) ?? macCandidates(preferredLanguages: preferredLanguages)
    }

    /// The setting's value as the picker stores it: "auto" or a language code.
    var pickerValue: String {
        switch self {
        case .auto: Self.autoValue
        case let .explicit(language): language.code
        }
    }

    /// The setting for a picker value. Nil for anything that isn't Auto-detect or a supported language.
    init?(pickerValue: String) {
        if pickerValue == Self.autoValue {
            self = .auto
        } else if let language = DictationLanguage(rawValue: pickerValue) {
            self = .explicit(language)
        } else {
            return nil
        }
    }

    /// True for an explicit language other than English, where English-only cleanup stages and Fast don't run.
    var isExplicitNonEnglish: Bool {
        if case let .explicit(language) = self { return !language.isEnglish }
        return false
    }

    /// Weaker Parakeet languages and the new Whisper languages that still need fluent-speaker acceptance.
    static let betaLanguages: Set<DictationLanguage> = [
        .lithuanian, .maltese, .latvian, .slovenian, .greek, .japanese, .hindi, .tamil, .arabic, .catalan, .chinese, .hebrew,
        .indonesian, .korean, .malay, .norwegian, .turkish, .vietnamese,
    ]

    /// Auto-detect, English, then the remaining languages by English name, with Beta labels where validation is limited.
    static var pickerChoices: [DesignChoice<String>] {
        let others = DictationLanguage.allCases.filter { !$0.isEnglish }.sorted { $0.englishName < $1.englishName }
        return [DesignChoice("Auto-detect", autoValue), DesignChoice(DictationLanguage.english.englishName, DictationLanguage.english.code)]
            + others.map { DesignChoice(betaLanguages.contains($0) ? "\($0.englishName) (Beta)" : $0.englishName, $0.code) }
    }

    var usesWhisper: Bool { request().speechEngineID == WhisperEngine.turboID }

    /// `usesWhisper` for a given Auto-detect list, so Settings can derive it from observable state.
    func usesWhisper(candidates: [DictationLanguage]) -> Bool {
        request(candidates: candidates).speechEngineID == WhisperEngine.turboID
    }

    var detailText: String { detailText(usesWhisper: usesWhisper) }

    func detailText(usesWhisper: Bool) -> String {
        let base = self == .auto ? Self.autoDetail : Self.detail
        return usesWhisper ? base + " Uses Whisper Turbo (about 1.6 GB to download). Live words aren’t available." : base
    }

    static let fastEnglishOnlyNote = "Fast cleanup is English only. Using Basic for this language."

    static let autoDetail = "Detected from your speech. Some cleanup steps are English only."
    static let detail = "Some cleanup steps are English only."
    /// The per-language breakdown behind the info button on the Language row.
    static let infoText =
        "Auto-detect picks the language from what you said, among the languages in your Auto-detect list (English and your Mac\u{2019}s preferred languages until you change it).\n\n"
        + "English runs every cleanup rule. Other languages get punctuation, capitalization, your dictionary and snippets. Thorough runs in supported languages. "
        + "Fast, spoken commands, number formatting and filler removal are English only for now.\n\n"
        + "Match keyboard uses the language of your current keyboard layout for each take, when Mouthtype supports it and its speech model is loaded. Otherwise this setting applies, and it is never changed.\n\n"
        + "Some languages, such as Chinese, Japanese, Korean, Arabic and Hindi, use Whisper Turbo, a separate on-device speech model of about 1.6 GB. "
        + "The line under Language says so when your choice needs it. Live words aren’t available with it, and these languages use Basic cleanup.\n\n"
        + "(Beta) in the list marks a language with less testing."

    /// What the engine and pipeline are told for a take.
    func request(
        preferredLanguages: [String] = Locale.preferredLanguages, defaults: UserDefaults = .standard
    ) -> DictationLanguageRequest {
        request(candidates: Self.candidates(preferredLanguages: preferredLanguages, defaults: defaults))
    }

    func request(candidates: [DictationLanguage]) -> DictationLanguageRequest {
        switch self {
        case .auto: .auto(candidates: candidates)
        case let .explicit(language): .explicit(language)
        }
    }
}
