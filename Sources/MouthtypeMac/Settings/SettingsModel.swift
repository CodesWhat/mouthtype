import AppKit
import CoreText
import MouthtypeCore
import Observation
import UniformTypeIdentifiers

/// What came of moving the input listener to another recording behavior or mouse button.
struct InputChange {
    /// Why it couldn't be done, or nil.
    var error: String?
    /// The change cancelled the take that was recording.
    var cancelledTake = false
}

@MainActor @Observable final class SettingsModel {
    let defaults: UserDefaults
    private let loginItem: LoginItem
    private let onCleanupChanged: @MainActor () -> Void
    private let onSkinChanged: @MainActor (PillSkinKind) -> Void
    private let onRecordingModeChanged: @MainActor (RecordingMode) -> InputChange
    private let onMouseTriggerChanged: @MainActor (MouseTrigger) -> InputChange
    private let onTriggerKeyChanged: @MainActor (TriggerKey) -> Void
    private let readTriggerKeyState: @MainActor () -> TriggerKeyState
    private let onDictationLanguageChanged: @MainActor (DictationLanguageSetting) -> Void
    private let isRecording: @MainActor () -> Bool
    private let onQuietOtherAudioChanged: @MainActor (QuietAudioMode) -> Void
    private let onBoostSavedWordsChanged: @MainActor (Bool) -> Void
    private let onDockIconModeChanged: @MainActor (DockIconMode) -> Void
    private let onVoiceEditShortcutChanged: @MainActor (VoiceEditShortcut) -> Void
    private let onToneShortcutChanged: @MainActor () -> Void
    private let translationAvailability: TranslationAvailability
    private let missingTranslationSources: MissingTranslationSources
    private let onTranslateShortcutChanged: @MainActor () -> Void
    private(set) var capsLockShortcut = false
    private var escapeShortcut = false
    let microphone: MicrophoneSettingsModel
    let dictationHook: DictationHook
    let home: HomeLogModel
    let stats: StatsModel
    /// The editors behind the Saved spellings and Phrases pages. Nil where a model is built without a library, as in most tests.
    let spellings: SpellingEditor?
    let spellingSuggestions: SpellingSuggestionsModel?
    let phrases: PhraseEditor?
    /// The editor behind the Your transforms card on the Transforms page. Nil where a model is built without one.
    let customTransforms: CustomTransformEditor?
    /// Opens or focuses the Transcribe Audio File window, which is separate from this one. Set by the app.
    @ObservationIgnored let openTranscribeWindow: @MainActor () -> Void
    /// Asks whether to throw away an unsaved draft. Injectable so tests can answer without a modal alert.
    @ObservationIgnored var confirmDiscard: @MainActor (DraftExit, DraftKind) -> Bool = SettingsModel.askToDiscard
    /// Why a settings file can't be imported right now, or nil. Set by the app.
    @ObservationIgnored var importBlocker: @MainActor () -> String? = { nil }
    /// What a key types on the current layout, to name an imported shortcut. Tests replace it.
    @ObservationIgnored var keyCharacters: @MainActor (UInt16, Bool) -> String? = { SystemPasteKeyResolver.characters(for: $0, shifted: $1) }
    /// Saves an imported dictation shortcut and moves the input listener to it, returning why it couldn't. Set by the app.
    @ObservationIgnored lazy var applyImportedShortcut: @MainActor (DictationShortcut?) -> String? = { [unowned self] in
        ShortcutSettings.save($0, in: defaults) ? nil : "That shortcut is not valid."
    }
    /// Sets the imported "Identify speakers" choice on the file queue, returning why it couldn't. Set by the app.
    @ObservationIgnored lazy var applyImportedSpeakers: @MainActor (Bool) -> String? = { [unowned self] in
        defaults.set($0, forKey: FileTranscriptionQueue.identifySpeakersKey)
        return nil
    }
    /// Instructions typed but not saved, by editor, so leaving a tab, row or page keeps them.
    struct InstructionDraft: Equatable {
        var text: String
        /// False when it differs from what is saved only in ways saving would drop.
        var isChange: Bool
        /// The app or website it was typed for; nil for the box that covers every app.
        var name: String?
        /// Where it falls among the drafts, oldest first.
        var order: Int
    }
    private(set) var instructionDrafts: [String: InstructionDraft] = [:]
    @ObservationIgnored private var draftsStarted = 0
    /// Counts the style edits that couldn't be saved. `appStylesError` can still show an earlier one's.
    @ObservationIgnored private var refusedStyleEdits = 0
    /// What's typed in the spoken send phrases field and not saved yet. Here and not in the view, so an import or sync waits for it.
    var spokenSendDraft: String?
    /// False while spoken send is off, which hides the field.
    var hasSpokenSendDraft: Bool {
        guard spokenSendEnabled, let spokenSendDraft else { return false }
        return SendAfterInsertSettings.phrases(typed: spokenSendDraft) != spokenSendPhrases
    }
    var unsavedInstructions: Set<String> { Set(instructionDrafts.filter(\.value.isChange).keys) }
    /// The editor whose row Style should open, after Keep Editing.
    var revealedInstructions: String?
    /// Tells which built-in apps Style lists. Tests replace it.
    @ObservationIgnored var appInstalled: (String) -> Bool = StyleRows.isInstalled
    /// While set, style edits land here and nothing is saved.
    @ObservationIgnored private var previewedStyles: AppCleanupStyles?

    /// What `editor` holds now; nil, or the saved text, means there is no draft.
    func keepInstructions(_ editor: String, _ text: String?, saved: String?, name: String? = nil) {
        guard let text, text != saved ?? "" else { instructionDrafts[editor] = nil; return }
        if instructionDrafts[editor] == nil { draftsStarted += 1 }
        instructionDrafts[editor] = InstructionDraft(
            text: text, isChange: CleanupInstructions.normalize(text) != saved, name: name,
            order: instructionDrafts[editor]?.order ?? draftsStarted)
    }

    /// What's saved under `editor` changed. A changed draft stays, to be compared with the new text; an unchanged one goes.
    func followSaved(_ editor: String, _ saved: String?) {
        let draft = instructionDrafts[editor]
        keepInstructions(editor, draft?.isChange == true ? draft?.text : nil, saved: saved, name: draft?.name)
    }

    /// Forgets the drafts saving wouldn't change anything with, for `editor` or for all of them.
    func dropUnchangedDrafts(_ editor: String? = nil) {
        if editor == nil, let draft = spokenSendDraft, SendAfterInsertSettings.phrases(typed: draft) == spokenSendPhrases {
            spokenSendDraft = nil
        }
        instructionDrafts = instructionDrafts.filter { $0.value.isChange || (editor != nil && $0.key != editor) }
    }

    /// Saves or clears what `editor` holds (nil clears) and drops its draft unless the save was refused. The box can't do this
    /// itself by watching what is saved: clearing can take the row, and the box with it.
    func commitInstructions(_ editor: String, _ text: String?, save: (String?) -> Void) {
        let refused = refusedStyleEdits
        save(text)
        if refusedStyleEdits == refused { instructionDrafts[editor] = nil }
    }

    /// The Style context whose tab holds `editor`'s row; nil when no row does, as for the box on the Cleanup tab.
    func instructionsContext(_ editor: String, in styles: AppCleanupStyles? = nil) -> StyleContextID? {
        StyleRows.context(holding: String(editor.dropFirst(StyleInstructionsEditor.prefix.count)), in: styles ?? appStyles, installed: appInstalled)
    }

    /// Unsaved row drafts whose row Style no longer lists, so the Cleanup tab has to.
    var strandedInstructions: [(editor: String, draft: InstructionDraft)] {
        orderedDrafts.filter { $0.editor != StyleInstructionsEditor.global && instructionsContext($0.editor) == nil }
    }

    private var orderedDrafts: [(editor: String, draft: InstructionDraft)] {
        instructionDrafts.filter(\.value.isChange).map { (editor: $0.key, draft: $0.value) }.sorted { $0.draft.order < $1.draft.order }
    }

    /// Where the drafts are, for the question that would drop them: the first, and how many more.
    private func instructionsSubject(_ drafts: [(editor: String, draft: InstructionDraft)]) -> String {
        guard let first = drafts.first else { return "" }
        let subject = first.draft.name.map { "for \($0)" } ?? "on the Cleanup tab"
        return drafts.count == 1 ? subject : "\(subject) and \(drafts.count - 1) more"
    }

    /// Runs `change` on the row `editor` belongs to. When it would take that row off the Style page and the row holds a draft,
    /// it asks first.
    func removeRow(withInstructions editor: String, _ change: () -> Void) {
        guard instructionDrafts[editor] != nil else { return change() }
        previewedStyles = appStyles
        change()
        let after = previewedStyles ?? appStyles
        previewedStyles = nil
        let vanishes = instructionsContext(editor) != nil && instructionsContext(editor, in: after) == nil
        let asked = orderedDrafts.filter { $0.editor == editor }
        if vanishes, !asked.isEmpty, !confirmDiscard(.removing, .instructions(instructionsSubject(asked))) { return }
        change()
        if vanishes, appStylesError == nil { instructionDrafts[editor] = nil }
    }
    /// Export and import of the settings file.
    @ObservationIgnored private(set) lazy var transfer = SettingsTransferModel(settings: self)
    @ObservationIgnored private(set) lazy var historyImport = HistoryImportModel(settings: self)
    var page = SettingsPage.home
    /// The Settings modal over the window: whether it is up, and which of its pages shows.
    var settingsOpen = false
    var modalPage = SettingsModalPage.general
    /// What's typed in the panel's search field. While it isn't empty the panel lists matches in place of the page.
    var settingsQuery = "" { didSet { if settingsQuery != oldValue { settingsHighlight = 0 } } }
    /// The match Return opens.
    private(set) var settingsHighlight = 0
    /// The row search last took the user to.
    private(set) var settingsRevealed: SettingID?
    /// Speaks search results to VoiceOver, whose focus stays in the search field.
    @ObservationIgnored var announcer: any Announcer = SystemAnnouncer()
    @ObservationIgnored var announcementDelay = Duration.milliseconds(700)
    @ObservationIgnored private var searchAnnouncement: Task<Void, Never>?
    var previewWallpaper = PreviewWallpaper.dark
    var previewStatus: PreviewStatus?
    var websiteDomain = ""
    var websiteTone: StylePreset? = .formal
    var websiteLevel: CleanupLevel?
    private(set) var cleanup: CleanupSettings
    private(set) var livePreview = false
    private(set) var dockIconMode = DockIconMode.fallback
    private(set) var voiceEditShortcut = VoiceEditShortcut.off
    private(set) var toneShortcuts: [StylePreset: ToneShortcut.Choice] = [:]
    /// Why the last tone shortcut choice was refused, or nil.
    private(set) var toneShortcutNotice: String?
    /// The translation target's BCP 47 identifier, empty when none is chosen.
    private(set) var translateTarget = ""
    private(set) var translateShortcut = TranslateShortcut.Choice.off
    private(set) var translateShortcutNotice: String?
    private(set) var translationLanguages: [DesignChoice<String>] = []
    /// What the last lookup answered for each source language, and the `translationPair` it was asked for.
    private var translationLookup: (pair: String, states: [(source: DictationLanguage, state: TranslationPairState)])?
    @ObservationIgnored private var translationGeneration = 0
    private(set) var audioRetention = AudioRetentionPolicy()
    private(set) var textRetention = TextRetentionAge.forever
    /// The Settings modal's footer switch. Adds the Advanced page to its nav.
    private(set) var easyReader = false
    private(set) var advancedOptions = false
    /// Whether the main window's sidebar is hidden.
    private(set) var sidebarHidden = false
    private(set) var sounds: Bool
    private(set) var quietAudioMode = QuietAudioMode.mute
    private(set) var matchKeyboardLanguage = false
    private(set) var skin: PillSkinKind
    private(set) var pillSize: PillSize
    private(set) var pillPosition: PillPosition
    private(set) var readoutColour: PillReadoutColour
    private(set) var fontOverrides: TextFontOverrides
    private(set) var fontFamilies: [String] = []
    private(set) var font: TextFontChoice
    private(set) var recordingMode: RecordingMode
    private(set) var recordingModeError: String?
    private(set) var mouseTrigger: MouseTrigger
    private(set) var mouseTriggerError: String?
    private(set) var triggerKey: TriggerKey
    private(set) var triggerKeyState: TriggerKeyState
    private(set) var recordingModeNotice: String?
    private(set) var mouseTriggerNotice: String?
    private(set) var dictationLanguage: DictationLanguageSetting
    private(set) var loginState: NSControl.StateValue = .off
    private(set) var shortcut = "Fn"
    private(set) var learnCorrections = true
    private(set) var boostSavedWords = false
    private(set) var editorHints = false
    private(set) var contextNames = true
    private(set) var historyPaused = false
    private(set) var boostStatus = VocabularyBoostStatusCenter.current
    private(set) var chunkedTerminals: Set<String> = []
    private(set) var sendChord: SendChord = .returnKey
    /// Apps that use the send shortcut after a paste, sorted. Empty means off everywhere.
    private(set) var sendAfterInsertBundleIDs: [String] = []
    private(set) var sendAfterInsertError: String?
    private(set) var typedDeliveryBundleIDs: [String] = []
    private(set) var typedDeliveryError: String?
    private(set) var formattedPasteBundleIDs: [String] = []
    private(set) var formattedPasteError: String?
    private(set) var spokenSendEnabled = false
    private(set) var spokenToneEnabled = false
    private(set) var spokenSendPhrases = SendAfterInsertSettings.defaultSpokenSendPhrases
    private(set) var appStyles = AppCleanupStyles()
    private(set) var appStylesError: String?

    init(
        defaults: UserDefaults = .standard, loginItem: LoginItem = LoginItem(),
        onCleanupChanged: @escaping @MainActor () -> Void = {},
        onSkinChanged: @escaping @MainActor (PillSkinKind) -> Void = { _ in },
        onRecordingModeChanged: @escaping @MainActor (RecordingMode) -> InputChange = { _ in InputChange() },
        onMouseTriggerChanged: @escaping @MainActor (MouseTrigger) -> InputChange = { _ in InputChange() },
        onTriggerKeyChanged: @escaping @MainActor (TriggerKey) -> Void = { _ in },
        triggerKeyState: @escaping @MainActor () -> TriggerKeyState = { .off },
        onDictationLanguageChanged: @escaping @MainActor (DictationLanguageSetting) -> Void = { _ in },
        isRecording: @escaping @MainActor () -> Bool = { false },
        isDictationBusy: @escaping @MainActor () -> Bool = { false },
        isEditingSelection: @escaping @MainActor () -> Bool = { false },
        playAchievementCue: @escaping @MainActor () -> Void = {},
        dictationHook: DictationHook? = nil,
        microphone: MicrophoneSettingsModel? = nil, onMicrophoneChanged: @escaping @MainActor () -> Void = {},
        onMicrophoneReadyChanged: @escaping @MainActor () -> Void = {},
        onQuietOtherAudioChanged: @escaping @MainActor (QuietAudioMode) -> Void = { _ in },
        onBoostSavedWordsChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        onDockIconModeChanged: @escaping @MainActor (DockIconMode) -> Void = { _ in },
        onVoiceEditShortcutChanged: @escaping @MainActor (VoiceEditShortcut) -> Void = { _ in },
        onToneShortcutChanged: @escaping @MainActor () -> Void = {},
        translationAvailability: TranslationAvailability = .none,
        missingTranslationSources: MissingTranslationSources = MissingTranslationSources(),
        onTranslateShortcutChanged: @escaping @MainActor () -> Void = {},
        home: HomeLogModel = HomeLogModel(observing: false),
        stats: StatsModel = StatsModel(observing: false),
        spellings: SpellingEditor? = nil, spellingSuggestions: SpellingSuggestionsModel? = nil, phrases: PhraseEditor? = nil,
        customTransforms: CustomTransformEditor? = nil,
        openTranscribeWindow: @escaping @MainActor () -> Void = {}
    ) {
        self.openTranscribeWindow = openTranscribeWindow
        self.onDockIconModeChanged = onDockIconModeChanged
        self.onVoiceEditShortcutChanged = onVoiceEditShortcutChanged
        self.onToneShortcutChanged = onToneShortcutChanged
        self.translationAvailability = translationAvailability
        self.missingTranslationSources = missingTranslationSources
        self.onTranslateShortcutChanged = onTranslateShortcutChanged
        self.home = home
        self.stats = stats
        self.spellings = spellings
        self.spellingSuggestions = spellingSuggestions
        self.phrases = phrases
        self.customTransforms = customTransforms
        if let spellings, let spellingSuggestions {
            spellingSuggestions.onRulesChanged = { [weak spellings] in spellings?.reload() }
            spellings.onLibraryChanged = { [weak spellingSuggestions] in spellingSuggestions?.libraryChanged() }
        }
        self.defaults = defaults
        self.dictationHook = dictationHook ?? DictationHook(defaults: defaults)
        self.microphone =
            microphone ?? MicrophoneSettingsModel(defaults: defaults, onChanged: onMicrophoneChanged, onReadyChanged: onMicrophoneReadyChanged)
        self.loginItem = loginItem
        self.onCleanupChanged = onCleanupChanged
        self.onSkinChanged = onSkinChanged
        self.onRecordingModeChanged = onRecordingModeChanged
        self.onMouseTriggerChanged = onMouseTriggerChanged
        self.onTriggerKeyChanged = onTriggerKeyChanged
        readTriggerKeyState = triggerKeyState
        self.onDictationLanguageChanged = onDictationLanguageChanged
        self.isRecording = isRecording
        stats.achievements.toasts.isDictationBusy = isDictationBusy
        stats.achievements.toasts.isEditingSelection = isEditingSelection
        stats.achievements.toasts.isCalibrating = { [weak stats] in
            switch stats?.calibration.phase {
            case .ready, .running: true
            default: false
            }
        }
        stats.achievements.toasts.observeCalibration()
        stats.achievements.toasts.playCue = playAchievementCue
        self.onQuietOtherAudioChanged = onQuietOtherAudioChanged
        self.onBoostSavedWordsChanged = onBoostSavedWordsChanged
        recordingMode = RecordingModePreference.current(defaults)
        mouseTrigger = MouseTriggerPreference.current(defaults)
        triggerKey = TriggerKeyPreference.current(defaults)
        self.triggerKeyState = triggerKeyState()
        dictationLanguage = DictationLanguageSetting.load(defaults)
        matchKeyboardLanguage = MatchKeyboardLanguageSetting.isEnabled(defaults)
        autoDetectLanguages = DictationLanguageSetting.candidates(defaults: defaults)
        cleanup = CleanupSettings.load(defaults)
        sounds = SoundPreference.isEnabled(defaults)
        quietAudioMode = QuietAudioPreference.mode(defaults)
        skin = PillSkinPreference.current(defaults)
        pillSize = PillSizePreference.current(defaults)
        pillPosition = PillPositionPreference.current(defaults)
        readoutColour = PillReadoutPreference.current(defaults)
        font = TextFontPreference.current(defaults)
        fontOverrides = TextFontOverrides.load(defaults)
        refresh()
        NotificationCenter.default.addObserver(forName: .vocabularyBoostStatusChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.boostStatus = VocabularyBoostStatusCenter.current }
        }
    }

    enum DraftExit { case leaving, closing, quitting, removing }
    enum DraftKind: Equatable {
        case spelling, phrase, customTransform
        /// Cleanup instructions, with where they are.
        case instructions(String)
    }

    /// A word, phrase or transform is open in its editor or has unsaved changes. For sync, which should leave the libraries alone
    /// and hold its notices while this is true.
    var isEditingLibrary: Bool {
        spellings.map { $0.isEditing || $0.isDirty } == true || phrases.map { $0.isEditing || $0.isDirty } == true
            || customTransforms.map { $0.isEditing || $0.isDirty } == true
    }

    /// The draft closing or quitting would lose, if any.
    var unsavedDraft: DraftKind? { pageDraft ?? instructionsDraft }

    private var instructionsDraft: DraftKind? {
        unsavedInstructions.isEmpty ? nil : .instructions(instructionsSubject(orderedDrafts))
    }

    /// The draft on the current page that has unsaved edits, if any.
    private var pageDraft: DraftKind? {
        switch page {
        case .dictionary: spellings?.isDirty == true ? .spelling : nil
        case .transforms:
            if phrases?.isDirty == true { .phrase } else if customTransforms?.isDirty == true { .customTransform } else { nil }
        default: nil
        }
    }

    /// Moves to `target`. An unsaved spelling or phrase draft asks first: Keep Editing stays put and keeps the draft,
    /// Discard drops it and moves on. Returns whether the page changed.
    @discardableResult func select(_ target: SettingsPage) -> Bool {
        guard target != page else { return true }
        guard resolveDraft(.leaving) else { return false }
        page = target
        return true
    }

    /// Goes where a menu item or URL asks. A page goes through `select`, so an unsaved draft still asks first; the Settings modal
    /// opens over the current page, and the Transcribe Audio File window opens on its own. Returns whether it got there.
    @discardableResult func open(_ destination: SettingsDestination) -> Bool {
        switch destination {
        case .page(let target):
            guard select(target) else { return false }
            settingsOpen = false
        case .settings(let target):
            openSettings(target)
        case .transcribeFile:
            openTranscribeWindow()
        }
        return true
    }

    /// Opens the Settings modal on `target`. Advanced falls back to General while the switch is off.
    func openSettings(_ target: SettingsModalPage = .general) {
        modalPage = target == .advanced && !advancedOptions ? .general : target
        settingsQuery = ""
        settingsRevealed = nil
        settingsOpen = true
    }

    /// Turns the Advanced switch on and opens the Settings modal at `row` there, for hints that point at it.
    func revealAdvanced(_ row: SettingID) {
        setAdvancedOptions(true)
        openSettings(.advanced)
        settingsRevealed = row
    }

    func closeSettings() {
        settingsOpen = false
        settingsQuery = ""
        settingsRevealed = nil
    }

    /// Escape: an unfinished search goes first, then the panel.
    func escapeSettings() {
        if settingsQuery.isEmpty { closeSettings() } else { settingsQuery = "" }
    }

    func moveSettingsHighlight(by offset: Int, among matches: [SettingEntry]) {
        let target = min(max(settingsHighlight + offset, 0), max(matches.count - 1, 0))
        guard target != settingsHighlight, matches.indices.contains(target) else { return }
        settingsHighlight = target
        // The match moved to is worth more than a count still waiting to be read.
        searchAnnouncement?.cancel()
        announcer.announce("\(matches[target].title), \(matches[target].place)")
    }

    /// Reads out how many settings match, once the typing has settled.
    func announceSearch(matches: Int) {
        searchAnnouncement?.cancel()
        guard !settingsQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let text = matches == 0 ? "No settings match" : matches == 1 ? "1 setting" : "\(matches) settings"
        searchAnnouncement = Task { [announcementDelay, announcer] in
            try? await Task.sleep(for: announcementDelay)
            guard !Task.isCancelled else { return }
            announcer.announce(text)
        }
    }

    /// Opens the page a search result is on and shows its row, turning Advanced on for a result that lives there.
    func chooseSetting(_ entry: SettingEntry) {
        settingsQuery = ""
        if entry.page == .advanced, !advancedOptions { setAdvancedOptions(true) }
        if let page = entry.page { modalPage = page }
        settingsRevealed = entry.anchor
    }

    func selectModal(_ target: SettingsModalPage) {
        guard target != .advanced || advancedOptions else { return }
        modalPage = target
        settingsQuery = ""
        settingsRevealed = nil
    }

    func setAdvancedOptions(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.advancedOptionsKey)
        advancedOptions = enabled
        if !enabled, modalPage == .advanced { modalPage = .general }
    }

    static let easyReaderKey = "settingsEasyReader"

    func setEasyReader(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.easyReaderKey)
        easyReader = enabled
    }

    static let sidebarHiddenKey = "settingsSidebarHidden"

    func setSidebarHidden(_ hidden: Bool) {
        sidebarHidden = hidden
        defaults.set(hidden, forKey: Self.sidebarHiddenKey)
    }

    static let advancedOptionsKey = "settingsAdvancedOptions"

    /// True when it is fine to leave the current page or close the window: there is no unsaved draft, or the user chose to discard it.
    func resolveDraft(_ exit: DraftExit, discard: Bool = true) -> Bool {
        var kinds = [pageDraft].compactMap { $0 }
        // Instructions are kept across pages, so only leaving the window or the app can lose them.
        if exit != .leaving, let instructionsDraft { kinds.append(instructionsDraft) }
        for kind in kinds where !confirmDiscard(exit, kind) {
            // Keep Editing: the instructions may be rows away from what is showing.
            if case .instructions = kind {
                page = .style
                settingsOpen = false
                revealedInstructions = orderedDrafts.first?.editor
            }
            return false
        }
        if discard { kinds.forEach(discardDraft) }
        return true
    }

    func discardUnsavedDraft() {
        if let kind = pageDraft { discardDraft(kind) }
        instructionDrafts = [:]
    }

    private func discardDraft(_ kind: DraftKind) {
        switch kind {
        case .spelling: spellings?.cancel()
        case .phrase: phrases?.cancel()
        case .customTransform: customTransforms?.cancel()
        case .instructions: instructionDrafts = [:]
        }
        // A page can hold two drafts; dropping one must not leave the other to be lost silently on the next exit.
        if case .instructions = kind { return }
        if let rest = pageDraft, rest != kind { discardDraft(rest) }
    }

    static func question(_ exit: DraftExit, _ kind: DraftKind) -> (message: String, detail: String) {
        let message =
            switch kind {
            case .spelling: "Discard this unsaved spelling?"
            case .phrase: "Discard this unsaved phrase?"
            case .customTransform: "Discard this unsaved transform?"
            case .instructions(let subject): "Discard your unsaved cleanup instructions \(subject)?"
            }
        let save = if case .instructions = kind { "Save them" } else { "Save it" }
        let detail =
            switch exit {
            case .closing: "\(save) before closing, or discard the draft."
            case .quitting: "\(save) before quitting, or discard the draft."
            case .leaving: "\(save) before leaving this page, or discard the draft."
            case .removing: "Removing this row drops them."
            }
        return (message, detail)
    }

    static func askToDiscard(_ exit: DraftExit, _ kind: DraftKind) -> Bool {
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = question(exit, kind)
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// The word lists are read, and the spelling suggestions watched, only while their page is showing in an open window.
    func syncWords() {
        if page == .dictionary {
            spellings?.reload()
            spellingSuggestions?.activate()
        } else {
            spellingSuggestions?.deactivate()
        }
        if page == .transforms {
            phrases?.reload()
            customTransforms?.reload()
        }
    }

    func deactivateWords() { spellingSuggestions?.deactivate() }

    func setDockIconMode(_ mode: DockIconMode) {
        DockIconMode.set(mode, in: defaults)
        dockIconMode = mode
        onDockIconModeChanged(mode)
    }

    func setVoiceEditShortcut(_ value: VoiceEditShortcut) {
        VoiceEditShortcut.set(value, in: defaults)
        voiceEditShortcut = value
        onVoiceEditShortcutChanged(value)
    }

    /// Saves a tone's shortcut unless something else already holds that combination, in which case the choice is refused
    /// and the notice says what holds it.
    func setToneShortcut(_ choice: ToneShortcut.Choice, for tone: StylePreset) {
        if let conflict = ToneShortcut.conflict(choice, tone: tone, dictationShortcut: ShortcutSettings.load(defaults), in: defaults) {
            toneShortcutNotice = conflict
            return
        }
        toneShortcutNotice = nil
        ToneShortcut.set(choice, tone: tone, in: defaults)
        toneShortcuts[tone] = choice
        onToneShortcutChanged()
    }

    func setTranslateTarget(_ identifier: String) {
        TranslateShortcut.setTarget(identifier, in: defaults)
        translateTarget = identifier
        translationLookup = nil
        onTranslateShortcutChanged()
    }

    /// Saves the translate shortcut unless something else already holds that combination.
    func setTranslateShortcut(_ choice: TranslateShortcut.Choice) {
        if let conflict = TranslateShortcut.conflict(choice, dictationShortcut: ShortcutSettings.load(defaults), in: defaults) {
            translateShortcutNotice = conflict
            return
        }
        translateShortcutNotice = nil
        TranslateShortcut.set(choice, in: defaults)
        translateShortcut = choice
        onTranslateShortcutChanged()
    }

    /// The languages a take can need translating from. An explicit dictation language is the only one. Auto is the
    /// Auto-detect list, plus any language outside it that a take found not installed. The target needs no translation.
    var translationSources: [DictationLanguage] {
        let spoken: [DictationLanguage] =
            switch dictationLanguage {
            case .explicit(let language): [language]
            case .auto: autoDetectLanguages + missingTranslationSources.languages.filter { !autoDetectLanguages.contains($0) }
            }
        let target = Locale.Language(identifier: translateTarget)
        return spoken.filter { !AppleTakeTranslator.isSameLanguage(Locale.Language(identifier: $0.appleCode), target) }
    }

    /// Changes when the pairs to look up do.
    var translationPair: String { translationSources.map(\.code).joined(separator: ",") + ">" + translateTarget }

    private var translationStates: [(source: DictationLanguage, state: TranslationPairState)] {
        guard let translationLookup, translationLookup.pair == translationPair else { return [] }
        return translationLookup.states
    }

    /// One state for the row. A missing language comes first, so an unsupported one never hides a download.
    var translationState: TranslationPairState? {
        let states = translationStates.map(\.state)
        if states.isEmpty { return nil }
        if states.contains(.needsDownload) { return .needsDownload }
        return states.contains(.unsupported) ? .unsupported : .installed
    }

    /// The language Download fetches. Several missing ones are taken one at a time, in the list's order.
    var translationDownloadSource: DictationLanguage? { translationStates.first { $0.state == .needsDownload }?.source }

    var translationStatusText: String {
        guard !translateTarget.isEmpty else {
            return "Choose a language to use the translate shortcut. Translation runs on this Mac."
        }
        if translationSources.isEmpty {
            // Match keyboard can put an Auto take in a language the list doesn't have.
            return dictationLanguage == .auto && matchKeyboardLanguage
                ? "Translation runs on this Mac." : "You dictate in this language, so nothing is translated."
        }
        let states = translationStates
        func names(_ state: TranslationPairState) -> String? {
            let found = states.filter { $0.state == state }.map(\.source.englishName)
            guard let last = found.last else { return nil }
            return found.count > 1 ? found.dropLast().joined(separator: ", ") + " and " + last : last
        }
        let cannot = names(.unsupported).map { "Apple can't translate from \($0) into this language." }
        if let missing = translationDownloadSource {
            let offer = "Not installed. Download it from Apple to translate from \(missing.englishName)."
            return [offer, cannot].compactMap { $0 }.joined(separator: " ")
        }
        if let installed = names(.installed) {
            return ["Installed. Translates from \(installed) on this Mac.", cannot].compactMap { $0 }.joined(separator: " ")
        }
        return cannot.map { "Unsupported. " + $0 } ?? "Translation runs on this Mac."
    }

    /// Reads the supported languages and whether each pair is installed.
    func loadTranslation() async {
        translationGeneration += 1
        let generation = translationGeneration
        let languages = await translationAvailability.languages()
        translationLanguages = Self.translationChoices(languages)
        let pair = translationPair
        let target = translateTarget
        guard !target.isEmpty else { return }
        var states: [(source: DictationLanguage, state: TranslationPairState)] = []
        for source in translationSources {
            let state = await translationAvailability.state(
                Locale.Language(identifier: source.appleCode), Locale.Language(identifier: target))
            states.append((source, state))
        }
        // The choice may have moved on, or a newer lookup started, while this one ran.
        if generation == translationGeneration, pair == translationPair { translationLookup = (pair, states) }
    }

    /// Sorted by the name shown, one row per name.
    static func translationChoices(_ languages: [Locale.Language], locale: Locale = .current) -> [DesignChoice<String>] {
        var seen = Set<String>()
        return languages.map(\.minimalIdentifier)
            .map { (id: $0, name: DictationLanguage.name(forAppleIdentifier: $0, locale: locale) ?? $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .filter { seen.insert($0.name).inserted }
            .map { DesignChoice($0.name, $0.id) }
    }

    func setLivePreview(_ enabled: Bool) {
        LivePreviewPreference.set(enabled, in: defaults)
        livePreview = enabled
    }

    /// How many times `refresh()` has run. Lets a test check that bursts coalesce.
    @ObservationIgnored private(set) var refreshCount = 0
    @ObservationIgnored private var refreshPending = false

    /// Refreshes once on the next run-loop turn however many callers ask before then. A `refresh()` that runs first
    /// covers every request made before it, so it cancels the pending one.
    func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.refreshPending else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        refreshPending = false
        refreshCount += 1
        microphone.refresh()
        // The window becoming key lands here, after the script may have been fixed in another app.
        dictationHook.recheck()
        easyReader = defaults.bool(forKey: Self.easyReaderKey)
        advancedOptions = defaults.bool(forKey: Self.advancedOptionsKey)
        sidebarHidden = defaults.bool(forKey: Self.sidebarHiddenKey)
        audioRetention = AudioRetentionPreference.load(defaults)
        textRetention = TextRetentionPreference.load(defaults)
        livePreview = LivePreviewPreference.isEnabled(defaults)
        dockIconMode = DockIconMode.current(defaults)
        voiceEditShortcut = VoiceEditShortcut.current(defaults)
        toneShortcuts = Dictionary(uniqueKeysWithValues: ToneShortcut.tones.map { ($0, ToneShortcut.current($0, in: defaults)) })
        translateTarget = TranslateShortcut.targetIdentifier(defaults) ?? ""
        translateShortcut = TranslateShortcut.current(defaults)
        cleanup = CleanupSettings.load(defaults)
        sounds = SoundPreference.isEnabled(defaults)
        quietAudioMode = QuietAudioPreference.mode(defaults)
        skin = PillSkinPreference.current(defaults)
        pillSize = PillSizePreference.current(defaults)
        pillPosition = PillPositionPreference.current(defaults)
        readoutColour = PillReadoutPreference.current(defaults)
        font = TextFontPreference.current(defaults)
        recordingMode = RecordingModePreference.current(defaults)
        mouseTrigger = MouseTriggerPreference.current(defaults)
        triggerKey = TriggerKeyPreference.current(defaults)
        refreshTriggerKeyState()
        matchKeyboardLanguage = MatchKeyboardLanguageSetting.isEnabled(defaults)
        let savedLanguage = DictationLanguageSetting.load(defaults)
        let savedList = DictationLanguageSetting.candidates(defaults: defaults)
        // The list matters to the engine only where it decides whether Whisper is needed, so other list changes tell nobody.
        let engineChanged = savedLanguage.usesWhisper(candidates: savedList) != dictationLanguage.usesWhisper(candidates: autoDetectLanguages)
        let languageChanged = savedLanguage != dictationLanguage
        dictationLanguage = savedLanguage
        autoDetectLanguages = savedList
        if languageChanged || engineChanged { onDictationLanguageChanged(savedLanguage) }
        fontOverrides = TextFontOverrides.load(defaults)
        FontRegistry.ensureRegistered()
        fontFamilies = FontFamilyCache.families()
        let savedShortcut = ShortcutSettings.load(defaults)
        shortcut = savedShortcut?.displayName ?? "Fn"
        capsLockShortcut = savedShortcut?.isCapsLock == true
        escapeShortcut = savedShortcut?.keyCode == 53
        loginState = loginItem.menuState
        learnCorrections = CorrectionSettings.isEnabled(defaults)
        boostSavedWords = VocabularyBoostSetting.isEnabled(defaults)
        editorHints = EditorHintsSetting.isEnabled(defaults)
        contextNames = ContextNamesSetting.isEnabled(defaults)
        historyPaused = HistoryPauseSetting.isPaused(defaults)
        chunkedTerminals = Set(PasteSettings.supportedTerminals.filter { PasteSettings.chunksEnabled($0.bundleID, defaults: defaults) }.map(\.bundleID))
        let sendSettings = SendAfterInsertSettings(defaults: defaults)
        sendChord = sendSettings.chord
        sendAfterInsertBundleIDs = sendSettings.bundleIDs.sorted()
        typedDeliveryBundleIDs = TypedDeliverySettings(defaults: defaults).bundleIDs.sorted()
        formattedPasteBundleIDs = FormattedPasteSettings(defaults: defaults).bundleIDs.sorted()
        spokenSendEnabled = sendSettings.spokenSendEnabled
        spokenSendPhrases = sendSettings.spokenSendPhrases
        spokenToneEnabled = SpokenToneSettings(defaults: defaults).enabled
        reloadAppStyles()
    }

    /// Reads the saved rules again. This clears a refused edit's error, and keeps one for rules that can't be read.
    func reloadAppStyles() {
        do { appStyles = try AppCleanupStyles.load(defaults); appStylesError = nil } catch { appStylesError = error.localizedDescription }
    }

    var recordingInstructions: String {
        let cancel = escapeShortcut ? "Use Cancel Dictation in the menu to cancel." : "Escape cancels. You can also stop or cancel from the pill or menu."
        if capsLockShortcut {
            return "Press your shortcut once to start and again to finish. Caps Lock always uses a toggle; its system state may also change. " + cancel
        }
        if recordingMode == .toggle {
            return "Press your shortcut once to start. Release it while you speak, then press it again to finish. " + cancel
        }
        return "Hold your shortcut while you speak, then release to finish. Use How to Use Mouthtype in the menu for the gestures available with your chosen key."
    }

    private static let cancelledNotice = "The active recording was cancelled."

    func setRecordingMode(_ value: RecordingMode) {
        let wasRecording = isRecording()
        recordingModeNotice = nil
        let change = onRecordingModeChanged(value)
        if let error = change.error {
            recordingModeError = error
            return
        }
        RecordingModePreference.set(value, in: defaults)
        recordingMode = value
        recordingModeError = nil
        if wasRecording, change.cancelledTake { recordingModeNotice = Self.cancelledNotice }
    }

    func setMouseTrigger(_ value: MouseTrigger) {
        let wasRecording = isRecording()
        mouseTriggerNotice = nil
        let change = onMouseTriggerChanged(value)
        if let error = change.error {
            mouseTriggerError = error
            return
        }
        MouseTriggerPreference.set(value, in: defaults)
        mouseTrigger = value
        mouseTriggerError = nil
        if wasRecording, change.cancelledTake { mouseTriggerNotice = Self.cancelledNotice }
    }

    func setTriggerKey(_ value: TriggerKey) {
        TriggerKeyPreference.set(value, in: defaults)
        triggerKey = value
        onTriggerKeyChanged(value)
        refreshTriggerKeyState()
    }

    /// The listener registers the key again on its own, as when the shortcut changes, and says so here.
    func refreshTriggerKeyState() {
        triggerKeyState = readTriggerKeyState()
    }

    /// Why the chosen key isn't listening, or nil.
    var triggerKeyError: String? {
        switch triggerKeyState {
        case .clash: "Your dictation shortcut already uses \(triggerKey.displayName)."
        case .refused: "macOS wouldn\u{2019}t give Mouthtype \(triggerKey.displayName). Choose another key."
        case .off, .listening: nil
        }
    }

    func updateAppStyles(_ change: (inout AppCleanupStyles) throws -> Void) {
        if var preview = previewedStyles {
            try? change(&preview)
            previewedStyles = preview
            return
        }
        do {
            var current = try AppCleanupStyles.load(defaults)
            try change(&current)
            try current.save(to: defaults)
            appStyles = current
            appStylesError = nil
        } catch {
            appStylesError = error.localizedDescription
            refusedStyleEdits += 1
        }
    }

    /// Setting the tone keeps the rule's cleanup level; nil is "Use default" and drops the rule once neither is set.
    func setAppStyle(bundleID: String, appName: String, tone: StylePreset?) {
        updateAppStyles {
            let rule = $0.entries.first { $0.bundleID == bundleID }
            try $0.set(bundleID: bundleID, appName: appName, style: tone?.options, level: rule?.level, instructions: rule?.instructions)
        }
    }

    func setAppCleanupLevel(bundleID: String, appName: String, level: CleanupLevel?) {
        updateAppStyles {
            let rule = $0.entries.first { $0.bundleID == bundleID }
            try $0.set(bundleID: bundleID, appName: appName, style: rule?.style, level: level, instructions: rule?.instructions)
        }
    }

    /// One edit across every identifier a row is bound to. Each keeps its own other field.
    func setAppStyle(bundleIDs: [String], appName: String, tone: StylePreset?) {
        updateAppStyles { styles in
            for id in bundleIDs {
                let rule = styles.entries.first { $0.bundleID == id }
                try styles.set(bundleID: id, appName: appName, style: tone?.options, level: rule?.level, instructions: rule?.instructions)
            }
        }
    }

    func setAppCleanupLevel(bundleIDs: [String], appName: String, level: CleanupLevel?) {
        updateAppStyles { styles in
            for id in bundleIDs {
                let rule = styles.entries.first { $0.bundleID == id }
                try styles.set(bundleID: id, appName: appName, style: rule?.style, level: level, instructions: rule?.instructions)
            }
        }
    }

    func removeAppStyles(bundleIDs: [String]) { updateAppStyles { styles in bundleIDs.forEach { styles.remove(bundleID: $0) } } }

    func setWebsiteStyle(domain: String, tone: StylePreset?) {
        updateAppStyles {
            let rule = $0.websiteRule(domain: domain)
            try $0.setWebsite(domain: domain, style: tone?.options, level: rule?.level, instructions: rule?.instructions)
        }
    }

    /// The add form sets tone and level together, replacing any rule already on that domain.
    func addWebsiteRule(domain: String, tone: StylePreset?, level: CleanupLevel?) {
        updateAppStyles { try $0.setWebsite(domain: domain, style: tone?.options, level: level, instructions: $0.websiteRule(domain: domain)?.instructions) }
    }

    func setWebsiteCleanupLevel(domain: String, level: CleanupLevel?) {
        updateAppStyles {
            let rule = $0.websiteRule(domain: domain)
            try $0.setWebsite(domain: domain, style: rule?.style, level: level, instructions: rule?.instructions)
        }
    }

    /// Instructions for Thorough on one app, across every identifier a row is bound to. Each keeps its own tone and level. Empty
    /// clears them, and the rule goes away once it sets nothing else.
    func setAppInstructions(bundleIDs: [String], appName: String, instructions: String?) {
        updateAppStyles { styles in
            for id in bundleIDs {
                let rule = styles.entries.first { $0.bundleID == id }
                try styles.set(bundleID: id, appName: appName, style: rule?.style, level: rule?.level, instructions: instructions)
            }
        }
    }

    func setWebsiteInstructions(domain: String, instructions: String?) {
        updateAppStyles {
            let rule = $0.websiteRule(domain: domain)
            try $0.setWebsite(domain: domain, style: rule?.style, level: rule?.level, instructions: instructions)
        }
    }

    /// The instructions for everything no rule of its own covers.
    func setInstructions(_ text: String) { update { $0.instructions = CleanupInstructions.normalize(text) ?? "" } }
    func removeWebsiteStyle(domain: String) { updateAppStyles { $0.removeWebsite(domain: domain) } }

    func removeAppStyle(bundleID: String) { updateAppStyles { $0.remove(bundleID: bundleID) } }

    func addApplication(at url: URL) {
        guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else {
            appStylesError = "Mouthtype can't identify that app, so it wasn't added. Choose another app."
            return
        }
        let appName =
            bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        let style = CleanupSettings.load(defaults).style
        updateAppStyles {
            guard !$0.entries.contains(where: { $0.bundleID == bundleID }) else { return }
            try $0.set(bundleID: bundleID, appName: appName, style: style)
        }
    }

    private func update(_ change: (inout CleanupSettings) -> Void) {
        var current = CleanupSettings.load(defaults)
        change(&current)
        current.save(to: defaults)
        cleanup = current
        onCleanupChanged()
    }

    func setLearnCorrections(_ enabled: Bool) {
        CorrectionSettings.set(enabled, in: defaults)
        learnCorrections = enabled
    }

    /// The languages Auto-detect chooses among.
    private(set) var autoDetectLanguages: [DictationLanguage]

    /// Saves the Auto-detect list. An empty list is ignored; the list can't be empty.
    func setAutoDetectLanguages(_ languages: [DictationLanguage]) {
        guard !languages.isEmpty, languages != autoDetectLanguages else { return }
        DictationLanguageSetting.setAutoDetectLanguages(languages, in: defaults)
        autoDetectLanguages = languages
        onDictationLanguageChanged(dictationLanguage)
    }

    /// Whether the current language setting runs on Whisper Turbo, including the Auto-detect list.
    var usesWhisper: Bool { dictationLanguage.usesWhisper(candidates: autoDetectLanguages) }

    var dictationLanguageDetail: String { dictationLanguage.detailText(usesWhisper: usesWhisper) }

    /// Menu label for the Auto-detect list: the language itself when there is one, otherwise a count.
    var autoDetectSummary: String {
        autoDetectLanguages.count == 1 ? autoDetectLanguages[0].englishName : "\(autoDetectLanguages.count) languages"
    }

    func setMatchKeyboardLanguage(_ value: Bool) {
        MatchKeyboardLanguageSetting.set(value, in: defaults)
        matchKeyboardLanguage = value
    }

    func setDictationLanguage(_ value: DictationLanguageSetting) {
        guard value != dictationLanguage else { return }
        DictationLanguageSetting.set(value, in: defaults)
        dictationLanguage = value
        onDictationLanguageChanged(value)
    }

    /// Fast is English only, so an explicit non-English language shows the note under the level choice.
    var showsFastLanguageNote: Bool { cleanup.level == .light && dictationLanguage.isExplicitNonEnglish }

    func setBoostSavedWords(_ enabled: Bool) {
        VocabularyBoostSetting.set(enabled, in: defaults)
        boostSavedWords = enabled
        onBoostSavedWordsChanged(enabled)
    }

    func setEditorHints(_ enabled: Bool) {
        EditorHintsSetting.set(enabled, in: defaults)
        editorHints = enabled
    }

    func setHistoryPaused(_ paused: Bool) {
        HistoryPauseSetting.set(paused, in: defaults)
        historyPaused = paused
    }

    func setContextNames(_ enabled: Bool) {
        ContextNamesSetting.set(enabled, in: defaults)
        contextNames = enabled
    }

    func setAudioRetentionAge(_ value: AudioRetentionAge) {
        AudioRetentionPreference.setAge(value, in: defaults)
        audioRetention = AudioRetentionPreference.load(defaults)
    }

    func setTextRetention(_ value: TextRetentionAge) {
        TextRetentionPreference.set(value, in: defaults)
        textRetention = TextRetentionPreference.load(defaults)
    }

    func setAudioRetentionSize(_ value: AudioRetentionSize) {
        AudioRetentionPreference.setSize(value, in: defaults)
        audioRetention = AudioRetentionPreference.load(defaults)
    }
    func setLowercaseStarts(_ enabled: Bool) { update { $0.style.capitalisation = enabled ? .lowercase : .sentence } }
    func setDropFinalStop(_ enabled: Bool) { update { $0.style.endingPunctuation = enabled ? .dropFinalFullStop : .keep } }
    func setChunks(_ enabled: Bool, bundleID: String) {
        PasteSettings.setChunks(enabled, bundleID: bundleID, defaults: defaults)
        chunkedTerminals = Set(PasteSettings.supportedTerminals.filter { PasteSettings.chunksEnabled($0.bundleID, defaults: defaults) }.map(\.bundleID))
    }

    func setSendChord(_ chord: SendChord) {
        SendAfterInsertSettings(defaults: defaults).chord = chord
        sendChord = chord
    }

    func addSendAfterInsert(bundleID: String) {
        let settings = SendAfterInsertSettings(defaults: defaults)
        settings.add(bundleID)
        sendAfterInsertBundleIDs = settings.bundleIDs.sorted()
    }

    func removeSendAfterInsert(bundleID: String) {
        let settings = SendAfterInsertSettings(defaults: defaults)
        settings.remove(bundleID)
        sendAfterInsertBundleIDs = settings.bundleIDs.sorted()
    }

    func addTypedDelivery(bundleID: String) {
        let settings = TypedDeliverySettings(defaults: defaults)
        settings.add(bundleID)
        typedDeliveryBundleIDs = settings.bundleIDs.sorted()
    }

    func removeTypedDelivery(bundleID: String) {
        let settings = TypedDeliverySettings(defaults: defaults)
        settings.remove(bundleID)
        typedDeliveryBundleIDs = settings.bundleIDs.sorted()
    }

    func chooseTypedDeliveryApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose an application"
        panel.prompt = "Add application"
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.addTypedDeliveryApplication(at: url)
        }
    }

    func addTypedDeliveryApplication(at url: URL) {
        guard url.pathExtension.lowercased() == "app", let bundleID = Bundle(url: url)?.bundleIdentifier else {
            typedDeliveryError = "Mouthtype can't identify that app, so it wasn't added. Choose another app."
            return
        }
        typedDeliveryError = nil
        addTypedDelivery(bundleID: bundleID)
    }

    func addFormattedPaste(bundleID: String) {
        let settings = FormattedPasteSettings(defaults: defaults)
        settings.add(bundleID)
        formattedPasteBundleIDs = settings.bundleIDs.sorted()
    }

    func removeFormattedPaste(bundleID: String) {
        let settings = FormattedPasteSettings(defaults: defaults)
        settings.remove(bundleID)
        formattedPasteBundleIDs = settings.bundleIDs.sorted()
    }

    func chooseFormattedPasteApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose an application"
        panel.prompt = "Add application"
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.addFormattedPasteApplication(at: url)
        }
    }

    func addFormattedPasteApplication(at url: URL) {
        guard url.pathExtension.lowercased() == "app", let bundleID = Bundle(url: url)?.bundleIdentifier else {
            formattedPasteError = "Mouthtype can't identify that app, so it wasn't added. Choose another app."
            return
        }
        formattedPasteError = nil
        addFormattedPaste(bundleID: bundleID)
    }

    func chooseDictationScript() {
        let panel = NSOpenPanel()
        panel.title = "Choose a script"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.dictationHook.choose(url)
        }
    }

    func setSpokenToneEnabled(_ enabled: Bool) {
        SpokenToneSettings(defaults: defaults).enabled = enabled
        spokenToneEnabled = enabled
    }

    /// The switch in Settings. Turning it off saves what was typed, as leaving the field does.
    func switchSpokenSend(_ enabled: Bool) {
        if !enabled { commitSpokenSendDraft() }
        setSpokenSendEnabled(enabled)
    }

    /// Saves what's typed in the spoken send phrases field, if anything is.
    func commitSpokenSendDraft() {
        guard let draft = spokenSendDraft else { return }
        setSpokenSendPhrases(draft)
        spokenSendDraft = nil
    }

    /// What an import or sync calls. Turning it off drops what was typed, or that would show over a value that arrives meanwhile.
    func setSpokenSendEnabled(_ enabled: Bool) {
        if !enabled { spokenSendDraft = nil }
        SendAfterInsertSettings(defaults: defaults).spokenSendEnabled = enabled
        spokenSendEnabled = enabled
    }

    /// Takes the phrases as typed, separated by commas or new lines. Blank entries are dropped.
    func setSpokenSendPhrases(_ text: String) {
        let phrases = SendAfterInsertSettings.phrases(typed: text)
        SendAfterInsertSettings(defaults: defaults).spokenSendPhrases = phrases
        spokenSendPhrases = phrases
    }

    func chooseSendAfterInsertApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose an application"
        panel.prompt = "Add application"
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.addSendAfterInsertApplication(at: url)
        }
    }

    func addSendAfterInsertApplication(at url: URL) {
        guard url.pathExtension.lowercased() == "app", let bundleID = Bundle(url: url)?.bundleIdentifier else {
            sendAfterInsertError = "Mouthtype can't identify that app, so it wasn't added. Choose another app."
            return
        }
        sendAfterInsertError = nil
        addSendAfterInsert(bundleID: bundleID)
    }

    func setLevel(_ level: CleanupLevel) { update { $0.level = level } }
    func setTone(_ tone: StylePreset) { update { $0.style = tone.options } }
    func setFillers(_ value: Bool) { update { $0.fillers = value } }
    func setSpokenCommands(_ value: Bool) { update { $0.spokenCommands = value } }
    func setNumbers(_ value: Bool) { update { $0.numbers = value } }
    func setSlashCommands(_ value: Bool) { update { $0.slashCommands = value } }
    func setSpokenEmoji(_ value: Bool) { update { $0.spokenEmoji = value } }
    func setQuietAudioMode(_ value: QuietAudioMode) {
        QuietAudioPreference.set(value, in: defaults)
        quietAudioMode = value
        onQuietOtherAudioChanged(value)
    }
    func setSounds(_ value: Bool) { SoundPreference.set(value, in: defaults); sounds = value }
    func toggleLogin() { loginItem.toggle(); loginState = loginItem.menuState }
    func setSkin(_ value: PillSkinKind) {
        PillSkinPreference.set(value, in: defaults)
        skin = value
        onSkinChanged(value)
    }
    func setPillSize(_ value: PillSize) {
        PillSizePreference.set(value, in: defaults)
        pillSize = value
        onSkinChanged(skin)
    }
    func setPillPosition(_ value: PillPosition) {
        PillPositionPreference.set(value, in: defaults)
        pillPosition = value
        onSkinChanged(skin)
    }
    func setReadoutColour(_ value: PillReadoutColour) {
        PillReadoutPreference.set(value, in: defaults)
        readoutColour = value
        onSkinChanged(skin)
    }
    func setFont(_ value: TextFontChoice) {
        TextFontPreference.set(value, in: defaults)
        font = value
    }
    var canResetFonts: Bool { font != .systema || fontOverrides.enabled || !fontOverrides.families.isEmpty }

    func setFontOverridesEnabled(_ value: Bool) {
        TextFontOverrides.setEnabled(value, in: defaults)
        fontOverrides = TextFontOverrides.load(defaults)
    }
    func setFontFamily(_ family: String?, for group: FontGroup) {
        TextFontOverrides.setFamily(family, for: group, in: defaults)
        fontOverrides = TextFontOverrides.load(defaults)
    }
    func resetFonts() {
        TextFontOverrides.reset(in: defaults)
        font = TextFontPreference.current(defaults)
        fontOverrides = TextFontOverrides.load(defaults)
    }

}

/// The installed font families, sorted for the pickers. Listing them costs milliseconds and `SettingsModel.refresh()`
/// runs on every defaults change, so the list is kept until the system's font set changes.
@MainActor enum FontFamilyCache {
    private static var cached: [String]?
    private(set) static var loads = 0
    private static var observers: [NSObjectProtocol] = []

    static let changeNotifications: [Notification.Name] = [
        Notification.Name("NSFontSetChangedNotification"),
        Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String),
    ]

    static func families(list: () -> [String] = { NSFontManager.shared.availableFontFamilies }) -> [String] {
        observeIfNeeded()
        if let cached { return cached }
        loads += 1
        let sorted = Array(Set(list())).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        cached = sorted
        return sorted
    }

    static func invalidate() { cached = nil }

    private static func observeIfNeeded() {
        guard observers.isEmpty else { return }
        observers = changeNotifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { invalidate() }
            }
        }
    }
}
