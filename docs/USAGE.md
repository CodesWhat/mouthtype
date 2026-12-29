# Mouthtype

Local dictation for Apple Silicon Macs running macOS 26 or later. This is the long-form overview. The [guides](guides/index.md) cover each area in shorter pages.

Click a text field, hold <kbd>Fn</kbd> and speak, then release to paste. Double-tap <kbd>Fn</kbd> or press <kbd>Fn</kbd>+<kbd>Space</kbd> for hands-free dictation; tap <kbd>Fn</kbd> to stop. <kbd>Esc</kbd> cancels, with a five-second Undo window.

## Mac release

The latest published release, 0.14.0, supports Apple Silicon Macs on macOS 26 or later. Download the signed, notarized DMG from [mouthtype.app](https://mouthtype.app/download) and follow [the install notes](READ-ME.md). Repository access is not required. [Corresponding release source](https://mouthtype.app/source) is available separately.

> [!NOTE]
> Existing alpha.1–3 users need this download once to get the built-in updater.

For a larger pill in any style but Notch, choose **Pill size → Large** on the Appearance page, or **Small** for a more compact one. Automatic, the default, picks Large on screens at least 2000 pt wide and Standard otherwise. The size is saved. Changes during recording take effect the next time the pill appears.

## Run from source

1. Install Xcode 27.
2. Run `bash scripts/run-app.sh`. The script builds and opens a signed app bundle.
3. Run `swift test` to check the core, macOS integration logic and Fn guardian.

```sh
bash scripts/run-app.sh
swift test
```

A Developer ID identity keeps permission grants stable between builds; without one, builds use ad-hoc signing.

The bundled app also has isolated paste and recovery self-tests, which take desktop focus and should be run only when the desktop is free. Those tests restrict keyboard events to their own process and refuse delivery when another app has focus. Live microphone quality and behavior in individual third-party apps still need their own checks.

## The Mouthtype window

The app includes a native Mouthtype window with Home, Stats, Dictionary, Transforms, Style and Appearance pages, and a Settings modal with General, Microphone, Mac, Health and Advanced pages. Style holds the tone and cleanup rules for each kind of app and website. See [settings](SETTINGS.md).

Mac also has update-check preferences. The menu offers **Check for Updates…**, and an **Update Available…** line appears at the top while one is waiting. Updates are signed. Installing one waits for dictation, recovery and file transcription to finish, and for queued files, unsaved file transcripts and anything in the Scratchpad, while the app stays open. If you confirm quitting, the queue, unsaved transcripts and Scratchpad text are lost and a pending update can install as Mouthtype closes.

## Recording and shortcuts

**Settings → General → Recording behavior** offers **Hold to talk** (the default) or **Press to toggle**. Toggle starts recording with one press and stops with the next; releasing the shortcut keeps recording. This preserves your chosen key or combination.

<kbd>Esc</kbd> cancels, except when <kbd>Esc</kbd> itself is your dictation key; use the pill or menu to cancel then. After you let go, Esc or a click on the pill cancels a take that's still processing, and nothing is pasted.

If the screen locks, the display sleeps or the Mac goes to sleep while you're recording, Mouthtype stops the recording the way a normal stop does. The audio is transcribed, and saved to History unless History is paused, but nothing is pasted or typed, because nobody is there to see it. The text waits on a "Screen locked or asleep" card with a Copy button. Takes still processing when the screen goes away are held the same way, typing stops mid-take and leaves the rest on the Copy card, and a pending automatic send is cancelled. While it records, Mouthtype keeps the display from idle sleep, so a long hands-free take isn't ended by the display's timer; pausing lets it sleep again, and locking or sleeping the Mac yourself still ends the take. When the length limit stops a take, the display is kept awake until its text is ready. A take is held if the screen went away at any point after you released the key, even if it is back by the time the text is ready. Delivery resumes for takes recorded after the screen unlocks and wakes. A held take sends nothing. It keeps a send phrase in its text, History entry and Copy card, even when the screen went away after transcription had started. A take Mouthtype knows was meant for a password field is not kept at all, held or not. If you moved to a password field just before the lock, Mouthtype may not have seen it, and keeps the take like any other.

## Permissions and models

Allow Microphone access when macOS asks. Accessibility is optional: without it, you paste each take with ⌘V. Settings > Health has permission repair links; the menu also has **How to Use Mouthtype**. Fn remapping is enabled by default while Mouthtype runs; it hides the emoji picker and preserves Fn navigation combinations.

The speech model and a small speech detector download on first launch. The detector keeps empty recordings from becoming invented words. Download and loading status are in Settings > Health; an attention item in the menu opens it when preparation fails.

Transcription runs locally. Parakeet v3 covers 25 European languages, and Whisper engines decode in the language you picked or detect it. **Settings → General → Language** chooses between Auto-detect and a fixed language. English gets every cleanup rule and other languages get a smaller set, see [languages](LANGUAGES.md). Smart cleanup is a separate optional model download, with basic cleanup available without it.

When your languages need both speech models (Parakeet and Whisper Turbo), the one you aren't using is released from memory after 10 minutes without a take. Switching back, or dictating a take recorded on it, loads it again from disk, which takes a few seconds.

## Cleanup models

| Level | Model | Download |
| --- | --- | --- |
| Fast | S1-mini by Superwhisper, run locally | Roughly 1.4 GB |
| Thorough | Gemma 4 E4B | Roughly 5.2 GB |

The default level is Fast; dictations use Basic until its model finishes downloading. Both handle fillers, corrections and spoken technical notation while preserving wording. Neither mode authorizes paraphrasing or a more formal voice.

- Cleanup can read up to 300 UTF-16 units before the cursor and 40 after it when available, excluding secure fields. This supports boundary formatting and limited spelling hints; it does not read previous chat messages as conversation history.
- Fast cleanup receives the current take, and Thorough receives extracted spelling hints.
- Invalid output or a missed deadline delivers the basic cleanup instead.
- Known project spellings can be joined in clear software contexts, while ordinary phrases such as a boat in dry dock are preserved.
- In model-backed cleanup, dictionary entries that only join words are context hints; Basic retains literal dictionary replacements.
- Ambiguous names still have gaps, especially with Fast cleanup.
- Neither model is downloaded until requested. Switching models loads the selected cached model and unloads the inactive one after pending work finishes. A loaded cleanup model unloads after 10 minutes without use and reloads when you next start a take. A take that finishes while the model is still reloading waits up to about 2 seconds for it, so the first take after a break usually gets full cleanup instead of Basic.

## Dictionary and Transforms

Both have their own guides: [Dictionary](guides/dictionary.md) and [Transforms](guides/transforms.md).

Open **Dictionary** in the Mouthtype window sidebar to add, edit or delete words with New word. “Heard as” holds the forms Mouthtype gets wrong, as chips; “Written” is the spelling you want.

- Leaving Heard as empty fixes capitalization only.
- Rules match whole words and phrases regardless of capitalization, so use a specific phrase for ambiguous common words. An exact “geoff → Jeff” rule leaves “Geoffrey” alone through model cleanup too.
- The editor uses the existing local dictionary and learned corrections. It rejects blank or duplicate rules, preserves other entries, and keeps your draft if the file changes outside the editor.
- **Edit dictionary file…** under Settings > Advanced > Files and automation still opens the file for manual repair.
- Cleanup Off leaves words unchanged.

Open **Transforms** in the Mouthtype window sidebar to save a spoken phrase and the exact text to insert. Each row shows the phrase, what gets typed on up to two lines, and a tag: Text, the line count (such as 3 lines), Clipboard or Date.

- **New phrase** and each row open a sheet with **When you say** and **Type instead**, plus **+ Date** and **+ Clipboard** buttons that add `{date}` and `{clipboard}`. <kbd>Command</kbd>+<kbd>Return</kbd> saves and <kbd>Esc</kbd> cancels.
- The **On selected text** tab lists the menu bar transforms and whether the Thorough model they need is ready.
- The **Your transforms** tab saves your own instructions for Transform Selection. **On selected text** has the optional **Edit by voice shortcut**. **Edit Selection by Voice** in the menu bar takes one spoken instruction for the selected text and shows the result to accept or cancel. It needs the Thorough model. See the [Transforms guide](guides/transforms.md#edit-selection-by-voice).
- To revise your last take, leave the cursor at its end and choose **Edit Last Take by Voice**. To start from an empty field, choose **Draft by Voice**. Both menu commands show a preview. Only **Accept** changes the field.
- For example, set “my work email” to your email address, then say it alone or inside a sentence. Matching ignores capitalization, uses whole phrases, and picks the longest match.
- The library starts empty and is stored locally in `~/Library/Application Support/Mouthtype/phrases.json`.
- Add, edit, or delete phrases in the sheet; save or cancel a draft before changing selection. Duplicate triggers are rejected.
- A malformed file keeps the last good library in use and must be repaired before editing.

Replacements expand after cleanup, so their spelling, capitalization, spaces, and line breaks survive Basic, Fast, Thorough, and every tone. A model that changes the spoken triggers falls back to Basic text.

- `{date}` inserts the current long date in your locale.
- `{clipboard}` inserts the clipboard text captured for that dictation, or nothing if no text is available.
- Inserted text is never expanded again.
- Punctuation outside the spoken trigger stays outside the replacement.
- Cleanup Off also turns phrase expansion off.

## Send after inserting

Choose **Send shortcut** in **Settings > Advanced** to use Return (the default), Command–Return or Control–Return. The same shortcut applies to all listed apps and to voice sends.

To send a message as soon as you stop talking, open **Settings > Advanced > Send after inserting** and add the app. After a normal dictation pastes there, Mouthtype uses the send shortcut once. It does that when it can confirm the text landed in a text field, and not if you typed or clicked after the paste, started another recording, or the take was recovered. Terminals (Terminal, iTerm2, Ghostty, WezTerm, Warp, kitty, Alacritty, Hyper and Orca) can't confirm a paste. In a terminal, Mouthtype can send after something reads the clipboard following the paste. It can't tell who read it or whether the text landed, so a clipboard manager can trigger the send early. In any app, sending is skipped if Mouthtype detects a password field or Secure Input is on, after a recovered take, or if you typed or clicked after the paste. Other apps send only when Mouthtype can confirm the text landed; this hasn't been tried in live apps yet. Mouthtype turns on Electron apps' accessibility for listed apps when a recording starts, so it can confirm the paste. The list starts empty, so nothing is sent until you add an app.

## Match keyboard language

If you switch keyboards to write in different languages, turn on the **Match keyboard** switch in **Settings > General**. It's off by default. At the start of each take Mouthtype reads the keyboard layout you're using and, if its main language is one Mouthtype transcribes, dictates that take in it. If it isn't, or that language's speech model isn't loaded yet, the take uses your **Language** setting as usual. Your saved Language setting is never changed, and the next take reads the keyboard again.

## Type instead of paste

Some apps ignore a paste, like some Chromium and Electron apps. Open **Settings > Advanced > Type instead of paste** and add the app. From then on Mouthtype types your dictation into it as key presses, about 20 characters at a time. Each line break is typed as Shift+Return, so a chat box starts a new line instead of sending. It never uses the clipboard for these apps, so your clipboard stays as it was. The list starts empty, so every app pastes until you add one.

Typing runs the same checks as a paste: never in a password field it can spot or while Secure Input is on without a confirmed text field, and not if focus belongs to another app. It checks again before each burst. If focus moves, Mouthtype can't confirm which field has focus, a password field takes focus, you type or click, you cancel or quit, or it takes longer than 30 seconds, Mouthtype stops and puts exactly what's left on the Copy card. If Mouthtype can't watch for your typing at all, it types nothing and the whole take goes to the Copy card. Mouthtype can't read back typed text to confirm it landed, so Send after inserting and the spoken send phrase don't use the send shortcut after a typed take. Typed text is sent with a placeholder key code, so remote desktop and VM clients that forward physical key codes can type the wrong characters and may need paste instead. Typed delivery hasn't been tried in live apps yet.

## Paste with formatting

Normally every paste is plain text, so a phrase or cleanup instruction that writes `**bold**` or a list lands with the symbols showing. Open **Settings > Advanced > Paste with formatting** and add the app, like Mail, Notes or Slack. When the text has Markdown Mouthtype reads, a paste into that app carries it as formatted text, with a plain copy without the symbols for fields that only take plain text. The list starts empty.

It reads bold, italic, inline code, web and mail links, headings, bulleted and numbered lists with one nested level, and line breaks. Everything else stays as you said it. Markdown you typed into a phrase works too, so a phrase can paste a formatted signature or checklist.

In apps that take rich text, the paste uses the font and size of the text by the cursor when the field reports them. An empty field usually doesn't, and an empty line after large text (over 18 points) gets Helvetica 12. Text color isn't copied.

It's careful, because dictated text is full of symbols. `2 * 3 * 4`, `snake_case_name`, `*.swift`, `#1` and file paths stay as they are. A list needs at least two lines, so one line starting with "- " or "1. " isn't one.

History, Copy, Copy Last Take, the Copy card and Stats keep your original text. Paste Last Take follows the app you're pasting into. Terminals and split pastes stay plain, and an app on the Type instead of paste list gets typed text. See [known limits](KNOWN-LIMITS.md#paste-with-formatting). It hasn't been tried in live apps yet.

## Say a phrase at the end to send

To send without touching the keyboard, turn on **Settings > Advanced > Say a phrase at the end to send**. It's off by default. End a take with "send it" or "send message" and Mouthtype cuts the phrase off, pastes the rest and uses the send shortcut, in any app, listed or not. You can change the phrases in the same place. A phrase can hold only letters, numbers and spaces; one with anything else, like "C++", is ignored. Mouthtype looks for the phrase in what the speech engine heard, so a snippet or a spoken command can't produce one. A phrase that overlaps the heard side of a saved spelling is ignored too. The phrase only counts as the last words of the take, in any case and with or without punctuation after it, so "send it to Dana" is pasted as spoken. If you say only the phrase, nothing is pasted or sent. It sends under the same rules as Send after inserting: only after Mouthtype can confirm the text landed (in a terminal, only that something read the clipboard after the paste), not when it detects a password field or Secure Input is on, and not after a recovered take. An Electron app that isn't on the Send after inserting list isn't prepared when recording starts, so its first send can be skipped because the paste couldn't be confirmed.

## Pasting into terminals

For a terminal that loses text from large pastes, open **Settings > Advanced > Delivery** and enable split long pastes for that app.

1. Turn on split long pastes for the terminal app. This is off by default and saved separately for Terminal, iTerm2, Ghostty, kitty and WezTerm.
2. It applies to all windows of the selected terminal app, including CLI editors such as Claude Code and Codex CLI; it does not detect the program running inside a terminal.
3. Each part waits for a clipboard read and a settling delay before the next part.
4. Typing, focus changes, a new clipboard copy, cancellation, an unread part, or the eight-second overall limit stop the paste.
5. The original clipboard is restored unless you copied something else.
6. An interrupted paste offers the full transcript with Copy and warns that some text may already be there. Check the field before pasting the full copy, to avoid duplicates.

> [!NOTE]
> Split pastes preserve the text exactly and add no Return between parts. If the app is on the Send after inserting list, one send shortcut can follow the whole paste. Mouthtype confirms it first except in terminals, where it sends after the clipboard is read, without knowing that the terminal read it. A clipboard manager can trigger the send too early. A read permits advancing the clipboard; it does not prove insertion.

Per-app cleanup styles are available on the **Style** page. Your own rules start empty. Built-in app and website lists carry their own tones, and everything else uses the default tone.

Mouthtype also waits for the preceding ordinary paste’s clipboard read before replacing its text. A missing read leaves the next take recoverable instead of overwriting the unread clipboard. A newer user copy remains untouched. Normal Quit first preserves active and queued capture audio, then settles the clipboard change Mouthtype still owns. If preservation fails, the app stays open for a Quit retry. Shutdown blocks late transcription delivery. These checks do not prove that the destination inserted the text; inspect the field before retrying.

For a readable field, clipboard restoration also waits for the transcript to appear, up to a 1.2-second field hold. Supported rich and multi-item clipboard data is restored. If the previous clipboard contains only a file promise that can't be restored, the transcript stays on the clipboard and the delivery card says so. Missed verification checks leave the result unknown rather than reporting a paste failure. When field text can't be read, a change needs a collapsed selection to confirm delivery and arm Return.

## Choose cleanup strength and writing style

Open the **Cleanup** tab on the **Style** page to choose the cleanup path: Off keeps the recognized text, Basic applies local formatting rules, Fast adds S1-mini and Thorough uses Gemma. Both model modes preserve wording; they differ in speed and model capability, independently of Tone. Existing saved Light settings become Fast, and Medium becomes Thorough; Off, Basic and tone settings stay as saved.

**Tone** is a separate writing-style choice.

| Tone | What it does |
| --- | --- |
| Formal | Keeps sentence capitalization and punctuation, and removes or softens swearing at Basic, Fast and Thorough (Off bypasses cleanup). |
| Casual | Keeps sentence capitalization and drops the final period. |
| Very Casual | Also relaxes sentence capitalization while protecting names and technical spellings. |
| Excited | Ends a short message with an exclamation mark. English only. |

> [!NOTE]
> Formal drops exclamations, emphasis and dismissals like "fuck off", and swear nouns and verbs become a plain word ("asshole" becomes "jerk", "fucking around" becomes "messing around").

Questions still keep their question marks. Tone doesn't otherwise rewrite your sentences.

To change the tone for one take, turn on **Switch tone by voice** on the Cleanup tab. It is off by default. Then start a take with "formal mode", "casual mode" or "very casual mode", and pause after it (the comma or period in the text comes from the pause), and that take is cleaned in that tone instead of the app's. The phrase is cut from the text and History keeps the text without it. Only the start of a take counts, so "Casual Friday is fun" and "I'm in formal mode now" are left alone, and a take that is only the phrase delivers nothing. With cleanup Off the phrase is still cut but no tone applies. Your saved tones don't change.

To start a take in a tone from the keyboard, pick a shortcut for Formal, Casual or Very casual under **Tone by voice** on the Cleanup tab. They are off by default. One press starts a take in that tone and the next press of any of them, or of the dictation toggle, ends it. Hold mode isn't supported for these. If you also say a tone phrase, the phrase wins. Your saved tones don't change.

## Microphone, live words and files

**Settings → Microphone** follows System Default or remembers a named input for Mouthtype. A missing chosen microphone is reported instead of silently using another input. The choice applies to the next take and does not change the Mac’s system input.

**Quiet other audio** is on by default from 0.4.0 (it stays off if you turned it off before). Quiet other audio mutes the current output while you record, or lowers it to 20% if you choose Lower, then restores what Mouthtype still owns. If a crash skips that, the next launch restores it.

**Live words** is optional and off by default. It shows provisional text above the pill. Preview text can change; the completed take is still transcribed and inserted once. See [Settings](SETTINGS.md) for hardware and execution limits.

Choose **Transcribe File…** from the menu, which opens the **Transcribe File** window, to import WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus, MP4, M4V or MOV files (choose them or drop them on the window) up to 2 hours and 4 GB each. Several files are transcribed one at a time. The full raw results are selectable, with explicit Copy, Save and Save all (Text, SRT or WebVTT). Save all skips transcripts with no word timings when saving SRT or WebVTT. It preserves the originals and does not paste, run cleanup or change dictation statistics. Transcripts are only kept while Mouthtype is running, so quitting or **Clear finished** asks before dropping one you haven't copied or saved. Quitting also asks while files are waiting or still being transcribed. See [file transcription](FILE-TRANSCRIPTION.md).

## Scratchpad

Choose **Scratchpad** from the menu to dictate or type into a window of Mouthtype's own. This text isn't saved. Dictated takes go to History, and to your script if you've set one.

A take goes into the Scratchpad only when its editor has focus both when you press the key and when you release it. It is added at the end, whatever is selected. If you press in the Scratchpad and release somewhere else, or clear or close it while a take is still processing, the text waits on a card with a Copy button and isn't pasted anywhere. If you press somewhere else and release in the Scratchpad, the take is delivered as usual, but it is never pasted or typed into Mouthtype: it waits on the card instead. A take for a password field keeps nothing, here as anywhere. A spoken send phrase said into the Scratchpad stays in the text and sends nothing.

**Copy all** copies the whole text. **Clear** empties it without asking, and <kbd>Command</kbd>+<kbd>Z</kbd> brings it back. Closing the window keeps the text until Mouthtype quits. Quitting asks first while there's text in it or a take on its way, and an update waits for both.

## Experimental Linux source

The source includes a daemon/CLI targeting Linux x86_64, Arch/Omarchy, Hyprland and PipeWire. Its explicit speech-preparation helper verifies pinned model files and creates a dedicated runtime environment. It defaults to recovery-only delivery, with no clipboard or key changes, until the Omarchy plugin's first-open card lets you choose to paste. There is no supported desktop release. The full flow has run on one Arch/Omarchy desk; HiDPI, multi-monitor and other distros are untried.

- Follow [the Linux setup and testing guide](../tools/linux-desktop/README.md).
- The [Omarchy plugin](../tools/omarchy-plugin/README.md) adds a bar menu, a floating pill and dictation shortcut choice (toggle or hold), and its installer enables a login service unless you pass `--no-autostart`.
- The client supports optional saved spellings, phrase replacements and cleanup. Basic cleanup is on by default, and raw results are preserved for recovery.
- Basic is deterministic. Fast (S1-mini) and Thorough (Qwen3 4B) run local llama.cpp models on the CPU after an explicit prepare step, and the Basic text is kept when a model is too slow or changes the meaning.
- The `paste` delivery mode puts the text on the clipboard, sends Ctrl+V (Ctrl+Shift+V in terminals) and restores the earlier text clipboard; multiline text is refused for terminals.
- Automatic typing refuses multiline/control-bearing results rather than sending Return or Tab.
- `mouthtype-linux import` or the plugin menu transcribes one WAV, AIFF or M4A file of up to 10 minutes and 512 MB with the distro `ffmpeg`, and returns the raw result without cleanup.
- There is a local Arch test-package builder.
- Linux has no live word previews, secure-field detection or insertion verification.

The ordered install checklist is at [mouthtype.app/linux/agent-install.md](../website/public/linux/agent-install.md).

## Recovery and sound

A single recording stops after 60 minutes of active recording, or 20 if Whisper is selected (a language setting that includes a [Whisper Turbo language](LANGUAGES.md)) or filling in for a model that isn't loaded when the take starts. A "One minute left" card appears a minute before. After an hour-long recording, transcribing takes about 10 to 15 seconds on an M4 Pro. If the field doesn't change after a paste, Mouthtype shows "Paste didn't land" with the transcript to copy. "Nothing to paste into" also keeps the text for copying. A take that started or ended in a password field Mouthtype spotted, and never went into a field, keeps nothing. One that did go into a field keeps its text in History, but no recording of it is saved. For other password field cases, see [secure fields](guides/privacy-and-data.md#secure-fields). If the microphone disconnects mid-recording, you can Insert or Discard what was captured. That audio isn't always saved for later, for example with History paused. If a take you held for a second or more picked up no sound or no speech, a "Microphone heard nothing" or "No speech heard" card names the microphone that was recording and has a **Sound settings** button. It shows at most once every 30 seconds, and a quick tap never triggers it. When you correct a dictated word, Mouthtype can offer "Remember this spelling?"; **Learn from my corrections** in Settings > Advanced turns that off.

If delivery fails, check the card for a Copy button. **Paste Last Take** and **Copy Last Take** restore the latest saved take after restart. <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>V</kbd> and <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>C</kbd> are their global shortcuts, shown beside them in the menu, unless your dictation shortcut uses the same combination, in which case the menu shows none. **Recent Takes** lists earlier ones.

A recording interrupted by a crash can be recovered on the next launch. **Saved Recordings** makes older interrupted or failed recordings available to recover without pasting into the wrong app. Audio that has no history entry is listed there too. A take with a history entry is recovered in the language it was recorded in; audio without one uses your current language setting. Failed recovery keeps a Recover action so it can be retried, and Recover and Discard stay done. Recovery pauses new recordings until it finishes.

Click is the default sound set: a bright key-down thunk to start, a duller key-up thunk to stop, and matching lock and error cues. **Settings > General > Recording sounds** turns cues on or off.

## Data

History, settings, dictionary and audio are stored on this Mac. The default store is `~/Library/Application Support/Mouthtype/mouthtype.sqlite`; recordings are in its sibling `audio` directory. Text history is retained forever unless you set **Keep text for** in Settings → Advanced.

**Settings > Advanced > History and storage** offers 1, 7, 14, 30 or 90 days, or No age limit, and a 2 GB or 10 GB size limit. Defaults stay 90 days and 2 GB. Mouthtype prunes completed recordings past your age or size limit at launch and about every six hours while idle. Recovery audio (failed or interrupted takes and crash partials) is kept for 30 days, then the same limit applies to it. Text and timings stay. See [saved audio](AUDIO-RETENTION.md). Model downloads require network access.

## Move your settings to another Mac

Open **Settings > Advanced > Files and automation** and choose **Export…**. On the other Mac, choose **Import…**, check the list and click **Import**. The file carries your settings, dictionary and phrases, never your history or audio. [What's in the file](SETTINGS.md#settings-file).

## Website

The Vercel-ready product site lives in [website/](../website/README.md), with its own static build and browser checks. It builds independently of the native app.
