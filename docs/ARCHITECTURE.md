# Architecture

Mouthtype is a single-user, local macOS 26 menu bar dictation app written in Swift 6.2 (`Package.swift`). Speech recognition and text cleanup run on the Mac. The app's only internet traffic is model downloads, update checks, and an icon request to each website you add to a Style list (only to that site or its subdomains). `mouthtype serve` accepts connections from this Mac only, and a script or MCP client you choose can send transcripts elsewhere. For the security view of the same boundaries, see [SECURITY.md](SECURITY.md).

## Targets

| Target | Kind | What it holds |
| --- | --- | --- |
| `MouthtypeCore` | library | Platform-light logic. Speech engines (`ParakeetEngine`, `WhisperEngine`), the deterministic text pipeline (`Text/`), model cleanup (`MLXCleaner`, `AppleCleaner`), model catalogs and pins, the hotkey gesture state machine (`Gesture/`), and the SQLite store (`Store/`). |
| `MouthtypeMac` | library | Everything that touches macOS. Audio capture, event taps, Accessibility, text insertion, the pill and delivery card, settings windows, automation, and the Sparkle updater. Depends on `MouthtypeCore`, `FnRemapKit` and Sparkle. |
| `Mouthtype` | executable | The app entry point. `main.swift` starts `NSApplication` as an accessory app and hands over to `AppDelegate` from `MouthtypeMac`. |
| `FnRemapKit` | library | Reads and writes the HID `UserKeyMapping` property for the Fn remap. |
| `mouthtype-fn-guard` | executable | A small helper the app launches with its parent pid. When the parent exits, it removes the Fn remap so a crash can't leave the keyboard remapped. |
| `mouthtype-bench` | executable | Developer benchmark for engines and cleaners, built on `MouthtypeCore` and swift-argument-parser. Not shipped in the app. |

Tests live in `Tests/` as `MouthtypeCoreTests`, `FnRemapKitTests`, `MouthtypeMacTests` and `MouthtypeSettingsUITests`. Third-party dependencies are FluidAudio, WhisperKit, mlx-swift-lm, swift-huggingface, swift-transformers, GRDB and Sparkle (pinned `exact: "2.11.0"`).

## Dictation pipeline

`DictationController` (in `MouthtypeMac/Dictation/`) drives one dictation at a time from hotkey events. `DictationPipeline` runs the stages. While a take is processing, Esc or a click on the pill cancels it.

1. **Trigger.** `HotkeyService` watches a `CGEvent` tap (`Input/EventTap.swift`). The tap is created only after Accessibility is granted. Without it, a key combination or function key is held through macOS's hot key registration instead. `Gesture/` in the core decides hold, tap, double-tap lock (hands-free) and cancel.
2. **Capture.** `AudioCapture` runs an AUHAL input unit (`HALInput`) and converts to 16 kHz mono Float32. The unit runs only while recording, unless **Keep Bluetooth mic ready** is on (off by default). Then a Bluetooth input's unit keeps running for 1 or 5 minutes after a take, with nothing read from it between takes (`BluetoothMicReady`, `MicReadyHold`). That hasn't been checked on a real Bluetooth headset. A recording stops at 60 minutes of active recording, or 20 if Whisper is selected or filling in when the take starts, with a warning a minute before, and a partial is flushed to disk every 5 seconds for crash recovery. While it records, Mouthtype can mute or lower the output, and it restores it on the next launch if a crash skipped the restore (`RecordingAudioQuiet`).
3. **Trim and voice check.** `SilenceTrimmer` cuts leading and trailing silence with an energy threshold. A capture with no voiced frames ends as empty without reaching the engine.
4. **ASR.** The engine comes from `EngineCatalog`: Parakeet v3 and v2 (FluidAudio, Core ML) and two Whisper variants (WhisperKit). `ParakeetEngine` also runs Silero VAD through FluidAudio's `VadManager`, and can bias recognition toward saved dictionary words and editor names.
5. **Guard.** `TranscriptGuard` drops words and tags that shouldn't be delivered and marks the take empty when too little voiced audio or no words remain.
6. **Deterministic cleanup.** `TextPipeline` runs fixed stages in order: fillers, slash commands (coding targets only), spoken commands, self-corrections, counted lists, notation, numbers, dictionary, snippets, profanity (Formal only), blend, style, whitespace.
7. **Model cleanup (optional).** `CleanupLevel` is off, basic, Fast (`light`) or Thorough (`medium`). Basic is the deterministic pass alone. Fast and Thorough add a local MLX model through `CleanerHost`: Superwhisper S1-mini for Fast and Gemma 4 E4B for Thorough (`CleanerCatalog`). A guard (`SmartCleanupGuard`) and fallbacks keep the deterministic text when the model pass fails or drifts. `AppleCleaner` and `ClaudeCLICleaner` exist in the catalog for benchmarks; the app's cleanup paths don't select them.
8. **Insertion.** `TextInserter` writes the text to the pasteboard, posts Cmd+V to the target process, then restores the user's clipboard. It snapshots the focused element over Accessibility at start and again before delivery, refuses secure fields, pastes at the focus present at delivery (and skips automatic Return if focus moved since the take started or the starting field was unknown), and verifies the paste by re-reading the field. Text it can't place stays recoverable.
9. **Record.** `TranscriptStore` logs the take, timings, edits and status. A take discarded for a detected secure field keeps no transcript, timings, edits, search entry or audio (`scrubSecureTake`). Other audio is kept per the [retention policy](AUDIO-RETENTION.md). After a crash, recovery lists audio with no history row too and recovers it in the take's own language (`DictationRecovery`).

The Scratchpad (`MouthtypeMac/Scratchpad/`) is the one place a take goes without `TextInserter`: `ScratchpadModel` owns a plain `NSTextView`, and `DictationController` inserts into it only when it had focus at both press and release. The controller makes the inserter's password checks itself before the text reaches the pad, the remembered last take or a card, and tells `TextInserter` not to paste or type any other take while the pad has focus. The pad's text is never written to disk; the take is recorded in History like any other, with the insert method `scratchpad`.

File transcription (`MouthtypeMac/FileTranscription/`) reuses the same speech engine on a decoded file and returns the raw transcript for Copy or Save. See [FILE-TRANSCRIPTION.md](FILE-TRANSCRIPTION.md).

## Models: download and cache

Speech and cleanup models are not bundled. They download on first use and then run offline.

- `ModelPins` pins each speech model (Parakeet v3 and v2, the CTC-110M vocabulary model, Silero VAD, the speaker model, WhisperKit) to a Hugging Face commit. `CleanerCatalog` pins each MLX cleanup model the same way.
- Parakeet and VAD downloads go through FluidAudio into its cache directory, with the pins applied through `ModelRegistry.revisionOverrides`. Whisper and MLX models download through `HubApiWrapper` and `HubDownloader` into the shared Hugging Face hub cache (`HubCache.default`).
- `HubDownloader` serves a complete cached snapshot without touching the network. `ModelCacheAdoption` checks an older FluidAudio cache against the bundled `ModelManifest.json` (generated by `scripts/generate-model-manifest.py`) so a first launch with no network doesn't re-download.
- Progress comes from `ModelDownloadProgress`. Cancelling an MLX cleanup-model download removes its partial snapshot (`HubBridge.discardPartialSnapshot`) and keeps finished blobs shared with other snapshots. A failed download keeps its partial data so it can resume, and Whisper and Parakeet downloads never discard.

## Settings and persistence

- **Preferences** are `UserDefaults` in the `com.codeswhat.mouthtype` domain, wrapped by small types such as `CleanupSettings`, `PasteSettings` and `RecordingModePreference`. `SettingsModel` backs the settings UI.
- **History and stats** are one SQLite database, `~/Library/Application Support/Mouthtype/mouthtype.sqlite`, opened with GRDB (`TranscriptStore`) and migrated on launch. A database written by a newer Mouthtype isn't opened or changed (`TranscriptStoreError.newerSchema`); the app says to update.
- **Audio** is stored as 16 kHz WAV files in `audio/` next to the database (`AudioArchive`), expired by `AudioRetentionPolicy` at launch and about every six hours while idle (`AudioPurgeLoop`).

## Updates

Sparkle 2 (`MouthtypeMac/Updates/`). `Info.plist` sets `SUFeedURL` to `https://mouthtype.app/updates/appcast.xml`, and `UpdateLaunchPolicy` refuses to start the updater unless the feed URL matches and `SUPublicEDKey` decodes to a 32-byte key. Checks and installation wait until the app isn't recording, processing or transcribing (`UpdateActivity`). Installation also waits while the file list has waiting files or unsaved transcripts, or the Scratchpad has text or a take on its way (`UpdateInstallHold`), since both are only in memory. Release and signing steps are in [RELEASING.md](RELEASING.md).

## Automation: URL scheme and CLI

`Info.plist` registers the `mouthtype://` scheme. `AutomationURL` parses a URL and `AutomationRouter` maps it to the same actions the menu and hotkeys use (start, stop, toggle, cancel, copy-last, paste-last, open a page). Verbs that record, copy or insert are refused unless the `automationEnabled` default is on, because any web page can open a `mouthtype://` link. `scripts/mouthtype` uses `open -g mouthtype://...` for URL commands. The `mcp`, `transcribe` and `serve` commands run the executable directly before AppKit launches. MCP and `serve` check the automation switch on every request. The app opens no port. `serve` (`Sources/MouthtypeMac/LocalAPI/`) is the only network listener, bound to 127.0.0.1 while you run it. Details: [AUTOMATION.md](AUTOMATION.md).

## Fn remap

The Fn key is remapped to F19 at the HID layer (`FnRemap`) by default (the `remapFnKey` preference, on unless turned off in Settings > Advanced) so the system Globe action doesn't fire. The original mapping is recorded in `UserDefaults` and restored on exit. `mouthtype-fn-guard` restores it if the app dies without cleaning up.

## Linux client

The Linux client under `tools/` is experimental, source-only and Python, not a build of the Swift targets. It shares no compiled code with them. `tools/linux-desktop` is a session service and CLI (`mouthtype-linux`) for Arch/Omarchy with Hyprland and PipeWire: it records with `pw-record`, runs a resident Parakeet worker (sherpa-onnx on CPU), and uses its own port of the cleanup stages. `verify_cleanup.swift`, `verify_phrases.swift` and `verify_spellings.swift` check that port against the Swift core. `tools/omarchy-plugin` is the bar frontend, and `tools/linux-engine-proof` and `tools/linux-gesture-proof` are headless proofs. Maintained by David Stahl. See [guides/linux.md](guides/linux.md).

## Trust boundaries

| Boundary | Where | What crosses it |
| --- | --- | --- |
| Microphone | `NSMicrophoneUsageDescription` and the `com.apple.security.device.audio-input` entitlement. `AudioCapture` | Audio is captured only while recording and stays on the Mac. With Keep Bluetooth mic ready on, the input stays open for a while after a take and macOS shows the microphone indicator, but no audio is read. |
| System audio | `NSAudioCaptureUsageDescription`. `CoreAudioTapSource` | What the Mac plays is captured only while a meeting records, mixed with the microphone, written to `meetings/audio/` and kept on the Mac. Its transcript and notes are kept in `meetings/text/`. |
| Accessibility | `AccessibilityAccess`, `FocusSnapshot`, `EditorAccessibility` | Needed for the event tap, for posting Cmd+V and for reading the focused field, so insertion can refuse secure fields and skip automatic Return after a focus move. Editor hints are off by default. Optional: without it a take is left on the clipboard. |
| Clipboard and synthetic keys | `TextInserter` | The pasteboard is borrowed to carry the text and restored afterward. Cmd+V is posted to the target app. |
| Network | Model downloads (Hugging Face) and Sparkle (`mouthtype.app`) | Model files in, update feed and archives in. Dictation text and audio aren't sent anywhere by the app's cleanup path, and the app has no telemetry code. The optional local API listens on 127.0.0.1 only, and a script or MCP client you choose can send transcripts elsewhere. Models are commit-pinned but not hash-checked beyond what each library does. The exception is the Whisper tokenizer files, which are pinned and checked against SHA-256 digests (`ModelPins.TokenizerPin`). |
| URL scheme | `AutomationRouter` | Untrusted input from any web page. Off by default for anything that records, copies or inserts. |
| Local files | Application Support directory | Database and recordings are not encrypted. Imported audio is decoded by platform and dependency code. |
| Developer tools | `mouthtype-bench` | The Claude CLI cleaner and judge can send input to that service. They're benchmark-only and must use synthetic data. |
