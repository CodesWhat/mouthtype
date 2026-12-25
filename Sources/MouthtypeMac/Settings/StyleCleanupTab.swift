import SwiftUI
import MouthtypeCore
import Translation

/// The Cleanup tab: the level for every take in every app, each with the same messy take as it comes out, and the contexts that
/// override it.
struct StyleCleanupTab: View {
    @Bindable var model: SettingsModel
    var actions: SettingsActions
    var open: (StyleContextID) -> Void = { _ in }

    private let basic = StyleSamples.basicOutput()
    /// Set by the Download button; the view's translation task then asks Apple for the languages.
    @State private var download: TranslationSession.Configuration?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    DesignEyebrow("Cleanup · every take, in every app")
                    Spacer(minLength: 8)
                    Text("RUNS ON THIS MAC").font(DesignFont.mono(DesignFont.eyebrow)).tracking(0.8).foregroundStyle(DesignPalette.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .top, spacing: 12) {
                    ForEach(CleanupLevel.allCases, id: \.rawValue) { level in card(level) }
                }
            }
            differences
            spokenTone
            translation
            instructions
            if model.showsFastLanguageNote {
                Text(DictationLanguageSetting.fastEnglishOnlyNote)
                    .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                    .accessibilityIdentifier("style-fast-language-note")
            }
            Text("Fast and Thorough run on this Mac. Takes use Basic until a model is ready.\(modelNote)")
                .font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
        }
    }

    // MARK: Level cards

    private func card(_ level: CleanupLevel) -> some View {
        let selected = model.cleanup.level == level
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                model.setLevel(level)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(level.title).font(DesignFont.serif(20)).foregroundStyle(DesignPalette.ink).fixedSize(horizontal: false, vertical: true)
                    Text(blurb(level)).font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(sample(level)).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink2).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 11).padding(.vertical, 9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(DesignPalette.bg))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(level.title) cleanup").accessibilityValue(sample(level))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("style-level-" + level.rawValue)
            status(level, selected: selected)
        }
        .padding(.top, 14).padding(.horizontal, 14).padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(DesignPalette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? DesignPalette.ink : DesignPalette.hair2, lineWidth: selected ? 1.5 : 1))
        .overlay(alignment: .topTrailing) { if selected { StyleCheck().padding(12) } }
    }

    private func blurb(_ level: CleanupLevel) -> String {
        switch level {
        case .off: "Exactly what you said, mistakes and all."
        case .basic: "Fillers, numbers and tidy-ups. Nothing reworded."
        case .light: "Self-corrections and repeats fixed by a small local model."
        case .medium: "A bigger local model for long, messy takes. Slower."
        }
    }

    private func sample(_ level: CleanupLevel) -> String {
        switch level {
        case .off: StyleSamples.messyEngine
        case .basic: basic
        case .light: StyleSamples.fastExample
        case .medium: StyleSamples.thoroughExample
        }
    }

    @ViewBuilder private func status(_ level: CleanupLevel, selected: Bool) -> some View {
        if !level.needsModel {
            statusText("NO MODEL · INSTANT")
        } else if selected, let cleaner = actions.cleaner {
            switch cleaner.state {
            case .ready:
                HStack(spacing: 6) {
                    Circle().fill(DesignPalette.success).frame(width: 6, height: 6).accessibilityHidden(true); statusText("READY")
                }
            case .absent, .failed:
                HStack(spacing: 8) {
                    statusText(cleaner.state == .absent ? "NOT DOWNLOADED" : "FAILED")
                    Button("DOWNLOAD…") {
                        let target = cleaner.downloadTarget
                        if CleanupModelDownloadConfirmation.askToDownload(name: target.modelName, sizeMB: target.downloadSizeMB) { target.startDownload() }
                    }.buttonStyle(.plain).font(DesignFont.mono(DesignFont.eyebrow)).tracking(0.8).foregroundStyle(DesignPalette.ink)
                        .underline().accessibilityLabel("Download the cleanup model")
                }
            case .downloading(let fraction):
                HStack(spacing: 8) {
                    statusText("DOWNLOADING \(Int(fraction * 100))%")
                    Button("CANCEL") { cleaner.cancelDownload() }.buttonStyle(.plain).font(DesignFont.mono(DesignFont.eyebrow)).tracking(0.8)
                        .foregroundStyle(DesignPalette.ink).underline().accessibilityLabel("Cancel the model download")
                }
            case .loading: statusText("LOADING")
            case .unloaded: statusText("DOWNLOADED · LOADS WHEN NEEDED")
            }
        } else {
            statusText("LOCAL MODEL · EXAMPLE")
        }
    }

    private func statusText(_ text: String) -> some View {
        Text(text).font(DesignFont.mono(DesignFont.eyebrow)).tracking(0.8).foregroundStyle(DesignPalette.ink3).fixedSize(horizontal: false, vertical: true)
    }

    /// The model's full state line, including the failure message a short status can't carry.
    private var modelNote: String {
        guard let cleaner = actions.cleaner else { return "" }
        let name = cleaner.modelName
        switch cleaner.state {
        case .absent: return " \(name) is not downloaded."
        case .downloading(let fraction): return " \(name) is downloading: \(Int(fraction * 100))%."
        case .loading: return " \(name) is loading."
        case .unloaded: return " \(name) is downloaded and loads when needed."
        case .ready: return " \(name) is ready."
        case .failed(let message): return " \(name): \(message)"
        }
    }

    // MARK: Tone by voice

    private var spokenTone: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesignEyebrow("Tone · by voice")
            DesignCard {
                ModalToggleRow(
                    title: "Switch tone by voice",
                    detail: "Start a take with \"formal mode\", \"casual mode\" or \"very casual mode\", and pause after it. That take is cleaned in that tone. The phrase is cut from the text.",
                    isOn: Binding(get: { model.spokenToneEnabled }, set: { model.setSpokenToneEnabled($0) }),
                    identifier: "style-spoken-tone")
                ForEach(ToneShortcut.tones, id: \.rawValue) { tone in toneShortcutRow(tone) }
            }
            if let notice = model.toneShortcutNotice {
                Text(notice).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                    .accessibilityIdentifier("style-tone-shortcut-notice")
            }
        }
    }

    private func toneShortcutRow(_ tone: StylePreset) -> some View {
        DesignRow(
            title: "\(tone.title) shortcut",
            detail: tone == .formal
                ? "Optional. One press starts a take in this tone and the next press ends it. Hold mode isn't supported." : ""
        ) {
            DesignPopup(
                title: "\(tone.title) shortcut",
                selection: Binding(
                    get: { (model.toneShortcuts[tone] ?? .off).rawValue },
                    set: { if let value = ToneShortcut.Choice(rawValue: $0) { model.setToneShortcut(value, for: tone) } }),
                choices: ToneShortcut.Choice.allCases.map { DesignChoice(ToneShortcut.displayName($0, tone: tone), $0.rawValue) }
            )
            .accessibilityIdentifier("style-tone-shortcut-\(tone.rawValue)")
        }
    }

    // MARK: Translation

    private var translation: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesignEyebrow("Translation")
            DesignCard {
                translateTargetRow
                translateShortcutRow
            }
            if let notice = model.translateShortcutNotice {
                Text(notice).font(DesignFont.sans(DesignFont.caption)).foregroundStyle(DesignPalette.ink3)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                    .accessibilityIdentifier("style-translate-shortcut-notice")
            }
        }
    }

    private var translateTargetRow: some View {
        DesignRow(title: "Translate to", detail: model.translationStatusText) {
            if let source = model.translationDownloadSource {
                Button("Download") { startDownload(source) }.buttonStyle(.plain)
                    .font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.ink).underline()
                    .accessibilityLabel("Download the translation language")
                    .accessibilityIdentifier("style-translate-download")
            }
            DesignPopup(
                title: "Translate to",
                selection: Binding(get: { model.translateTarget }, set: { model.setTranslateTarget($0) }),
                choices: targetChoices
            )
            .accessibilityIdentifier("style-translate-target")
        }
        .task(id: model.translationPair) {
            download = nil
            await model.loadTranslation()
        }
        .translationTask(download) { @Sendable [model] session in
            // Declined or failed downloads leave the row saying it isn't installed.
            try? await session.prepareTranslation()
            await model.loadTranslation()
        }
    }

    /// The saved language stays listed while the lookup hasn't answered.
    private var targetChoices: [DesignChoice<String>] {
        var choices = [DesignChoice("Not set", "")] + model.translationLanguages
        if !choices.contains(where: { $0.value == model.translateTarget }) {
            let name = DictationLanguage.name(forAppleIdentifier: model.translateTarget) ?? model.translateTarget
            choices.append(DesignChoice(name, model.translateTarget))
        }
        return choices
    }

    private func startDownload(_ source: DictationLanguage) {
        download = Self.nextDownload(
            after: download, from: Locale.Language(identifier: source.appleCode),
            to: Locale.Language(identifier: model.translateTarget))
    }

    /// Asking for the same pair again runs the task again; the next missing language gets a configuration of its own.
    static func nextDownload(
        after current: TranslationSession.Configuration?, from source: Locale.Language, to target: Locale.Language
    ) -> TranslationSession.Configuration {
        guard var next = current, next.source == source, next.target == target else {
            return TranslationSession.Configuration(source: source, target: target)
        }
        next.invalidate()
        return next
    }

    private var translateShortcutRow: some View {
        DesignRow(
            title: "Translate shortcut",
            detail: "Optional. One press starts a take that is translated and the next press ends it. Hold mode isn't supported."
        ) {
            DesignPopup(
                title: "Translate shortcut",
                selection: Binding(
                    get: { model.translateShortcut.rawValue },
                    set: { if let value = TranslateShortcut.Choice(rawValue: $0) { model.setTranslateShortcut(value) } }),
                choices: TranslateShortcut.Choice.allCases.map { DesignChoice(TranslateShortcut.displayName($0), $0.rawValue) }
            )
            .accessibilityIdentifier("style-translate-shortcut")
        }
    }

    // MARK: Instructions

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesignEyebrow("Instructions · Thorough only")
            DesignCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Tell Thorough how your text should read. Apps and websites can have their own.")
                        .font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    StyleInstructionsEditor(
                        saved: CleanupInstructions.normalize(model.cleanup.instructions), placeholder: StyleContextID.other.instructionsExample,
                        label: "Instructions for every app", identifier: "style-instructions-global",
                        unsaved: { model.noteInstructions("style-instructions-global", unsaved: $0) }
                    ) { model.setInstructions($0 ?? "") }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
            }
        }
    }

    // MARK: Differences

    private var differences: some View {
        let styles = model.appStyles
        let overrides = styles.contexts.overridingLevels
        let following = StyleContextID.allCases.filter { id in !overrides.contains { $0.context == id } }
        let ownLevels = styles.entries.filter { $0.level != nil }.count + styles.websites.filter { $0.level != nil }.count
        return VStack(alignment: .leading, spacing: 8) {
            DesignEyebrow("Where it's different")
            DesignCard {
                ForEach(overrides, id: \.context) { override in
                    DesignRow(title: override.context.title, detail: detail(override.context)) {
                        Text(override.level.title.uppercased()).font(DesignFont.mono(11)).foregroundStyle(DesignPalette.ink)
                        Button("Change on its tab") { open(override.context) }.buttonStyle(.plain)
                            .font(DesignFont.sans(DesignFont.detail)).foregroundStyle(DesignPalette.ink).underline()
                    }
                }
                if ownLevels > 0 {
                    DesignRow(
                        title: "\(ownLevels) of your own app or website \(ownLevels == 1 ? "rule sets" : "rules set") a cleanup level",
                        detail: "They win over the lists. Look under the matching tab."
                    ) { EmptyView() }
                }
                DesignRow(title: followText(following, level: model.cleanup.level)) {
                    Text("\(following.count) OF \(StyleContextID.allCases.count) FOLLOW").font(DesignFont.mono(DesignFont.eyebrow)).tracking(0.8)
                        .foregroundStyle(DesignPalette.ink3)
                }
            }
        }
    }

    private func detail(_ id: StyleContextID) -> String {
        id == .other ? "Terminals, editors and everything unlisted." : "Apps and websites listed under \(id.title)."
    }

    private func followText(_ ids: [StyleContextID], level: CleanupLevel) -> String {
        if ids.isEmpty { return "Every context sets its own level." }
        let names = ids.map(\.title)
        let list = names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1] : names[0]
        return "\(list) use \(level.title), the level above."
    }
}
