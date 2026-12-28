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
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(CleanupLevel.allCases, id: \.rawValue) { level in card(level) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .contain).accessibilityLabel("Cleanup for every take, in every app")
                PageNote("Fast and Thorough run on this Mac. Takes use Basic until a model is ready.\(modelNote)")
                if model.showsFastLanguageNote {
                    PageNote(DictationLanguageSetting.fastEnglishOnlyNote).accessibilityIdentifier("style-fast-language-note")
                }
            }
            differences
            spokenTone
            translation
            stranded
            instructions
        }
    }

    // MARK: Level cards

    private func card(_ level: CleanupLevel) -> some View {
        let selected = model.cleanup.level == level
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                model.setLevel(level)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    ChoiceCardTitle(title: level.title, selected: selected)
                    PageNote(blurb(level)).frame(minHeight: 56, alignment: .topLeading)
                    Text(sample(level)).font(DesignFont.sans(13.5)).foregroundStyle(DesignPalette.ink).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(level.title) cleanup").accessibilityValue(sample(level))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("style-level-" + level.rawValue)
            status(level, selected: selected)
        }
        .choiceCard(selected: selected)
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
            PageNote("No model, instant")
        } else if selected, let cleaner = actions.cleaner {
            switch cleaner.state {
            case .ready:
                HStack(spacing: 6) {
                    Circle().fill(DesignPalette.success).frame(width: 6, height: 6).accessibilityHidden(true); PageNote("Ready")
                }
            case .absent, .failed:
                VStack(alignment: .leading, spacing: 4) {
                    PageNote(cleaner.state == .absent ? "Not downloaded" : "Failed")
                    Button("Download…") {
                        let target = cleaner.downloadTarget
                        if CleanupModelDownloadConfirmation.askToDownload(name: target.modelName, sizeMB: target.downloadSizeMB) { target.startDownload() }
                    }.buttonStyle(.designSecondary).accessibilityLabel("Download the cleanup model")
                }
            case .downloading(let fraction):
                VStack(alignment: .leading, spacing: 4) {
                    PageNote("Downloading \(Int(fraction * 100))%")
                    Button("Cancel") { cleaner.cancelDownload() }.buttonStyle(.designSecondary).accessibilityLabel("Cancel the model download")
                }
            case .loading: PageNote("Loading")
            case .unloaded: PageNote("Downloaded, loads when needed")
            }
        } else {
            PageNote("Local model, example")
        }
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
            PageSection(title: "Tone by voice") {
                PageRow(
                    title: "Switch tone by voice",
                    detail: "Start a take with \u{201C}formal mode\u{201D}, \u{201C}casual mode\u{201D} or \u{201C}very casual mode\u{201D}, then pause."
                ) {
                    Toggle("Switch tone by voice", isOn: Binding(get: { model.spokenToneEnabled }, set: { model.setSpokenToneEnabled($0) }))
                        .labelsHidden().toggleStyle(.designSwitch).accessibilityIdentifier("style-spoken-tone")
                }
                ForEach(ToneShortcut.tones, id: \.rawValue) { tone in toneShortcutRow(tone) }
            }
            if let notice = model.toneShortcutNotice { PageNote(notice).accessibilityIdentifier("style-tone-shortcut-notice") }
        }
    }

    private func toneShortcutRow(_ tone: StylePreset) -> some View {
        PageRow(
            title: "\(tone.title) shortcut",
            detail: tone == .formal ? "Optional. One press starts a take in this tone, the next ends it." : nil
        ) {
            DesignPopup(
                title: "\(tone.title) shortcut",
                selection: Binding(
                    get: { (model.toneShortcuts[tone] ?? .off).rawValue },
                    set: { if let value = ToneShortcut.Choice(rawValue: $0) { model.setToneShortcut(value, for: tone) } }),
                choices: ToneShortcut.Choice.allCases.map { DesignChoice(ToneShortcut.displayName($0, tone: tone), $0.rawValue) },
                width: 164, large: true
            )
            .accessibilityIdentifier("style-tone-shortcut-\(tone.rawValue)")
        }
    }

    // MARK: Translation

    private var translation: some View {
        VStack(alignment: .leading, spacing: 8) {
            PageSection(title: "Translation") {
                translateTargetRow
                translateShortcutRow
            }
            if let notice = model.translateShortcutNotice { PageNote(notice).accessibilityIdentifier("style-translate-shortcut-notice") }
        }
    }

    private var translateTargetRow: some View {
        PageRow(title: "Translate to", detail: model.translationStatusText) {
            if let source = model.translationDownloadSource {
                Button("Download") { startDownload(source) }.buttonStyle(.designSecondaryLarge)
                    .accessibilityLabel("Download the translation language")
                    .accessibilityIdentifier("style-translate-download")
            }
            DesignPopup(
                title: "Translate to",
                selection: Binding(get: { model.translateTarget }, set: { model.setTranslateTarget($0) }),
                choices: targetChoices, width: 164, maxWidth: 240, large: true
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
        PageRow(
            title: "Translate shortcut",
            detail: "Optional. One press starts a take that is translated, the next ends it."
        ) {
            DesignPopup(
                title: "Translate shortcut",
                selection: Binding(
                    get: { model.translateShortcut.rawValue },
                    set: { if let value = TranslateShortcut.Choice(rawValue: $0) { model.setTranslateShortcut(value) } }),
                choices: TranslateShortcut.Choice.allCases.map { DesignChoice(TranslateShortcut.displayName($0), $0.rawValue) },
                width: 164, large: true
            )
            .accessibilityIdentifier("style-translate-shortcut")
        }
    }

    // MARK: Instructions

    /// Drafts whose app or website is no longer listed, so there is no row left to open.
    @ViewBuilder private var stranded: some View {
        let drafts = model.strandedInstructions
        if !drafts.isEmpty {
            PageSection(title: "Unsaved instructions") {
                ForEach(drafts, id: \.editor) { entry in
                    let name = entry.draft.name ?? "Removed row"
                    PageRow(title: name, detail: entry.draft.text) {
                        Button("Discard") { model.keepInstructions(entry.editor, nil, saved: nil) }.buttonStyle(.designSecondary)
                            .accessibilityLabel("Discard unsaved instructions for \(name)")
                    }
                }
            }
        }
    }

    private var instructions: some View {
        PageSection(title: "Instructions, Thorough only") {
            VStack(alignment: .leading, spacing: 8) {
                PageNote("Tell Thorough how your text should read. Apps and websites can have their own.")
                StyleInstructionsEditor(
                    saved: CleanupInstructions.normalize(model.cleanup.instructions), placeholder: StyleContextID.other.instructionsExample,
                    label: "Instructions for every app", identifier: "style-instructions-global", model: model
                ) { model.setInstructions($0 ?? "") }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
    }

    // MARK: Differences

    private var differences: some View {
        let styles = model.appStyles
        let overrides = styles.contexts.overridingLevels
        let following = StyleContextID.allCases.filter { id in !overrides.contains { $0.context == id } }
        let ownLevels = styles.entries.filter { $0.level != nil }.count + styles.websites.filter { $0.level != nil }.count
        return PageSection(title: "Where it\u{2019}s different") {
            ForEach(overrides, id: \.context) { override in
                PageRow(title: override.context.title, detail: detail(override.context)) {
                    PageNote(override.level.title)
                    Button("Change on its tab") { open(override.context) }.buttonStyle(HomeQuietButtonStyle())
                }
            }
            if ownLevels > 0 {
                PageRow(
                    title: "\(ownLevels) of your own app or website \(ownLevels == 1 ? "rule sets" : "rules set") a cleanup level",
                    detail: "They win over the lists. Look under the matching tab."
                ) { EmptyView() }
            }
            PageRow(title: followText(following, level: model.cleanup.level)) {
                PageNote("\(following.count) of \(StyleContextID.allCases.count) follow").fixedSize()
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
