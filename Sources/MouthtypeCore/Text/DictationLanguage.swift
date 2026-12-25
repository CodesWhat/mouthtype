import Foundation

/// The languages the shipped speech engines cover. Raw value is the BCP 47 language code.
///
/// A nil language anywhere in the text pipeline means English, so callers that never set one behave as before.
public enum DictationLanguage: String, Sendable, Codable, CaseIterable, Hashable {
    case arabic = "ar"
    case bulgarian = "bg"
    case catalan = "ca"
    case chinese = "zh"
    case croatian = "hr"
    case czech = "cs"
    case danish = "da"
    case dutch = "nl"
    case english = "en"
    case estonian = "et"
    case finnish = "fi"
    case french = "fr"
    case german = "de"
    case greek = "el"
    case hebrew = "he"
    case hindi = "hi"
    case hungarian = "hu"
    case indonesian = "id"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case latvian = "lv"
    case lithuanian = "lt"
    case malay = "ms"
    case maltese = "mt"
    /// Bokmål. "no" is Whisper's code for it; Apple's is "nb".
    case norwegian = "no"
    case polish = "pl"
    case portuguese = "pt"
    case romanian = "ro"
    case slovak = "sk"
    case slovenian = "sl"
    case spanish = "es"
    case swedish = "sv"
    case russian = "ru"
    case tamil = "ta"
    case turkish = "tr"
    case ukrainian = "uk"
    case vietnamese = "vi"

    public var code: String { rawValue }

    public var requiresWhisper: Bool {
        switch self {
        case .arabic, .catalan, .chinese, .hebrew, .hindi, .indonesian, .japanese, .korean, .malay, .norwegian, .tamil, .turkish,
            .vietnamese:
            true
        default: false
        }
    }

    /// The identifiers Apple's frameworks know this language by, the usual one first. Chinese goes by its two scripts.
    public var appleCodes: [String] {
        switch self {
        case .chinese: ["zh-Hans", "zh-Hant"]
        case .norwegian: ["nb"]
        default: [rawValue]
        }
    }

    /// The one identifier to hand an Apple API. Chinese is Simplified, which is what the speech model writes.
    public var appleCode: String { appleCodes[0] }

    /// The name of an Apple language identifier, with Norwegian called what the language pickers call it.
    public static func name(forAppleIdentifier identifier: String, locale: Locale = .current) -> String? {
        if Locale.Language(identifier: identifier).languageCode?.identifier == "nb" {
            return locale.localizedString(forLanguageCode: norwegian.rawValue)
        }
        return locale.localizedString(forIdentifier: identifier)
    }

    public var isEnglish: Bool { self == .english }

    /// English name, for the picker.
    public var englishName: String {
        Locale(identifier: "en").localizedString(forLanguageCode: rawValue) ?? rawValue
    }

    /// Codes Apple and older systems use for a language listed here under another one. Nynorsk and Cantonese are other
    /// languages and aren't listed.
    private static let aliases = ["nb": "no", "iw": "he", "in": "id"]

    /// The language for a bare code, such as "de" or "nb". Nil when unsupported.
    public init?(bareCode: String) {
        self.init(rawValue: Self.aliases[bareCode] ?? bareCode)
    }

    /// The language for a code or locale identifier such as "de", "de-AT", "pt_BR" or "zh-Hant-TW". Nil when unsupported.
    public init?(code: String) {
        let base = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        self.init(bareCode: base)
    }

    /// Treats nil as English, the rule every stage follows.
    public static func isEnglish(_ language: DictationLanguage?) -> Bool {
        language?.isEnglish ?? true
    }
}
