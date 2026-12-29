import AppKit
import MouthtypeCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let engineHost = EngineHost(engineID: DictationLanguageSetting.load().request().speechEngineID)
    private let cleanerHost = CleanupSelection(
        fast: CleanerCatalog.makeSmartCleanup(level: .light), thorough: CleanerCatalog.makeSmartCleanup(level: .medium),
        level: { SmartTestOptions.modelLevel(in: CommandLine.arguments, saved: CleanupSettings.load().level) },
        budget: SmartTestOptions.budget(in: CommandLine.arguments)
    )
    /// Variables so tests can point them at their own files before first use.
    lazy var dictionary = FileVocabulary()
    lazy var phrases = FilePhrases()
    lazy var customTransformStore = CustomTransformStore()
    private let diagnostics = SettingsDiagnostics()
    /// One for the app: the controller sends it take events and Settings chooses its script.
    private lazy var dictationHook = DictationHook()
    private lazy var setupModel = SetupModel(
        diagnostics: diagnostics, engine: engineHost, microphone: micCapture.preparation, cleanup: cleanerHost, testTake: setupTestTake, micCheck: setupMicCheck,
        onBoostSavedWordsChanged: { [weak self] _ in self?.refreshVocabularyBias() })
    private lazy var setupTestTake: SetupTestTake = {
        let take = SetupTestTake(
            capture: micCapture.owned(by: .setupTest), engine: HostEngine(host: engineHost), readLevel: { [micCapture] in micCapture.capture.reading.db },
            canStart: { [weak self] in
                guard let self else { return true }
                return Self.testTakeAdmitted(
                    dictationPhase: self.dictation?.phase, microphoneHeldElsewhere: self.microphoneHeld(byOtherThan: .setupTest),
                    transcribingFile: self.fileTranscriptionQueue.isBusy)
            })
        take.onCaptureReleased = { [weak self] in self?.testTakeReleasedMicrophone() }
        return take
    }()
    private lazy var setupMicCheck: SetupMicCheck = {
        let check = SetupMicCheck(
            capture: micCapture.owned(by: .setupCheck), readLevel: { [micCapture] in micCapture.capture.reading.db },
            canStart: { [weak self] in
                // A smoke run has no real microphone to listen with.
                guard let self, UISmoke.usesRealMicrophone() else { return false }
                return Self.testTakeAdmitted(
                    dictationPhase: self.dictation?.phase, microphoneHeldElsewhere: self.microphoneHeld(byOtherThan: .setupCheck),
                    transcribingFile: self.fileTranscriptionQueue.isBusy)
            },
            inputLine: { MicrophoneSettingsModel().status })
        check.onCaptureReleased = { [weak self] in self?.testTakeReleasedMicrophone() }
        return check
    }()
    private lazy var setupWindow = SetupWindow(
        model: setupModel,
        actions: SetupActions(
            refresh: { [weak self] in
                self?.refreshDiagnostics()
                Task { _ = await self?.prepareCapture() }
            },
            poll: { [weak self] in self?.refreshSetupReadiness() },
            microphone: { [weak self] in self?.requestSetupMicrophone() },
            accessibility: { [weak self] in
                self?.accessibility.start()
                NSWorkspace.shared.open(AccessibilityAccess.settingsURL)
            }, retrySpeech: { [weak self] in self?.engineHost.start() },
            microphoneSettings: { [weak self] in self?.settingsWindow.present(destination: .settings(.microphone)) },
            inputSettings: { [weak self] in self?.settingsWindow.present(destination: .settings(.health)) }))
    private let fontChooser = TextFontMenuSection()
    lazy var appUpdater: AppUpdater = makeUpdater(
        driver: UpdateLaunchPolicy.allows(
            arguments: CommandLine.arguments, bundleURL: Bundle.main.bundleURL,
            info: Bundle.main.infoDictionary ?? [:]) ? SparkleDriver() : nil,
        phase: { [weak self] in self?.dictation?.phase })
    /// The updater wired to the app's work. Tests pass their own driver and dictation phase, which only a launched app has.
    func makeUpdater(driver: (any UpdateDriving)?, phase: @escaping @MainActor () -> DictationController.Phase?) -> AppUpdater {
        AppUpdater(
            driver: driver,
            activity: { [weak self] in
                .resolve(
                    phase: phase(), recovering: self?.recovery?.isRecovering == true,
                    transcribingFile: self?.fileTranscriptionQueue.isBusy == true,
                    editingSelection: self?.selectionCleanupModel.hasPreview == true || self?.voiceEditModel.phase.isActive == true)
            }, installHold: { [weak self] in self?.updateInstallHold ?? UpdateInstallHold() })
    }
    var updateInstallHold: UpdateInstallHold {
        UpdateInstallHold(
            waitingFiles: fileTranscriptionQueue.waitingCount > 0, unsavedTranscripts: fileTranscriptionQueue.unsavedCount > 0,
            scratchpad: scratchpad.holdsSomething, meeting: meeting.map { $0.phase != .idle } == true,
            unsavedNames: fileTranscriptionQueue.hasUnsavedNames)
    }
    lazy var scratchpad = ScratchpadModel()
    private lazy var scratchpadWindow = ScratchpadWindow(
        model: scratchpad, shortcutName: { [weak self] in self?.diagnostics.shortcut?.displayName ?? "Fn" })
    /// Local trophy counters: one integer each, no text.
    private lazy var achievementCounting = AchievementCounting()
    private lazy var selectionCleanupModel: SelectionCleanupModel = remember(\.builtSelectionCleanupModel, makeSelectionCleanupModel())
    private func makeSelectionCleanupModel() -> SelectionCleanupModel {
        SelectionCleanupModel(
            // Only an AI transform the app took counts. Basic cleanup is not a rewrite.
            editor: achievementCounting.counting(AccessibilitySelectionEditor(), as: .transforms) { [weak self] in
                self?.selectionCleanupModel.isAITransform == true
            }, transformer: cleanerHost,
            busy: { [weak self] in
                guard let self else { return true }
                return self.isTerminating || self.dictation?.phase != .idle || self.fileTranscriptionQueue.isBusy || self.recovery?.isRecovering == true || self.appUpdater.blocksNewWork
            }, changed: { [weak self] in self?.appUpdater.refreshActivity() },
            styleFor: { selection in
                let styles = (try? AppCleanupStyles.load()) ?? AppCleanupStyles()
                return await SelectionCleanupStyle.resolve(
                    selection, bundleID: NSRunningApplication(processIdentifier: selection.pid)?.bundleIdentifier,
                    styles: styles, fallback: CleanupSettings.load().style, focus: AccessibilityFocusReader())
            },
            languageResolver: LanguageResolver(detector: NLLanguageDetector()),
            primaryLanguage: {
                switch DictationLanguageSetting.load() {
                case let .explicit(language): language
                case .auto: DictationLanguageSetting.candidates().first ?? .english
                }
            },
            customTransforms: { [store = customTransformStore] in (try? store.all()) ?? [] })
    }
    private lazy var selectionCleanupWindow = SelectionCleanupWindow(model: selectionCleanupModel)
    private lazy var voiceEditModel = remember(
        \.builtVoiceEditModel,
        VoiceEditCoordinator(
            editor: achievementCounting.counting(AccessibilitySelectionEditor(), as: .voiceEdits),
            recorder: VoiceInstructionRecorder(capture: micCapture.owned(by: .voiceEdit), engine: HostEngine(host: engineHost)),
            engine: cleanerHost, lastTake: { [weak self] in self?.inserter?.currentTake },
            busy: { [weak self] in
                guard let self else { return true }
                return self.isTerminating || self.dictation?.phase != .idle || self.fileTranscriptionQueue.isBusy || self.recovery?.isRecovering == true
                    || self.appUpdater.blocksNewWork || self.selectionCleanupModel.hasPreview || self.microphoneHeld(byOtherThan: .voiceEdit)
            },
            secureContext: { AccessibilityFocusReader().isSecureInputEnabled || AccessibilityFocusReader().snapshotApplication().isSecure },
            modelUnavailableReason: { [weak self] in self?.cleanerHost.transformUnavailableReason },
            appName: { NSRunningApplication(processIdentifier: $0)?.localizedName },
            changed: { [weak self] in self?.appUpdater.refreshActivity() }))
    private lazy var voiceEditWindow = remember(\.builtVoiceEditWindow, VoiceEditWindow(model: voiceEditModel))
    /// Set by the lazy accessors above, so a check for "is a voice edit up" reads these and never builds the panel.
    private var builtVoiceEditModel: VoiceEditCoordinator?
    private var builtVoiceEditWindow: VoiceEditWindow?
    private var builtSelectionCleanupModel: SelectionCleanupModel?

    private func remember<T>(_ slot: ReferenceWritableKeyPath<AppDelegate, T?>, _ value: T) -> T {
        self[keyPath: slot] = value
        return value
    }
    lazy var fileTranscriptionQueue: FileTranscriptionQueue = FileTranscriptionQueue(
        makeJob: { [weak self] in
            guard let self, case .ready = self.engineHost.state, let engine = self.engineHost.engine else {
                throw CocoaError(.featureUnsupported)
            }
            // A dictation in an editor leaves its code names on the shared engine. An import gets the saved words only.
            let bias = VocabularyBoostSetting.bias(enabled: VocabularyBoostSetting.isEnabled(), rules: self.dictionary.dictionary())
            let language = DictationLanguageSetting.load().request()
            return AudioFileTranscription(
                decoder: MacAudioFileDecoder(), engine: engine,
                beforeTranscribing: {
                    await (engine as? any VocabularyBiasing)?.setVocabularyBias(bias)
                }, language: { language })
        },
        canBegin: { [weak self] in
            guard let self else { return false }
            return FileRunConditions(
                dictationPhase: self.dictation?.phase, startReserved: self.dictation?.isStartReserved == true,
                recovering: self.recovery?.isRecovering == true, updating: self.appUpdater.blocksNewWork, terminating: self.isTerminating,
                voiceEditActive: self.builtVoiceEditModel?.phase.isActive == true,
                selectionPreview: self.builtSelectionCleanupModel?.holdsFiles == true, microphoneHeld: self.micCapture.holder != nil
            ).admitsFileRun
        },
        activityChanged: { [weak self] in
            self?.appUpdater.refreshActivity()
            self?.menuBar?.refresh()
            self?.builtSettingsWindow?.model.home.refreshRecoverability()
        },
        makeSpeakerDiarizer: { [weak self] in self?.speakerDiarizer },
        notesModel: cleanerHost,
        meetingStore: { [weak self] in self?.meeting?.textStore },
        copy: { SystemClipboard().write($0) })
    /// One diarizer for the app's life, so the speaker model loads once.
    private lazy var speakerDiarizer = FluidSpeakerDiarizer()
    private lazy var fileTranscriptionWindow = FileTranscriptionWindow(queue: fileTranscriptionQueue)
    /// Set at launch. Tests attach their own.
    private(set) var meeting: MeetingController?
    private var meetingSection: MeetingMenuSection?

    /// Wires a meeting to the app. Tests replace what would ask, or put something on screen, after this.
    func attach(_ meeting: MeetingController) {
        meeting.mayStart = { [weak self] in
            guard let self else { return false }
            return !self.isTerminating && !self.historyClearing && !self.appUpdater.blocksNewWork
        }
        meeting.confirm = { MeetingConsent.ask() }
        meeting.requestMicrophone = { await MicrophoneAccess.requestIfUndetermined() }
        meeting.startFailed = { detail in
            // Its own run-loop turn, so the alert doesn't hold up the main queue from inside a task.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    alert.messageText = "Couldn\u{2019}t start recording"
                    alert.informativeText = detail
                    alert.addButton(withTitle: "OK")
                    NSApp.activate()
                    alert.runModal()
                }
            }
        }
        meeting.list = { [weak self] url, note in
            self?.fileTranscriptionQueue.add([url], identifyingSpeakers: true, note: note)
            self?.fileTranscriptionQueue.select(url)
        }
        meeting.note = { [weak self] note in self?.fileTranscriptionQueue.report(note) }
        meeting.showTranscripts = { [weak self] in self?.fileTranscriptionWindow.present() }
        meeting.openFolder = { NSWorkspace.shared.open($0) }
        meeting.openRecording = { [weak self] url in
            Task { [weak self] in
                await self?.fileTranscriptionQueue.openMeeting(url)
                self?.fileTranscriptionWindow.present()
            }
        }
        meeting.changed = { [weak self] in
            guard let self else { return }
            self.meetingSection?.refresh()
            self.menuBar?.relayout()
            self.refreshStatusIcon()
            self.appUpdater.refreshActivity()
        }
        self.meeting = meeting
    }

    /// Shared by dictation, which notes a missing translation language, and Settings, which offers it.
    private let missingTranslationSources = MissingTranslationSources()
    private lazy var spellingEditor = SpellingEditor(store: dictionary)
    private lazy var spellingSuggestions = SpellingSuggestionsModel(vocabulary: dictionary)
    /// Built on first use: the first time the window is presented, or at the end of launch when iCloud sync is on. Launch with
    /// sync off never touches it, so it (`SettingsModel.init` alone is ~100 ms) stays out of the path to the menu bar item.
    lazy var settingsModel: SettingsModel = wiredSettingsModel(
        SettingsModel(
            onCleanupChanged: { [weak self] in
                self?.cleanerHost.levelChanged(); self?.refreshDiagnosticModels()
            },
            onSkinChanged: { [weak self] kind in self?.pill?.setSkin(kind) },
            onRecordingModeChanged: { [weak self] mode in self?.activateRecordingMode(mode) ?? InputChange() },
            onMouseTriggerChanged: { [weak self] trigger in self?.activateMouseTrigger(trigger) ?? InputChange() },
            onTriggerKeyChanged: { [weak self] key in self?.hotkeyService?.switchTriggerKey(key) },
            triggerKeyState: { [weak self] in self?.hotkeyService?.triggerKeyState ?? .off },
            onDictationLanguageChanged: { [weak self] choice in self?.engineHost.select(language: choice.request()) },
            isRecording: { [weak self] in self?.dictation?.phase == .recording },
            isDictationBusy: { [weak self] in (self?.dictation?.phase ?? .idle) != .idle },
            isEditingSelection: { [weak self] in
                self?.builtVoiceEditModel?.phase.isActive == true || self?.builtVoiceEditWindow?.window?.isVisible == true
                    || self?.selectionCleanupModel.hasPreview == true
            },
            playAchievementCue: { [weak self] in self?.cueSounds?.playQuietStop() },
            dictationHook: dictationHook,
            onMicrophoneChanged: { [weak self] in self?.microphoneSelectionChanged() },
            onMicrophoneReadyChanged: { [weak self] in self?.micCapture.capture.readySettingChanged() },
            onQuietOtherAudioChanged: { [weak self] mode in if mode == .off { self?.audioQuiet.end() } },
            onBoostSavedWordsChanged: { [weak self] _ in self?.refreshVocabularyBias() },
            onDockIconModeChanged: { [weak self] _ in self?.dockPresence.refresh() },
            onVoiceEditShortcutChanged: { [weak self] _ in self?.registerGlobalShortcuts() },
            onToneShortcutChanged: { [weak self] in self?.registerGlobalShortcuts() },
            translationAvailability: .apple,
            missingTranslationSources: missingTranslationSources,
            onTranslateShortcutChanged: { [weak self] in self?.registerGlobalShortcuts() },
            spellings: spellingEditor, spellingSuggestions: spellingSuggestions, phrases: PhraseEditor(store: phrases),
            customTransforms: CustomTransformEditor(store: customTransformStore),
            openTranscribeWindow: { [weak self] in self?.fileTranscriptionWindow.present() }))
    lazy var settingsWindow: SettingsWindow = builtWindow(
        SettingsWindow(
            model: settingsModel,
            actions: SettingsActions(
                openSetup: { [weak self] in self?.showSetup(welcome: true) }, changeShortcut: { [weak self] in self?.showShortcutEditor() },
                cleaner: cleanerHost,
                diagnostics: diagnostics, retrySpeech: { [weak self] in self?.engineHost.start() },
                refreshDiagnostics: { [weak self] in self?.refreshDiagnostics() },
                toggleRemap: { [weak self] in self?.toggleRemap() },
                openMicSettings: { NSWorkspace.shared.open(MicrophoneAccess.settingsURL) },
                openAccessibilitySettings: { NSWorkspace.shared.open(AccessibilityAccess.settingsURL) },
                openKeyboardSettings: { NSWorkspace.shared.open(GlobeKeyCheck.settingsURL) },
                editDictionary: { [weak self] in self?.editDictionary() },
                editPhrasesFile: { [weak self] in self?.editPhrasesFile() },
                chooseFont: { [weak self] in self?.fontChooser.presentFontChooser() }, updater: appUpdater)))
    var settingsWindowBuilt = false
    private(set) var settingsModelBuilt = false
    var settingsStore: TranscriptStore?
    var settingsArchive: AudioArchive?
    /// The window if something has already presented it. Callbacks that only refresh it use this so they don't build it.
    private var builtSettingsWindow: SettingsWindow? { settingsWindowBuilt ? settingsWindow : nil }

    /// Hands the store and the recovery hooks to the models the first time they exist.
    private func wiredSettingsModel(_ model: SettingsModel) -> SettingsModel {
        wireSettingsModels(model)
        settingsModelBuilt = true
        return model
    }

    private func builtWindow(_ window: SettingsWindow) -> SettingsWindow {
        settingsWindowBuilt = true
        return window
    }

    private lazy var syncOwner: SyncOwner = remember(
        \.builtSyncOwner,
        SyncOwner(
            folder: dictionary.url.deletingLastPathComponent(), stores: [dictionary, phrases, customTransformStore],
            makeStore: { CloudKitStore.make() }, hardwareID: SyncOwner.hardwareID,
            settings: { [unowned self] in settingsModel },
            isFileQueueBusy: { [weak self] in self?.fileTranscriptionQueue.isBusy == true },
            librariesChanged: { [weak self] in self?.reloadSyncedLibraries($0) }))
    private var builtSyncOwner: SyncOwner?

    /// Not in a smoke, self-test or probe run.
    private func startSync() {
        let arguments = CommandLine.arguments
        guard !UISmoke.isEnabled(), CaptureSelfTest.seconds(in: arguments) == nil, InputProbe.mode(in: arguments) == nil else { return }
        SyncOwner.moveReadMark(in: .standard)
        if SyncPreference.isOn(.standard) { syncOwner.start() }
    }

    /// What an import reloads. Each reload keeps a draft that's been typed in.
    func reloadSyncedLibraries(_ kinds: Set<SyncKind>) {
        let model = settingsModel
        if kinds.contains(.spelling) {
            model.spellings?.reload()
            model.spellings?.onLibraryChanged()
            refreshVocabularyBias()
        }
        if kinds.contains(.phrase) { model.phrases?.reload() }
        if kinds.contains(.transform) {
            model.customTransforms?.reload()
            model.customTransforms?.onChanged()
        }
    }

    /// Safe to repeat: completeLaunch runs it again for a window something built before the store and recovery existed.
    private func wireSettingsModels(_ model: SettingsModel) {
        model.home.store = settingsStore
        model.home.archive = settingsArchive
        model.home.isInserting = { [weak self] id in self?.dictation?.isInserting(id) == true }
        model.home.beforeDelete = { [weak self] id in self?.dictation?.discardPending(for: id) }
        model.home.deleteFailed = { [weak self] id in self?.dictation?.restoreDiscarded(id) }
        model.home.afterDelete = { [weak self] id in
            self?.recovery?.forgetOffer(id: id)
            self?.inserter?.forgetLast(from: self?.settingsStore, deleted: id)
        }
        model.home.canClear = { [weak self] in
            guard let self else { return false }
            return self.dictation?.phase == .idle && self.dictation?.isStartReserved != true && self.recovery?.isRecovering != true
                && !self.isTerminating && !self.historyImporting
        }
        model.home.meetingStore = meeting?.textStore
        model.home.meetingRecovery = { [weak self] in await self?.meeting?.leftovers?.value }
        model.home.meetingInProgress = { [weak self] in self?.meeting.map { $0.phase != .idle } == true }
        model.home.clearingChanged = { [weak self] clearing in self?.historyClearing = clearing }
        model.historyImport.writingChanged = { [weak self] writing in self?.historyImporting = writing }
        model.historyImport.blocker = { [weak self] in
            guard let self else { return "Mouthtype is closing." }
            return Self.importBlockReason(
                dictationPhase: self.dictation?.phase, startReserved: self.dictation?.isStartReserved == true,
                voiceEditActive: false, recovering: self.recovery?.isRecovering == true, recordingShortcut: false,
                terminating: self.isTerminating)
        }
        model.home.afterClear = { [weak self] in
            self?.fileTranscriptionQueue.clearMeetings()
            self?.recovery?.forgetOffer()
            // Cards and kept audio hold cleared content: nothing may copy or insert it once the history is gone.
            self?.dictation?.discardHistoryState()
            self?.cardPresenter?.dismiss()
            self?.inserter?.forgetLast(from: self?.settingsStore)
            self?.correctionLedger?.forgetOffers()
        }
        model.importBlocker = { [weak self] in
            guard let self else { return "Mouthtype is closing." }
            return Self.importBlockReason(
                dictationPhase: self.dictation?.phase, startReserved: self.dictation?.isStartReserved == true,
                voiceEditActive: self.builtVoiceEditModel?.phase.isActive == true, recovering: self.recovery?.isRecovering == true,
                recordingShortcut: self.shortcutSheet != nil, terminating: self.isTerminating)
        }
        model.applyImportedShortcut = { [weak self] shortcut in
            guard let self else { return "Mouthtype is closing." }
            return self.applyImportedShortcut(shortcut)
        }
        model.applyImportedSpeakers = { [weak self] value in
            guard let self else { return "Mouthtype is closing." }
            self.fileTranscriptionQueue.setIdentifySpeakers(value)
            return self.fileTranscriptionQueue.identifySpeakers == value ? nil : "Finish the file transcription first."
        }
        model.microphone.testTake = setupTestTake
        model.stats.store = settingsStore
        model.spellingSuggestions?.store = settingsStore
        model.home.canPlay = { [weak self] in
            guard let self else { return false }
            return self.dictation?.phase == .idle && self.recovery?.isRecovering != true
                && !self.fileTranscriptionQueue.isBusy && !self.isTerminating && !self.appUpdater.blocksNewWork
        }
        if let recovery {
            let home = model.home
            home.saved = { [weak recovery] in try await recovery?.loadSavedRecordings() ?? [] }
            home.completedAudio = { [weak recovery] rows in await recovery?.loadCompletedRecordings(for: rows) ?? [] }
            home.observeSaved = { [weak recovery] onChange, onError in recovery?.observeSavedRecordings(onChange: onChange, onError: onError) }
            home.canRecover = recovery.canRecover
            home.rerunAudio = { [weak recovery] item, options in
                guard let recovery else { throw HomeLogModel.RerunError.busy }
                return try await recovery.rerun(item, options: options)
            }
            home.isRecovering = { [weak recovery] id in recovery?.recoveringID == id }
            home.recoverTake = { [weak recovery] item in recovery?.offerSaved(item) }
        }
    }

    /// Open-URL events that arrived before launch finished. They replay in order once the store, pill and menu exist.
    private var pendingOpenURLs: [(urls: [URL], sender: AutomationSender)] = []
    private(set) var launchComplete = false
    var pendingOpenCount: Int { pendingOpenURLs.count }

    /// Re-wires a settings window built early, then replays what arrived during launch. A quit that arrived meanwhile runs after the replay.
    func finishLaunch() {
        if settingsWindowBuilt { wireSettingsModels(settingsWindow.model) } else if settingsModelBuilt { wireSettingsModels(settingsModel) }
        launchComplete = true
        // The smoke test waits on this marker: the history store is open and the menu, pill and URL handling exist.
        if UISmoke.isEnabled() { menuBar?.markReadyForUISmoke() }
        let pending = pendingOpenURLs
        pendingOpenURLs = []
        for event in pending { handleOpen(event.urls, sender: event.sender) }
        startSync()
        resumeDeferredQuit()
    }

    /// Drops the queue and releases a waiting quit. For a launch that can't finish; the quit deadline is the only caller so far.
    func abandonLaunch(reason: String) {
        if !pendingOpenURLs.isEmpty { Log.app.error("dropped \(self.pendingOpenURLs.count, privacy: .public) queued URL event(s): \(reason, privacy: .public)") }
        pendingOpenURLs = []
        resumeDeferredQuit()
    }

    /// How long a quit waits for the launch gap to close before the queue is dropped and the quit goes ahead.
    var quitDeadline: Duration = .seconds(3)
    private var deferredQuit: (sender: NSApplication, deadline: Task<Void, Never>)?
    /// Answers the system's pending applicationShouldTerminate.
    var replyToTermination: @MainActor (NSApplication, Bool) -> Void = { sender, ready in sender.reply(toApplicationShouldTerminate: ready) }

    /// A quit while URLs are still queued waits for them to replay first. Returns true when the quit is being held.
    func deferQuitForQueuedURLs(sender: NSApplication) -> Bool {
        guard !launchComplete, !pendingOpenURLs.isEmpty else { return false }
        if deferredQuit != nil { return true }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: self?.quitDeadline ?? .seconds(3))
            guard !Task.isCancelled else { return }
            self?.abandonLaunch(reason: "launch didn't finish before quit")
        }
        deferredQuit = (sender, deadline)
        return true
    }

    /// Answers the held terminateLater exactly once, through the same path as an undeferred quit.
    private func resumeDeferredQuit() {
        guard let held = deferredQuit else { return }
        deferredQuit = nil
        held.deadline.cancel()
        if beginTermination(sender: held.sender) == .terminateCancel { replyToTermination(held.sender, false) }
    }

    /// Hands the engine the current bias now, so turning the setting on starts the model download without waiting for a take.
    private func refreshVocabularyBias() {
        let enabled = VocabularyBoostSetting.isEnabled()
        let rules = dictionary.dictionary()
        let engine = HostEngine(host: engineHost)
        Task {
            await VocabularyBoostSetting.refresh(
                enabled: enabled, rules: rules, setBias: { await engine.setVocabularyBias($0) },
                prefetch: { await engine.prefetchVocabularyModel() },
                disable: { await engine.disableVocabularyBoost() })
        }
    }

    /// A test puts its own capture here before anything uses it.
    var micCapture = MicCapture()
    private var micReadyInterruptions: MicReadyInterruptions?
    private let audioQuiet = RecordingAudioQuiet(
        output: CoreAudioQuietOutput(), mode: { QuietAudioPreference.mode() }, marker: DefaultsQuietMuteMarker())
    private let microphoneSection = MicrophoneMenuSection()
    private let systemSection = SystemAccessMenuSection()
    /// Tests replace it, as the real one reads the grant.
    lazy var accessibility = AccessibilityAccess()
    private let fnRemap = FnRemap()
    var signalShutdown = false
    /// Keeps the recording in progress before a quit goes ahead. Tests replace it.
    lazy var preserveForQuit: @MainActor () async -> Bool = { [weak self] in await self?.dictation?.prepareForTermination() ?? true }
    /// Says why a quit was stopped. Tests replace it.
    lazy var reportUnsavedRecording: @MainActor () -> Void = {
        let alert = NSAlert()
        alert.messageText = "Couldn't finish saving the recording"
        alert.informativeText = "Mouthtype stayed open because the recording hasn't been fully saved. Resolve the storage or microphone problem, then try Quit again."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
    /// Asks about the unsaved transcripts and unfinished files a quit would lose. Shows the list first, as the draft question
    /// shows its page. Tests replace it.
    lazy var confirmQuitWithFiles: @MainActor (FileTranscriptionQueue.QuitLosses) -> Bool = { [weak self] losses in
        self?.fileTranscriptionWindow.present()
        return FileTranscriptionPanels.quitAlert(losses).runModal() == .alertSecondButtonReturn
    }
    /// Asks about the Scratchpad, which a quit would lose. Shows it first, as the file question does its list.
    lazy var confirmQuitWithScratchpad: @MainActor () -> Bool = { [weak self] in
        guard let self else { return true }
        scratchpadWindow.present()
        return ScratchpadWindow.quitAlert(hasText: !scratchpad.isEmpty).runModal() == .alertSecondButtonReturn
    }
    /// Set while a quit question is up, so a second quit doesn't put another one on top of it.
    private var askingToQuit = false
    private var wakeObserver: NSObjectProtocol?
    /// Tests replace it, as the real one rewrites the keyboard mapping.
    lazy var remapCoordinator = FnRemapCoordinator(
        remap: fnRemap, guardian: FnGuardLauncher(),
        requestTermination: { [unowned self] in
            // A signal can't wait on a person: no unsaved-draft prompt and no failure alert on this path.
            signalShutdown = true
            FnRemap.requestQuit { NSApp.terminate(nil) }
        })
    /// Tests replace it, as the real one holds system-wide keys.
    lazy var shortcuts = GlobalShortcuts()
    private var menuBar: MenuBarController?
    private var historySection: HistoryMenuSection?
    private var hotkeyService: HotkeyService?
    /// Whether the input listener may use taps. Tests replace these two, as the real ones read the grant and hold real keys.
    lazy var inputTrusted: @MainActor () -> Bool = { [unowned self] in accessibility.isGranted }
    lazy var makeHotkeyService: @MainActor (HotkeyService.Options) -> HotkeyService = { HotkeyService(options: $0) }
    var shortcutSheet: ShortcutRecorderSheet?
    private var hotkeyLogTask: Task<Void, Never>?
    private var pill: PillController?
    private var cardController: DeliveryCardController?
    private var cardPresenter: DeliveryCardPresenter?
    private var inserter: TextInserter?
    private var correctionWatcher: CorrectionWatcher?
    private var correctionLedger: CorrectionLedger?
    var dictation: DictationController?
    /// The same Click cues the dictation path plays, kept for the trophy toast.
    private var cueSounds: ClickSoundPlayer?
    private var recovery: CrashRecovery?
    private var recoveryChecked = false
    private var draftOffer: DraftOffer?
    private let launchedAt = Date()
    private var inputStarted = false
    private var isTerminating = false
    /// True while Clear History runs. Dictation and recovery don't start then, so no row opens under the bulk delete.
    private var historyClearing = false
    /// True while imported history is being written or removed.
    private var historyImporting = false
    /// Dictation and recovery don't start then: their first write would wait, with the microphone open.
    var isWritingHistory: Bool { historyClearing || historyImporting }
    private var instanceLease: AppInstanceLease?
    private var launchRefused = false
    private let termination = AppTermination()
    private lazy var dockPresence = DockPresence()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        DictationLanguageSetting.seedAutoDetectLanguages()
        Log.app.info("launch \(AppInfo.version, privacy: .public)")
        let arguments = CommandLine.arguments
        // The two file/visual modes need no permissions and touch neither the remap, the mic nor the real database.
        if let demo = PillDemo.options(in: arguments) {
            FontRegistry.registerBundledFonts()
            let pill = PillController(level: { .silence })
            if let skin = demo.skin { pill.setSkin(skin) }
            let cards = DeliveryCardController()
            cards.anchor = { [weak pill] in pill?.cardAnchor(keeping: $0) }
            let presenter = DeliveryCardPresenter(surface: cards, clipboard: SystemClipboard(), clock: SystemDictationClock())
            cards.onAction = { [weak presenter] action in presenter?.perform(action) }
            cards.onDismiss = { [weak presenter] in presenter?.userDismissed() }
            self.pill = pill
            cardController = cards
            cardPresenter = presenter
            Task {
                await PillDemo.run(controller: pill, cards: cards, presenter: presenter, options: demo)
                // Quit from a run-loop turn: this Task is a main-queue block, and NSApp.terminate's terminateLater wait
                // can't run the termination Task while that block is still executing (see FnRemap.requestQuit).
                FnRemap.requestQuit { NSApp.terminate(nil) }
            }
            return
        }
        if CorrectionSelfTest.isRequested(in: arguments) {
            Task { await CorrectionSelfTest.run() }
            return
        }
        if PasteSelfTest.isRequested(in: arguments) {
            Task { await PasteSelfTest.run() }
            return
        }
        if RecoverySelfTest.isRequested(in: arguments) {
            engineHost.start()
            Task { await RecoverySelfTest.run(engineHost: engineHost) }
            return
        }
        if let path = PipelineSelfTest.path(in: arguments) {
            engineHost.start()
            cleanerHost.start()
            Task { await PipelineSelfTest.run(path: path, engineHost: engineHost, cleanerHost: cleanerHost) }
            return
        }

        // The status item goes up first and fonts start registering off the main thread. Everything that builds a pill or
        // card (and so draws with a bundled font) waits for the next run-loop turn, after the item has been committed.
        do {
            let lockURL = TranscriptStore.defaultURL().deletingLastPathComponent().appendingPathComponent("instance.lock")
            let started = try beginOwnedLaunch(at: lockURL, anotherInstanceIsRunning: Self.otherRunningInstance() != nil) {
                dockPresence.start()
                beginLaunch { [weak self] menuBar in self?.completeLaunch(arguments: arguments, menuBar: menuBar) }
            }
            if !started {
                Self.otherRunningInstance()?.activate()
                NSApp.terminate(nil)
            }
        } catch {
            Log.app.error("exclusive startup failed: \(error.localizedDescription, privacy: .public)")
            let alert = NSAlert()
            alert.messageText = "Mouthtype couldn't start"
            alert.informativeText = "Mouthtype couldn't get exclusive access to its data. \(error.localizedDescription)"
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    private static func otherRunningInstance() -> NSRunningApplication? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
    }

    func beginOwnedLaunch(at url: URL, anotherInstanceIsRunning: Bool = false, finish: () -> Void) throws -> Bool {
        if anotherInstanceIsRunning { launchRefused = true; return false }
        do {
            guard let lease = try AppInstanceLease.acquire(at: url) else { launchRefused = true; return false }
            instanceLease = lease
            finish()
            return true
        } catch {
            launchRefused = true
            throw error
        }
    }

    /// Creates the status item and starts font registration without touching anything font-dependent, then runs `finish`
    /// on the next main-queue turn.
    func beginLaunch(statusItem: () -> MenuBarController = { MenuBarController() }, finish: @escaping @MainActor (MenuBarController) -> Void) {
        let menuBar = statusItem()
        FontRegistry.registerInBackground()
        DispatchQueue.main.async { MainActor.assumeIsolated { finish(menuBar) } }
    }

    /// Opens history. Launch runs it off the main thread; tests swap in one they can hold shut.
    var openStore: @Sendable (StoreOpenActivity) -> StoreOpenOutcome = { TranscriptStoreOpener.open(activity: $0) }
    /// True from the handoff until the outcome is back on the main actor.
    private(set) var storeOpenInFlight = false
    private let storeOpenActivity = StoreOpenActivity()
    static let defaultStoreQuitDeadline: Duration = .seconds(10)
    /// How long a quit waits for the open before going ahead without it.
    var storeQuitDeadline: Duration = AppDelegate.defaultStoreQuitDeadline
    private var quitWaitingForStore: (sender: NSApplication, deadline: Task<Void, Never>)?

    /// Runs `openStore` on a background queue and hands its outcome to `finish` on the main actor, exactly once. The open
    /// migrates and may retry or quarantine, so its cost grows with history; the main thread stays free meanwhile. The instance lease taken in beginOwnedLaunch is held throughout.
    func openStoreOffMain(then finish: @escaping @MainActor (StoreOpenOutcome) -> Void) {
        let open = openStore
        let activity = storeOpenActivity
        storeOpenInFlight = true
        Task {
            var outcome = await withCheckedContinuation { (done: CheckedContinuation<StoreOpenOutcome, Never>) in
                DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: open(activity)) }
            }
            // The deadline committed a quit and the open skipped its quarantine for it. If that quit is cancelled (Keep
            // Editing, an updater refusal), this open is spent and runs again so the damaged file is still set aside. The
            // open can come back while the quit is still committed (a draft prompt is up), so wait for the quit to resolve.
            while !isTerminating, activity.takeSkippedForQuit() {
                while !isTerminating, activity.state == .quitCommitted {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                guard !isTerminating else { break }
                Log.app.info("quit was withdrawn after the open skipped its quarantine; opening history again")
                outcome = await withCheckedContinuation { (done: CheckedContinuation<StoreOpenOutcome, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: open(activity)) }
                }
            }
            storeOpenInFlight = false
            // A quit that outwaited the open has already been answered; building the app now would start the engine and
            // the hotkey on the way out.
            guard !isTerminating else {
                Log.app.info("history finished opening after the quit went ahead")
                return
            }
            finish(outcome)
            resumeQuitWaitingForStore(waitForStore: true)
        }
    }

    /// Parks a quit until the open is back or `storeQuitDeadline` passes. A stalled open can't keep the app from quitting:
    /// past the deadline only a quarantine in progress is waited out, because that one moves several files.
    private func holdQuitForStore(sender: NSApplication) {
        guard quitWaitingForStore == nil else { return }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: self?.storeQuitDeadline ?? Self.defaultStoreQuitDeadline)
            // Committing and starting a quarantine exclude each other, so the opener can't begin moving files after this.
            while !Task.isCancelled, self?.storeOpenActivity.commitQuit() == false {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !Task.isCancelled else { return }
            Log.app.error("history was still opening at the quit deadline; quitting without it")
            self?.resumeQuitWaitingForStore(waitForStore: false)
        }
        quitWaitingForStore = (sender, deadline)
    }

    /// Runs the parked quit through the same path as any other, exactly once: after launch has continued, or at the deadline.
    private func resumeQuitWaitingForStore(waitForStore: Bool) {
        guard let held = quitWaitingForStore else { return }
        quitWaitingForStore = nil
        held.deadline.cancel()
        if beginTermination(sender: held.sender, waitForStore: waitForStore) == .terminateCancel {
            storeOpenActivity.withdrawQuit()
            replyToTermination(held.sender, false)
        }
    }

    private func completeLaunch(arguments: [String], menuBar: MenuBarController) {
        // Undo a Fn remap a previous run died with before anything reads the keyboard.
        _ = fnRemap.restoreIfStale()
        // Unmute an output a previous run muted and died before restoring.
        audioQuiet.recoverFromCrash()
        // Nothing that reads history exists yet: no pill, hotkey, menu sections or recovery. URLs queue until finishLaunch,
        // a quit waits in beginTermination, and a Home window built early shows no takes until finishLaunch re-wires it.
        openStoreOffMain { [self] opened in continueLaunch(arguments: arguments, menuBar: menuBar, opened: opened) }
    }

    private func continueLaunch(arguments: [String], menuBar: MenuBarController, opened: StoreOpenOutcome) {
        let store = opened.store
        reportStoreOpen(opened)
        let archive = AudioArchive(supportDirectory: TranscriptStore.defaultURL().deletingLastPathComponent())
        purgeAudio(archive: archive, store: store)
        scheduleSearchIndexCheck(store: store)

        // Its own observer, as the recorder takes over the one handler.
        let meetingScreen = ScreenInterruptionObserver()
        let meetingArchive = MeetingRecorder.archive(supportDirectory: TranscriptStore.defaultURL().deletingLastPathComponent())
        let meetingRecorder = MeetingRecorder(source: CoreAudioTapSource(), screen: meetingScreen, archive: meetingArchive)
        let meeting = MeetingController(recorder: meetingRecorder, screen: meetingScreen, archive: meetingArchive)
        attach(meeting)
        meeting.finishLeftovers()

        let level = micCapture.capture
        let pill = PillController(level: { level.reading })
        let inserter = TextInserter(
            syntheticStamp: SyntheticEvents.stamp, inputGeneration: { [weak self] in self?.hotkeyService?.userInputGeneration },
            focus: UISmoke.focus(), isTrusted: UISmoke.trust())
        let screenObserver = ScreenInterruptionObserver()
        inserter.screenAway = { screenObserver.isAway }
        inserter.screenEpoch = { screenObserver.awayEpoch }
        inserter.liveScreenAway = { screenObserver.liveIsAway() }
        watchForMicInterruptions()
        if let store {
            // The launch's audio purge prunes text past its limit, off the main thread and ahead of the audio sweep. A Paste
            // Last restored before it finishes is checked against the same cutoff when it does.
            do { try inserter.restoreLast(from: store) } catch { Log.app.error("last transcript unavailable: \(error.localizedDescription, privacy: .public)") }
        }
        // A UI smoke run (MOUTHTYPE_UI_SMOKE=1) dictates with a fake capture and engine: no microphone, no speech model.
        let smokeFakes = UISmoke.fakes()
        let engine: any DictationEngine = smokeFakes?.engine ?? HostEngine(host: engineHost)
        let sounds = ClickSoundPlayer()
        cueSounds = sounds
        let cards = DeliveryCardController()
        cards.anchor = { [weak pill] in pill?.cardAnchor(keeping: $0) }
        let presenter = DeliveryCardPresenter(surface: cards, clipboard: SystemClipboard(), clock: SystemDictationClock())
        cards.onAction = { [weak presenter] action in presenter?.perform(action) }
        cards.onDismiss = { [weak presenter] in presenter?.userDismissed() }
        cardController = cards
        cardPresenter = presenter
        let cleanupSettings = CleanupSettings.load()
        if cleanupSettings.enabled, cleanupSettings.style == .formal { ProfanityRemover.prewarm() }
        var pipeline = DictationPipeline(
            store: store.map(TranscriptStoreWriter.init), archive: archive, engine: engine, clock: SystemDictationClock()
        )
        pipeline.vocabulary = SavedVocabulary(words: dictionary, phrases: phrases)
        pipeline.smart = smokeFakes == nil ? cleanerHost : nil
        pipeline.historyWriteFailureChanged = { [weak self] failed in self?.diagnostics.historyWriteFailure = failed }
        pipeline.languageRequest = { DictationLanguageSetting.load().request() }
        pipeline.languageResolver = LanguageResolver(detector: NLLanguageDetector())
        let dictation = DictationController(
            capture: smokeFakes?.capture ?? micCapture, engine: engine, pipeline: pipeline,
            inserter: inserter, pill: pill, sounds: sounds, clock: SystemDictationClock(), cards: presenter,
            audioQuiet: audioQuiet, activity: ProcessRecordingActivity(), previewEnabled: { LivePreviewPreference.isEnabled() },
            screenInterruptions: screenObserver,
            keyboardLanguage: { KeyboardLanguageMatcher().language() },
            missingTranslationSources: missingTranslationSources,
            scratchpad: scratchpad
        )
        self.pill = pill
        self.inserter = inserter
        self.dictation = dictation
        if let store {
            recovery = CrashRecovery(
                store: store, archive: archive, pipeline: pipeline, cards: presenter, pill: pill, clock: SystemDictationClock(),
                launchedAt: launchedAt
            )
            // Not behind the speech model like the offer: with one that won't load, this would never run.
            Task { [recovery] in await recovery?.scrubSecureTakes() }
        }
        draftOffer = DraftOffer(recovery: .standard, cards: presenter)
        let ledger = CorrectionLedger()
        correctionLedger = ledger
        let watcher = CorrectionWatcher(
            reader: AccessibilityFieldReader(), dictionary: dictionary, ledger: ledger,
            store: store.map(CorrectionStoreWriter.init), cards: presenter, clock: SystemDictationClock(),
            input: { [weak self] in self?.hotkeyService?.userInputGeneration },
            canOffer: { [weak dictation] in dictation?.phase == .idle }
        )
        watcher.onNotice = { [weak pill] message in pill?.showMessage(message, duration: 4) }
        dictation.corrections = watcher
        correctionWatcher = watcher

        pill.onLevel = { [weak menuBar] level in menuBar?.setLevel(level) }
        let history = HistoryMenuSection(store: store, onError: { [weak self] error in self?.diagnostics.historyError = error })
        history.onItemsChanged = { [weak menuBar] in menuBar?.relayout() }
        settingsStore = store
        settingsArchive = archive
        let showHelp: @MainActor () -> Void = { [weak self] in HelpMenuSection.showGuide(copyOnly: self?.diagnostics.copyOnly == true) }
        let settingsSection = SettingsMenuSection(
            open: { [weak self] in self?.settingsWindow.present(destination: .settings(.general)) },
            openHome: { [weak self] in self?.settingsWindow.present(page: .home) }, showHelp: showHelp)
        menuBar.add(
            section: AttentionMenuSection(
                diagnostics: diagnostics,
                open: { [weak self] in
                    guard let self else { return }
                    if self.diagnostics.microphoneStatus != .authorized
                        || (!self.diagnostics.accessibilityGranted && !self.diagnostics.copyOnly)
                    {
                        self.showSetup(welcome: false)
                    } else {
                        self.settingsWindow.present(destination: .settings(.health))
                    }
                }))
        menuBar.add(section: EngineRetryMenuSection(host: engineHost), startsGroup: false)
        menuBar.add(section: UpdateAvailableMenuSection(updater: appUpdater), startsGroup: false)
        menuBar.add(section: settingsSection)
        settingsSection.install(on: NSApp)
        menuBar.add(
            section: LanguageMenuSection(
                current: { DictationLanguageSetting.load() },
                select: { [weak self] in self?.settingsWindow.model.setDictationLanguage($0) },
                isBusy: { [weak self] in
                    (self?.dictation?.phase ?? .idle) != .idle || self?.recovery?.isRecovering == true
                },
                openSettings: { [weak self] in self?.settingsWindow.present(destination: .settings(.general)) }),
            startsGroup: false)
        menuBar.add(
            section: ActionsMenuSection(
                onPasteLast: { [weak self] in self?.pasteLast() }, onCopyLast: { [weak self] in self?.copyLast() }
            ))
        menuBar.add(section: history, startsGroup: false)
        menuBar.add(
            section: PauseHistoryMenuSection(
                isPaused: { HistoryPauseSetting.isPaused() },
                setPaused: { [weak self] in self?.settingsWindow.model.setHistoryPaused($0) }),
            startsGroup: false)
        menuBar.add(
            section: TransformSelectionMenuSection(
                open: { [weak self] in self?.selectionCleanupWindow.present(transform: $0) },
                editTransforms: { [weak self] in self?.settingsWindow.present(page: .transforms) },
                aiUnavailableReason: { [weak self] in self?.selectionCleanupModel.transformUnavailableReason },
                capture: { [weak self] in
                    guard let self else { return .unavailable }
                    guard AXIsProcessTrusted() else { return .accessDenied }
                    return await self.selectionCleanupModel.captureForMenuOffMain()
                },
                customTransforms: { [store = customTransformStore] in (try? store.all()) ?? [] },
                openCustom: { [weak self] in self?.selectionCleanupWindow.present(custom: $0) }))
        menuBar.add(
            section: VoiceEditMenuSection { [weak self] mode in self?.openVoiceEdit(mode) }, startsGroup: false)
        menuBar.add(section: FileTranscriptionMenuSection { [weak self] in self?.settingsWindow.present(destination: .transcribeFile) }, startsGroup: false)
        let meetingSection = MeetingMenuSection(meeting: meeting)
        self.meetingSection = meetingSection
        menuBar.add(section: meetingSection, startsGroup: false)
        menuBar.add(section: ScratchpadMenuSection { [weak self] in self?.scratchpadWindow.present() }, startsGroup: false)
        if let recovery {
            recovery.canRecover = { [weak self, weak dictation, weak engineHost, weak recovery] in
                guard dictation?.phase == .idle, recovery?.isRecovering != true, let engineHost else { return false }
                guard self?.isTerminating != true, self?.isWritingHistory != true, self?.appUpdater.blocksNewWork != true,
                    self?.fileTranscriptionQueue.isBusy != true
                else { return false }
                if case .ready = engineHost.state { return true }
                return false
            }
            menuBar.add(section: SavedRecordingsMenuSection(recovery: recovery, canRecover: recovery.canRecover), startsGroup: false)
            recovery.onFinished = { [weak self, weak menuBar] in
                menuBar?.refresh()
                // An unbuilt window has nothing on screen; its first present reloads the page.
                guard let home = self?.builtSettingsWindow?.model.home else { return }
                home.refreshRecoverability()
                home.startReload()
            }
        }
        dictation.canStartRecording = { [weak self] in
            guard self?.isTerminating != true, self?.isWritingHistory != true, self?.recovery?.isRecovering != true,
                self?.appUpdater.blocksNewWork != true, self?.fileTranscriptionQueue.isBusy != true,
                self?.voiceEditModel.phase.holdsMicrophone != true, self?.microphoneHeld(byOtherThan: .dictation) != true
            else { return false }
            self?.builtSettingsWindow?.model.home.stopPlayback()
            return true
        }
        menuBar.add(section: UpdateMenuSection(updater: appUpdater), isFooter: true)
        menuBar.add(section: HelpMenuSection(onShow: showHelp), isFooter: true)
        self.menuBar = menuBar
        menuBar.onRefresh = { [weak self] in self?.refreshDiagnostics() }
        microphoneSection.onStatusChanged = { [weak self] status in
            guard let self, status == .authorized, !self.micCapture.isPrepared, !self.micCapture.preparation.isPreparing else { return }
            Task { _ = await self.prepareCapture() }
        }
        historySection = history
        dictation.onAttemptFinished = { [weak self, weak menuBar] in
            menuBar?.refreshAfterTake(); self?.builtSettingsWindow?.model.home.refreshRecoverability()
            // Health reads this cached summary, so a take that completes while it is open must update it.
            if self?.builtSettingsWindow != nil { self?.refreshLatency() }
        }
        dictation.onHandsFreeChanged = { [weak menuBar] active in menuBar?.setHandsFree(active) }
        dictation.onPauseChanged = { [weak self, weak pill] paused in
            self?.setPauseShortcut(active: paused != nil)
            pill?.setRecordingPaused(paused)
        }
        dictation.interceptHotkey = { [weak self, weak dictation] event in
            guard let self,
                self.setupModel.interceptShortcut(
                    event, recording: dictation?.phase == .recording,
                    fromMouse: self.hotkeyService?.pressFromMouse == true || self.hotkeyService?.pressFromTriggerKey == true)
            else { return false }
            // A lock taken here has no take to end it.
            if case let .locked(start, _) = event { self.hotkeyService?.releaseLock(startedAt: start) }
            return true
        }
        dictation.onProcessingChanged = { [weak self] on in self?.hotkeyService?.setProcessing(on) }
        dictation.onTakeEvent = { [dictationHook] event in dictationHook.send(event) }
        dictation.wantsTakeEvents = { [dictationHook] in dictationHook.isChosen }
        dictation.onLockEnded = { [weak self] in self?.hotkeyService?.releaseLock(startedAt: $0) }
        dictation.copyOnly = { [weak self] in self?.diagnostics.copyOnly == true }
        diagnostics.onCopyOnlyChange = { [weak self] in
            guard let self else { return }
            systemSection.update(accessibilityGranted: diagnostics.accessibilityGranted, copyOnly: diagnostics.copyOnly)
        }
        dictation.onTakeEnded = { [weak self] in self?.hotkeyService?.takeEnded(startedAt: $0) }
        dictation.onAutomationLock = { [weak self] in self?.hotkeyService?.adoptLockedRecording(startedAt: $0) }
        menuBar.onStartDictation = { [weak dictation] in dictation?.enqueueAutomation(.toggle) }
        menuBar.onStopDictation = { [weak dictation] in dictation?.stopHandsFree() }
        menuBar.onCancelDictation = { [weak dictation] in
            guard let dictation else { return }
            Task { await dictation.cancelHandsFree() }
        }
        pill.onControl = { [weak dictation] control in dictation?.handle(control: control) }
        systemSection.onToggleRemap = { [weak self] in self?.toggleRemap() }
        systemSection.onChangeShortcut = { [weak self] in self?.showShortcutEditor() }
        systemSection.update(shortcut: ShortcutSettings.load())
        systemSection.update(remapChecked: remapCoordinator.menuChecked)
        registerGlobalShortcuts()
        trackStatus()

        refreshDiagnostics()
        observeDiagnosticModels()
        // A smoke run never loads a speech or cleanup model.
        if !UISmoke.isEnabled() {
            engineHost.start()
            cleanerHost.start()
        }
        offerRecoveryWhenReady()
        let diagnosticLaunch = CaptureSelfTest.seconds(in: arguments) != nil || InputProbe.mode(in: arguments) != nil
        let showFirstSetup =
            !diagnosticLaunch
            && SetupLaunchPolicy.claimPresentation(
                defaults: .standard,
                microphone: MicrophoneAccess.status, accessibility: accessibility.isGranted)
        if UISmoke.usesRealMicrophone() { Task { await setUpCapture(requestPermission: diagnosticLaunch) } }

        accessibility.onChange = { [weak self] granted in self?.accessibilityChanged(granted) }
        accessibility.start(prompt: diagnosticLaunch)
        if showFirstSetup { showSetup(welcome: true) }
        appUpdater.start()
        finishLaunch()
    }

    /// Links come in through our own GetURL handler so the sender's pid can be read off the event. Anything that still reaches
    /// the system's open-URLs path has no sender and is treated as unknown.
    public func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text) else { return }
        handleOpen([url], sender: AutomationSenderResolver.resolve(event: event))
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        handleOpen(urls, sender: .unknown)
    }

    private func handleOpen(_ urls: [URL], sender: AutomationSender) {
        guard !isTerminating else { return }
        guard launchComplete else { pendingOpenURLs.append((urls, sender)); return }
        let router = automationRouter()
        for url in urls {
            // `mouthtype://smoke/dictate` exists only in a smoke run. Without the flag it is logged and dropped here.
            if UISmoke.handle(url, dictate: { [weak self] in self?.smokeDictate() }) != .notSmoke { continue }
            switch router.handle(url, sender: sender) {
            case .disabled:
                showNotice(Self.automationOffNotice, duration: 5) { NSWorkspace.shared.open(Self.automationGuideURL) }
            case .refusedFromBrowser:
                showNotice(PillMessage("Ignored from a browser", detail: "Open this link from another app"), duration: 3)
            case .performed, .rejected:
                break
            }
        }
    }

    static let automationOffNotice = PillMessage("Automation is off", detail: "Click to see how to turn it on")
    static let automationGuideURL = URL(string: "https://docs.mouthtype.app/automation/")!

    /// A line on the pill that never takes a live recording's place. With `onClick`, a click on the line runs it.
    private func showNotice(_ message: PillMessage, duration: TimeInterval = 2.5, onClick: (@MainActor () -> Void)? = nil) {
        if let dictation {
            dictation.showNotice(message, duration: duration, onClick: onClick)
        } else if let onClick {
            pill?.showClickableMessage(message, duration: duration, onClick: onClick)
        } else {
            pill?.showMessage(message, duration: duration)
        }
    }

    /// One dictation through the normal controller: a start, then a stop queued behind it.
    private func smokeDictate() {
        guard let dictation else { return }
        dictation.enqueueAutomation(.start)
        dictation.enqueueAutomation(.stop)
    }

    private func automationRouter() -> AutomationRouter {
        AutomationRouter(
            actions: AutomationActions(
                // Queued, so a stop or cancel that follows a start waits for the recording the start is still bringing up.
                startDictation: { [weak self] in self?.dictation?.enqueueAutomation(.start) },
                stopDictation: { [weak self] in self?.dictation?.enqueueAutomation(.stop) },
                toggleDictation: { [weak self] in self?.dictation?.enqueueAutomation(.toggle) },
                cancelDictation: { [weak self] in self?.dictation?.enqueueAutomation(.cancel) },
                copyLast: { [weak self] in self?.copyLast() },
                pasteLast: { [weak self] in self?.pasteLast() },
                // present(page:) moves through SettingsModel.select, so an unsaved spelling or phrase draft still asks first.
                open: { [weak self] page in self?.settingsWindow.present(destination: page.destination) }
            ))
    }

    /// Clicking the Dock icon with nothing open brings up the main window. Not in Never, where there is no Dock icon to click.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard launchComplete, !flag, DockIconMode.current() != .never else { return true }
        settingsWindow.present(page: .home)
        return false
    }

    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard launchComplete else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: "Open Mouthtype", action: #selector(openFromDockMenu), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func openFromDockMenu() { settingsWindow.present(page: .home) }

    public func applicationDidBecomeActive(_ notification: Notification) {
        builtSyncOwner?.trigger()
        guard menuBar != nil else { return }
        refreshDiagnostics()
        guard !micCapture.preparation.isPreparing else { return }
        Task {
            refreshMicrophone()
            _ = await prepareCapture()
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if launchRefused { return .terminateNow }
        if isTerminating { return .terminateLater }
        if deferQuitForQueuedURLs(sender: sender) { return .terminateLater }
        return beginTermination(sender: sender)
    }

    private func beginTermination(sender: NSApplication, waitForStore: Bool = true) -> NSApplication.TerminateReply {
        // A quit during the open waits for the outcome, up to storeQuitDeadline. Launch then continues as it always did
        // before a quit was handled, and the quit follows.
        if waitForStore, storeOpenInFlight {
            holdQuitForStore(sender: sender)
            return .terminateLater
        }
        guard !askingToQuit || signalShutdown else {
            appUpdater.installWasDeferred()
            return .terminateCancel
        }
        askingToQuit = true
        appUpdater.quitBegan()
        let mayQuit = Self.mayQuit(
            allowsTermination: appUpdater.allowsTermination,
            resolveDraft: { signalShutdown ? saveDraftsForSignal() : (builtSettingsWindow?.resolveDraftForQuit() ?? true) },
            resolveFiles: { signalShutdown || resolveFilesForQuit() },
            resolveScratchpad: { signalShutdown || !scratchpad.holdsSomething || confirmQuitWithScratchpad() })
        askingToQuit = false
        guard mayQuit else {
            appUpdater.installWasDeferred()
            // A signal can quit while a question is up, and that quit is still going ahead.
            if !isTerminating { appUpdater.quitWasCancelled() }
            return .terminateCancel
        }
        // Again, as a signal quit that failed under the question has cleared it.
        appUpdater.quitBegan()
        isTerminating = true
        termination.begin(
            preserve: preserveForQuit,
            settleClipboard: { [self] in
                await inserter?.prepareForTermination()
            },
            reply: { [self] ready in
                if !ready { isTerminating = false; storeOpenActivity.withdrawQuit(); appUpdater.installWasDeferred() }
                // The draft the user agreed to discard goes only once the quit is certain; a delayed quit keeps it.
                if ready, !signalShutdown { builtSettingsWindow?.discardDraftForQuit() }
                replyToTermination(sender, ready)
                if !ready, !signalShutdown { reportUnsavedRecording() }
                // After the alert, so a pending install doesn't ask for another quit under it. A second quit agreed to
                // meanwhile is still going ahead.
                if !ready, !isTerminating { appUpdater.quitWasCancelled() }
            })
        return .terminateLater
    }

    /// A signal can't ask whether to keep a draft, so both editors' drafts go to disk and stay in Application Support/Mouthtype/drafts.
    private func saveDraftsForSignal() -> Bool {
        // Drafts live in the settings window's editors; if it was never built there is nothing to save.
        guard let window = builtSettingsWindow else { return true }
        let saved = DraftRecovery.standard.saveDrafts(spellings: window.model.spellings, phrases: window.model.phrases)
        if !saved.isEmpty { Log.app.info("saved \(saved.count, privacy: .public) unsaved draft(s) before quitting on a signal") }
        return true
    }

    /// The file list is only in memory, so a quit that would lose part of it asks. A signal can't, and nothing is written for it.
    private func resolveFilesForQuit() -> Bool {
        let named = fileTranscriptionQueue.quitLosses
        guard named != FileTranscriptionQueue.QuitLosses() else { return true }
        guard confirmQuitWithFiles(named) else { return false }
        // Files keep finishing under the question. A transcript or typed names it didn't count are asked about, once.
        let now = fileTranscriptionQueue.quitLosses
        return now.unsaved <= named.unsaved && (named.unsavedNames || !now.unsavedNames) || confirmQuitWithFiles(now)
    }

    static func mayQuit(
        allowsTermination: Bool, resolveDraft: () -> Bool, resolveFiles: () -> Bool = { true },
        resolveScratchpad: () -> Bool = { true }
    ) -> Bool {
        allowsTermination && resolveDraft() && resolveFiles() && resolveScratchpad()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        guard !launchRefused else { return }
        isTerminating = true
        // First, so the meeting is on disk before anything else is torn down.
        meeting?.stopForQuit()
        // A meeting's text still on its way to disk, after a signal or Quit over the warning.
        meeting?.textStore.flush()
        builtSyncOwner?.quit()
        dictationHook.quit()
        // Waited for only with the setting on, and for a second at most. Quitting never waits on the audio queue otherwise.
        micCapture.capture.releaseReadyInput(wait: BluetoothMicReady.current() != .off)
        audioPurgeLoop?.cancel()
        audioQuiet.end()
        fileTranscriptionQueue.cancel()
        guard menuBar != nil else { return }
        shortcuts.unregisterAll()
        hotkeyService?.stop()
        _ = fnRemap.restore()
    }

    private func reportStoreOpen(_ outcome: StoreOpenOutcome) {
        if let moved = outcome.quarantinedTo {
            Log.app.error("history database was damaged; moved to \(moved.lastPathComponent, privacy: .public)")
            diagnostics.historyNotice = outcome.quarantineNotice
        }
        if let failure = outcome.failure {
            Log.app.error("history unavailable: \(failure, privacy: .public)")
            diagnostics.historyOpenFailure = "History couldn't be opened: \(failure)"
        }
    }

    private var audioPurgeLoop: Task<Void, Never>?
    private var searchIndexCheck: Task<Void, Never>?

    /// Checks the history search index once, after launch has settled and no take is in progress. Damage that a search or
    /// write finds sooner is repaired there; this catches damage nothing has touched yet.
    private func scheduleSearchIndexCheck(store: TranscriptStore?) {
        guard let store else { return }
        searchIndexCheck?.cancel()
        searchIndexCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            var attempts = 0
            while !Task.isCancelled, attempts < 60 {
                guard let self, !self.isTerminating else { return }
                if self.dictation?.phase == .idle { break }
                attempts += 1
                try? await Task.sleep(for: .seconds(10))
            }
            guard !Task.isCancelled, attempts < 60 else { return }
            await Task.detached(priority: .utility) {
                do { try store.verifySearchIndex() } catch {
                    Log.app.error("search index check failed: \(String(describing: error), privacy: .public)")
                }
            }.value
        }
    }

    /// A menu bar app can stay up for weeks, so a launch-only sweep would let the archive grow past its age and size limits.
    private func purgeAudio(archive: AudioArchive, store: TranscriptStore?) {
        guard let store else { return }
        audioPurgeLoop?.cancel()
        audioPurgeLoop = Task { [weak self] in
            await AudioPurgeLoop.run(
                shouldStop: { @MainActor in self?.isTerminating ?? true },
                isIdle: { @MainActor in self?.dictation?.phase == .idle },
                purge: { @MainActor in self?.runAudioPurge(archive: archive, store: store) }
            )
        }
        runAudioPurge(archive: archive, store: store)
    }

    private func runAudioPurge(archive: AudioArchive, store: TranscriptStore) {
        let policy = AudioRetentionPreference.load()
        let textAge = TextRetentionPreference.load()
        Task.detached {
            let now = Date()
            // Text first: it is quick, and Paste Last may already hold a take that is about to lose its text.
            do {
                if let cutoff = try TextRetentionPreference.prune(store, age: textAge, now: now) {
                    Log.app.info("text retention cleared takes")
                    // A cached Paste Last or Copy Last transcript may belong to a take that just lost its text.
                    await MainActor.run { [weak self] in
                        self?.inserter?.forgetLast(from: store, startedBefore: cutoff)
                        // Imported takes past the limit are deleted, so Settings' count of them is out of date.
                        if let importer = self?.builtSettingsWindow?.model.historyImport { Task { await importer.refreshCount() } }
                    }
                }
            } catch {
                Log.app.error("text retention failed: \(String(describing: error), privacy: .public)")
            }
            // Offered pairs hold dictated words, so they age out with the text whether or not any take lost its text.
            if let cutoff = textAge.cutoff(at: now) {
                await MainActor.run { [weak self] in self?.correctionLedger?.pruneOffers(olderThan: cutoff) }
            }
            do {
                let removed = try AudioRetentionMaintenance.prune(archive: archive, store: store, policy: policy, now: now)
                Log.app.info("audio purge removed \(removed.count, privacy: .public) files")
                if !removed.isEmpty {
                    await MainActor.run { NotificationCenter.default.post(name: .savedRecordingsMayHaveChanged, object: nil) }
                }
            } catch {
                Log.app.error("audio purge failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func pasteLast() {
        guard !isTerminating else { return }
        guard let inserter else { return }
        Task {
            guard let pasted = await inserter.pasteLastCapturingTake() else {
                showNotice(PillMessage("Nothing to paste yet"))
                return
            }
            guard let dictation else { return }
            dictation.presentPasteLastCard(for: pasted.result, transcript: pasted.transcript, takeID: pasted.takeID)
        }
    }

    private func copyLast() {
        guard let inserter else { return }
        showNotice(PillMessage(inserter.copyLast() ? "Copied" : "Nothing to copy yet"))
    }

    /// Fn-key presence comes from an IOHIDManager enumeration, so the 2 s setup poll reuses the last full check's answer.
    private var cachedFnKeyPresent: Bool?

    private func refreshGlobeCheck(log: Bool = true, reuseFnPresence: Bool = false) {
        let check: GlobeKeyCheck
        if reuseFnPresence, let cached = cachedFnKeyPresent {
            check = GlobeKeyCheck.current(fnKeyPresent: cached)
        } else {
            check = GlobeKeyCheck.current()
            cachedFnKeyPresent = check.fnKeyPresent
        }
        // With the remap on the system never sees the Globe key, so its action can't conflict.
        systemSection.update(globe: remapCoordinator.isActive ? nil : check)
        systemSection.update(remapChecked: remapCoordinator.menuChecked)
        systemSection.update(shortcut: ShortcutSettings.load())
        diagnostics.globe = remapCoordinator.isActive ? nil : check
        diagnostics.remapChecked = remapCoordinator.menuChecked
        diagnostics.remapConflict = remapCoordinator.conflict
        diagnostics.shortcut = ShortcutSettings.load()
        guard log else { return }
        Log.permissions.info(
            "globe key action \(String(describing: check.action), privacy: .public), fn key present \(check.fnKeyPresent, privacy: .public), conflict \(check.hasConflict, privacy: .public)")
    }

    private func refreshMicrophone() {
        microphoneSection.refresh()
        diagnostics.microphoneStatus = MicrophoneAccess.status
        Log.permissions.info("microphone status \(MicrophoneAccess.statusText(for: MicrophoneAccess.status), privacy: .public)")
        refreshStatusIcon()
    }

    private func refreshDiagnostics() {
        _ = accessibility.tick()
        setupModel.refreshInstructions()
        refreshDiagnosticModels()
        refreshMicrophone()
        refreshGlobeCheck()
        diagnostics.accessibilityGranted = accessibility.isGranted
        diagnostics.hotkeyHealth = hotkeyService?.health ?? .off
        dictionary.reloadIfChanged()
        if case .error(let message) = dictionary.status { diagnostics.dictionaryError = message } else { diagnostics.dictionaryError = nil }
        diagnostics.phrasesError = phrases.healthError()
        if builtSettingsWindow != nil { refreshLatency() }
    }

    private func refreshLatency() {
        diagnostics.latency = try? settingsStore?.latencySummary()
    }

    /// The setup poll refreshes only what `SetupReadiness` reads. Engine state and microphone preparation are observed
    /// directly. The Globe conflict is rechecked here too, since the user can change it in System Settings while setup is open.
    private func refreshSetupReadiness() {
        _ = accessibility.tick()
        refreshGlobeCheck(log: false, reuseFnPresence: true)
        diagnostics.microphoneStatus = MicrophoneAccess.status
        diagnostics.accessibilityGranted = accessibility.isGranted
        diagnostics.hotkeyHealth = hotkeyService?.health ?? .off
    }

    private func refreshDiagnosticModels() {
        diagnostics.refreshModels(
            speech: engineHost.statusText,
            failed: { if case .failed = engineHost.state { true } else { false } }(),
            cleaner: cleanerHost, level: CleanupSettings.load().level)
    }

    private func observeDiagnosticModels() {
        withObservationTracking {
            refreshDiagnosticModels()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeDiagnosticModels() }
        }
    }

    private func editDictionary() {
        do {
            let url = try dictionary.createIfMissing()
            if !NSWorkspace.shared.open(url) { diagnostics.dictionaryError = "The dictionary file could not be opened." }
        } catch { diagnostics.dictionaryError = error.localizedDescription }
    }

    private func editPhrasesFile() {
        guard FileManager.default.fileExists(atPath: phrases.url.path) else {
            diagnostics.phrasesError = "The phrases file is gone. Add a phrase on the Transforms page to make a new one."
            return
        }
        if !NSWorkspace.shared.open(phrases.url) { diagnostics.phrasesError = "The phrase file could not be opened." }
    }

    private func refreshStatusIcon() {
        guard let menuBar, let dictation else { return }
        var engineFailed = false
        if case .failed = engineHost.state { engineFailed = true }
        if let pinned = StatusIcon.pinned(in: CommandLine.arguments) {
            menuBar.isPinned = true
            menuBar.setIcon(pinned)
            return
        }
        menuBar.setIcon(
            StatusIcon.resolve(
                phase: dictation.phase, engineFailed: engineFailed,
                microphoneAllowed: MicrophoneAccess.status == .authorized, accessibilityGranted: accessibility.isGranted,
                inputListening: diagnostics.hotkeyHealth == .listening, meetingRecording: meeting?.phase == .recording
            ))
    }

    /// Re-draws the icon whenever the dictation phase, the engine state or the input's health changes.
    private func trackStatus() {
        refreshStatusIcon()
        withObservationTracking {
            _ = dictation?.phase
            _ = engineHost.state
            _ = diagnostics.hotkeyHealth
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackStatus() }
        }
    }

    /// Once the engine is up, offers the dictation a crash cut off. Looks once per launch.
    private func offerRecoveryWhenReady() {
        guard !recoveryChecked else { return }
        guard case .ready = engineHost.state else {
            withObservationTracking {
                _ = engineHost.state
            } onChange: { [weak self] in
                Task { @MainActor in self?.offerRecoveryWhenReady() }
            }
            return
        }
        recoveryChecked = true
        let recovery = recovery, draftOffer = draftOffer
        Task {
            // One card at a time: a dictation a crash cut off goes first, and drafts wait on disk for the next launch.
            let scan = await recovery?.offerIfNeeded()
            if scan?.newest == nil { draftOffer?.offerIfNeeded() }
        }
    }

    func accessibilityChanged(_ granted: Bool) {
        Log.permissions.info("accessibility \(granted ? "allowed" : "needed", privacy: .public)")
        diagnostics.accessibilityGranted = granted
        systemSection.update(accessibilityGranted: granted, copyOnly: diagnostics.copyOnly)
        refreshStatusIcon()
        // The remap needs a tap to swallow its key.
        if !granted, remapCoordinator.isActive { remapCoordinator.deactivate() }
        guard let service = hotkeyService, service.isRunning else { return startInput() }
        service.accessibilityChanged(granted)
        inputStarted = service.isRunning
        refreshGlobeCheck()
    }

    private func startInput() {
        guard !inputStarted, shortcutSheet == nil else { return }
        let trusted = inputTrusted()
        if let mode = InputProbe.mode(in: CommandLine.arguments) {
            // The probes make taps.
            guard trusted else { return }
            inputStarted = true
            Task { await InputProbe.run(mode, remap: fnRemap) }
            return
        }
        inputStarted = true

        // Without the grant nothing is remapped, as there is no tap to swallow the key.
        let source = ShortcutSettings.load().map(HotkeySource.shortcut) ?? (trusted ? remapCoordinator.initialSource() : .fnFlag)
        let service = inputService(source)
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.verifyRemap() } }
        }
        do {
            try service.switchSource(source)
            try service.start()
        } catch {
            Log.hotkey.error("hotkey not started: \(String(describing: error), privacy: .public)")
            // With no tap there is nothing to swallow F19, so don't leave Fn remapped.
            remapCoordinator.deactivate()
            refreshGlobeCheck()
            inputStarted = false
            return
        }
        Log.hotkey.info("hotkey source \(String(describing: service.source), privacy: .public)")
        refreshGlobeCheck()
        systemSection.update(hotkeyHealth: service.health)
        diagnostics.hotkeyHealth = service.health
    }

    /// The one input listener, made on first use and feeding the controller.
    private func inputService(_ source: HotkeySource) -> HotkeyService {
        let service =
            hotkeyService
            ?? makeHotkeyService(
                .init(
                    source: source, configuration: .init(recordingMode: RecordingModePreference.current()),
                    mouseTrigger: MouseTriggerPreference.current(), triggerKey: TriggerKeyPreference.current()))
        service.onHealthChange = { [weak self] health in
            Log.hotkey.info("health \(health.statusText, privacy: .public)")
            self?.systemSection.update(hotkeyHealth: health)
            self?.diagnostics.hotkeyHealth = health
        }
        // iCloud sync builds the model with no window, and the window shows that same model later.
        service.onTriggerKeyStateChange = { [weak self] in
            guard let self, settingsModelBuilt else { return }
            settingsModel.refreshTriggerKeyState()
        }
        service.onWatchdog = { [weak self] in self?.verifyRemap() }
        service.onAccessibilityLost = { [weak self] in _ = self?.accessibility.tick() }
        service.onStopped = { [weak self] in
            self?.inputStarted = false
            self?.startInput()
        }
        hotkeyService = service
        if hotkeyLogTask == nil, let dictation { hotkeyLogTask = Task { await dictation.consume(service.events) } }
        return service
    }

    /// Something else (a login agent running `hidutil`) can rewrite the key mapping after we applied ours, which
    /// leaves Fn silently dead. Check at every watchdog tick and on wake; on an unrepairable loss, fall back to raw Fn.
    private func verifyRemap() {
        guard let service = hotkeyService, remapCoordinator.isActive, !remapCoordinator.verify() else { return }
        do {
            try service.switchSource(remapCoordinator.source)
        } catch {
            Log.hotkey.error("hotkey source switch failed: \(String(describing: error), privacy: .public)")
        }
        refreshGlobeCheck(log: false)
    }

    func toggleRemap() {
        guard ShortcutSettings.load() == nil else { return }
        let enable = !remapCoordinator.menuChecked
        let source = remapCoordinator.setEnabled(enable)
        if let service = hotkeyService {
            do {
                try service.switchSource(source)
            } catch {
                Log.hotkey.error("hotkey source switch failed: \(String(describing: error), privacy: .public)")
            }
        }
        // The choice is kept, but nothing stays remapped without a tap to swallow the key.
        if remapCoordinator.isActive, !inputTrusted() || hotkeyService?.isRunning != true { remapCoordinator.deactivate() }
        let state = remapCoordinator.isActive ? "on" : "off"
        Log.hotkey.info("fn remap \(state, privacy: .public)")
        refreshGlobeCheck()
    }

    private func setPauseShortcut(active: Bool) {
        guard active, ShortcutSettings.load()?.claimsLastAction(keyCode: GlobalShortcuts.Shortcut.pause.keyCode) != true else {
            shortcuts.setPauseAction(nil)
            return
        }
        shortcuts.setPauseAction { [weak self] in self?.dictation?.togglePause() }
    }

    func registerGlobalShortcuts() {
        shortcuts.unregisterAll()
        setPauseShortcut(active: dictation?.phase == .recording)
        let shortcut = ShortcutSettings.load()
        if shortcut?.claimsLastAction(keyCode: GlobalShortcuts.Shortcut.pasteLast.keyCode) != true {
            shortcuts.register(.pasteLast) { [weak self] in self?.pasteLast() }
        }
        if shortcut?.claimsLastAction(keyCode: GlobalShortcuts.Shortcut.copyLast.keyCode) != true {
            shortcuts.register(.copyLast) { [weak self] in self?.copyLast() }
        }
        if let voiceEdit = VoiceEditShortcut.current().shortcut, voiceEdit != shortcut.flatMap(ToneShortcut.carbon) {
            shortcuts.register(voiceEdit) { [weak self] in self?.openVoiceEdit() }
        }
        for registration in ToneShortcut.registrations(dictationShortcut: shortcut) {
            let tone = registration.tone
            shortcuts.register(registration.shortcut) { [weak self] in self?.dictation?.enqueueAutomation(.toggle, tone: tone) }
        }
        if let translate = TranslateShortcut.registration(dictationShortcut: shortcut) {
            shortcuts.register(translate) { [weak self] in
                // Without a language this would start an ordinary take, so it starts nothing.
                guard let target = TranslateShortcut.target() else { return }
                self?.dictation?.enqueueAutomation(.toggle, translation: target)
            }
        }
    }

    private func openVoiceEdit(_ mode: VoiceEditMode = .selection) {
        VoiceEditAccess.open(
            trusted: AXIsProcessTrusted(), present: { voiceEditWindow.present(mode) },
            refuse: { showNotice($0, duration: 3) })
    }

    private func activateShortcutWithoutAccessibility(_ shortcut: DictationShortcut?) -> String? {
        guard let shortcut, shortcut.worksWithoutAccessibility else {
            return "Without Accessibility, use a key with ⌘, ⌥ or ⌃, or a function key."
        }
        // Paste Last and the others yield to the new keys; the caller registers them again.
        shortcuts.unregisterAll()
        if remapCoordinator.isActive, !remapCoordinator.deactivate() { return "Fn could not be restored. Try again." }
        let service = inputService(.shortcut(shortcut))
        do {
            try service.switchSource(.shortcut(shortcut))
            try service.start()
            return nil
        } catch {
            service.stop()
            return "Another app is using that shortcut. Try a different one."
        }
    }

    private func activateShortcut(_ shortcut: DictationShortcut?) -> String? {
        guard inputTrusted() else { return activateShortcutWithoutAccessibility(shortcut) }
        guard let service = hotkeyService else { return nil }
        let source: HotkeySource
        if let shortcut {
            guard remapCoordinator.deactivate() else { return "Fn could not be restored. Try again." }
            source = .shortcut(shortcut)
        } else {
            source = remapCoordinator.initialSource()
        }
        do {
            try service.switchSource(source)
            try service.start()
            return nil
        } catch {
            service.stop()
            remapCoordinator.deactivate()
            return "The input listener could not start. Check Accessibility access, then try again. Your previous shortcut is still saved."
        }
    }

    func activateRecordingMode(_ mode: RecordingMode) -> InputChange {
        guard shortcutSheet == nil else { return InputChange(error: "Finish changing the shortcut before changing recording behavior.") }
        guard let service = hotkeyService else { return InputChange() }
        let source = ShortcutSettings.load().map(HotkeySource.shortcut) ?? (inputTrusted() ? remapCoordinator.initialSource() : .fnFlag)
        var carried: UInt64?
        do {
            let cancelledTake = try service.switchRecordingMode(mode, source: source)
            carried = service.lockedTakeStart
            // Without the grant a running listener has already restarted, and a stopped one has nothing to start.
            if inputTrusted() { try service.start() }
            inputStarted = service.isRunning
            return InputChange(cancelledTake: cancelledTake)
        } catch {
            service.stop()
            inputStarted = false
            // The stopped service can restore the saved behavior without installing taps.
            _ = try? service.switchRecordingMode(RecordingModePreference.current())
            // The take is still recording, and stopping the listener dropped its lock.
            if let carried { service.adoptLockedRecording(startedAt: carried) }
            remapCoordinator.deactivate()
            refreshGlobeCheck()
            return InputChange(
                error: "The input listener could not start. Check Accessibility access, then try again. Your previous recording behavior is still saved.")
        }
    }

    func activateMouseTrigger(_ trigger: MouseTrigger) -> InputChange {
        guard let service = hotkeyService else { return InputChange() }
        do {
            return InputChange(cancelledTake: try service.switchMouseTrigger(trigger))
        } catch {
            return InputChange(
                error: "The mouse button could not be listened to. Check Accessibility access, then try again. Your previous choice is still saved.")
        }
    }

    /// Why a settings file can't be imported while this is going on, or nil.
    static func importBlockReason(
        dictationPhase: DictationController.Phase?, startReserved: Bool, voiceEditActive: Bool, recovering: Bool,
        recordingShortcut: Bool, terminating: Bool
    ) -> String? {
        if terminating { return "Mouthtype is closing." }
        if (dictationPhase ?? .idle) != .idle || startReserved { return "Finish or cancel the current dictation first." }
        if voiceEditActive { return "Finish the voice edit first." }
        if recovering { return "Wait for the recovery to finish." }
        if recordingShortcut { return "Finish changing the shortcut first." }
        return nil
    }

    /// The shortcut editor's save and close, for a shortcut that came from a settings file.
    private func applyImportedShortcut(_ shortcut: DictationShortcut?) -> String? {
        guard shortcutSheet == nil else { return "Finish changing the shortcut first." }
        let error = ShortcutSettings.apply(shortcut, activate: activateShortcut)
        resumeAfterImportedShortcut()
        return error
    }

    /// Tests replace it, as the real one installs an event tap and global shortcuts.
    lazy var resumeAfterImportedShortcut: @MainActor () -> Void = { [weak self] in self?.resumeShortcutInput() }

    /// Puts the input listener and the global shortcuts back on the saved dictation shortcut.
    private func resumeShortcutInput() {
        if !inputTrusted() {
            // Nothing to report: startInput holds the saved shortcut again if macOS can.
            hotkeyService?.stop()
            inputStarted = false
        } else if let error = activateShortcut(ShortcutSettings.load()) {
            pill?.showMessage(error)
            hotkeyLogTask?.cancel()
            hotkeyLogTask = nil
            hotkeyService = nil
            inputStarted = false
        }
        startInput()
        registerGlobalShortcuts()
        refreshGlobeCheck()
    }

    private func showShortcutEditor() {
        if shortcutSheet != nil { settingsWindow.present(); return }
        guard dictation?.phase == .idle else {
            pill?.showMessage("Finish or cancel this dictation before changing its shortcut")
            return
        }
        guard remapCoordinator.deactivate() else {
            pill?.showMessage("Fn could not be restored. Try changing the shortcut again.")
            return
        }
        hotkeyService?.stop()
        shortcuts.unregisterAll()
        let sheet = ShortcutRecorderSheet(
            saved: ShortcutSettings.load(),
            copyOnly: diagnostics.copyOnly,
            apply: { [weak self] shortcut in
                guard let self else { return "Mouthtype is closing." }
                return ShortcutSettings.apply(shortcut, activate: self.activateShortcut)
            },
            onClose: { [weak self] in
                guard let self else { return }
                self.shortcutSheet = nil
                guard !self.isTerminating else { return }
                self.resumeShortcutInput()
            })
        shortcutSheet = sheet
        settingsWindow.present()
        if let parent = settingsWindow.topmostWindow { sheet.present(over: parent) } else { sheet.close() }
    }

    private func showSetup(welcome: Bool) {
        guard dictation?.phase == .idle, recovery?.isRecovering != true else {
            pill?.showMessage("Finish or cancel this dictation before opening setup")
            return
        }
        setupWindow.present(welcome: welcome)
    }

    private func requestSetupMicrophone() {
        switch MicrophoneAccess.status {
        case .denied, .restricted:
            NSWorkspace.shared.open(MicrophoneAccess.settingsURL)
        default:
            Task {
                await MicrophoneAccess.requestIfUndetermined()
                refreshMicrophone()
                _ = await prepareCapture()
            }
        }
    }

    /// A test take starts only while no dictation is recording or processing (none built counts as idle), nothing else
    /// holds the microphone and no file is on the engine.
    static func testTakeAdmitted(dictationPhase: DictationController.Phase?, microphoneHeldElsewhere: Bool, transcribingFile: Bool) -> Bool {
        (dictationPhase ?? .idle) == .idle && !microphoneHeldElsewhere && !transcribingFile
    }

    /// True while a consumer other than `owner` is recording from the shared microphone. Dictation, the setup test
    /// take and voice edit all ask this before they start.
    private func microphoneHeld(byOtherThan owner: CaptureOwner) -> Bool {
        micCapture.holder.map { $0 != owner } ?? false
    }

    /// Releases a microphone kept running when nobody is at the Mac.
    func watchForMicInterruptions(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
    ) {
        micReadyInterruptions = MicReadyInterruptions(workspaceCenter: workspaceCenter, distributedCenter: distributedCenter) {
            [weak self] in self?.micCapture.capture.releaseReadyInput()
        }
    }

    private func microphoneSelectionChanged() {
        micCapture.invalidatePreparation()
        micCapture.capture.releaseReadyInput()
        guard dictation?.phase == .idle, micCapture.holder == nil, !isTerminating else { return }
        Task { _ = await prepareCapture() }
    }

    /// A test take lets go of the microphone. A selection change during the take skipped its preparation, so redo it now.
    private func testTakeReleasedMicrophone() {
        guard Self.needsPreparationAfterRelease(isPrepared: micCapture.isPrepared, dictationPhase: dictation?.phase) else { return }
        Task { _ = await prepareCapture() }
    }

    static func needsPreparationAfterRelease(isPrepared: Bool, dictationPhase: DictationController.Phase?) -> Bool {
        !isPrepared && (dictationPhase ?? .idle) == .idle
    }

    private func prepareCapture() async -> Bool {
        // Every caller (launch, activation, a selection change, Setup) ends here. A smoke run uses the fake capture.
        guard UISmoke.usesRealMicrophone() else { return false }
        guard MicrophoneAccess.status == .authorized else {
            micCapture.invalidatePreparation()
            return false
        }
        guard !micCapture.preparation.isPreparing, !isTerminating else { return false }
        guard dictation?.phase != .recording, micCapture.holder == nil else { return false }
        do {
            let ready = try await micCapture.prepare()
            Log.capture.info("microphone prepared: \(ready, privacy: .public)")
            return ready
        } catch {
            Log.capture.error("capture not prepared: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    private func setUpCapture(requestPermission: Bool) async {
        if requestPermission { await MicrophoneAccess.requestIfUndetermined() }
        refreshMicrophone()
        let selfTestSeconds = CaptureSelfTest.seconds(in: CommandLine.arguments)

        guard await prepareCapture() else {
            if selfTestSeconds != nil { FnRemap.requestQuit { NSApp.terminate(nil) } }
            return
        }
        if let seconds = selfTestSeconds {
            await CaptureSelfTest.run(capture: micCapture.capture, seconds: seconds)
            FnRemap.requestQuit { NSApp.terminate(nil) }
        }
    }
}
