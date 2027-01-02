# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

[`packaging/ReleaseNotes.txt`](packaging/ReleaseNotes.txt) is the cumulative text shown inside the app. This file is the per-release history. Mouthtype supports Apple Silicon Macs on macOS 26 or later. The Linux client is experimental source only and isn't a supported release.

## [Unreleased]

## [0.15.0] - 2027-01-01

### Added

- On Mac, narrow Home's history to today, a week, a month or dates you pick, and type an English question to find the takes with its words.
- iCloud sync on Mac, off by default, in builds with iCloud set up. It keeps your spellings, phrases, transforms, Style rules and many settings the same on your Macs through your private iCloud. History, audio, stats and trophies don't sync.
- On Mac, record a call or meeting from the menu and get a transcript that says who is talking. It records your microphone and what the Mac plays, asks before every recording, shows a panel while it records and keeps the file on your Mac. Make notes on the transcript writes a summary and action items with the Thorough model, on your Mac. The transcript and notes are saved, and the Meetings menu opens earlier ones. Delete meeting removes one, and Clear history removes them all.
- Name the speakers in a file transcript on Mac. The names show in the transcript, in Copy and in the Text, SRT and WebVTT saves. Mouthtype now asks before running a file again over an unsaved transcript. Names given to a meeting's speakers are saved with the meeting.

### Changed

- On Mac, Settings is shorter. The Advanced page is always there, and one Show trophies switch replaces two. The typing speed test, Lowercase sentence starts and Drop the final period are gone. What you'd already chosen or measured still applies.
- On Mac, you can undo deleting a spelling, phrase or custom transform for eight seconds. Mouthtype still asks before discarding unsaved edits.
- Home keeps Copy visible and puts other take actions in a three-dot menu. Style and custom transforms also have row menus.
- The Home shortcut looks like a key. Setup’s progress line ends at the current step. Stats groups have consistent spacing, Stats sections sit on light backgrounds of matching height, and import windows put the filename below the title.
- Buttons use sentence case inside windows. The Glass countdown is easier to see on light backgrounds. Hi-Fi marks errors in red above the display, and failed edits are easier to distinguish from prompts to select text.

- Soft speech on Mac is typed more often, including after a click or a knock. A TV or another person about as loud as soft speech can be typed too. Very soft speech is still left out. A take too soft to pass the old check never sends by itself, unless a few loud clicks come before it.
- The website and docs footers now say what their PostHog analytics records and how daily visitors are counted.
- `mouthtype open` takes the names the app uses: `dictionary`, `transforms`, `style` and `health`. The old names still work.
- `mouthtype --help` says which commands need automation on and how to turn it on.
- The website has its own page-not-found page, and the docs one links to the docs home and search.
- On Mac, saved spoken phrases are now called phrases (New phrase, Edit phrase, Delete phrase, Reload phrases) and New transform makes an AI one. Transcribe Audio File is now Transcribe File, and clicking the "Automation is off" notice opens the automation guide.

### Fixed

- If Delete from iCloud fails, turning sync back on no longer replaces a local edit with the old iCloud copy.
- Clear finished leaves meetings on the list while Mouthtype is making notes.
- Opening the Meetings menu takes less work with a large archive. Home checks saved recordings for expired text in batches.

- Dropping a changed meeting recording into Transcribe File now asks before replacing speaker names, including ones you’re still typing.
- Pausing history during a meeting recording, transcription or notes now keeps that result out of saved history even if you resume before it finishes. Mouthtype recovers interrupted recordings without automatically saving their transcripts.
- On Mac, a knock or other short loud sound no longer makes Mouthtype drop the quiet words around it.
- On Mac, a damaged vocabulary file in the Parakeet speech model could stop dictation until you deleted the model. Mouthtype now downloads that file again by itself.
- On Mac, new trophies keep their New tag until you scroll to them in Stats.
- On Mac, a take Mouthtype ties to a password field no longer has its audio or words written to disk while it's being processed. One that still goes into a field keeps its text in History, now with no recording to play or transcribe again. If the field is only spotted when you let go, the recording's in-progress copy is on disk until then. What a crash leaves of any password take is now cleared as soon as History opens, even if the speech model won't load.
- On Mac, while you hold the mouse button to dictate, pressing Fn, your shortcut or Shift no longer ends the take or throws it away.
- On Mac, a mouse button press now stops a hands-free take while you're still holding Fn or your shortcut.
- On Mac, with Caps Lock as your shortcut, double-tapping the mouse button now starts hands-free recording.
- On Mac without Accessibility, Escape on its own now cancels a take when your shortcut is Escape with Command, Option or Control.
- On Mac, spoken send phrases you've typed are saved when you leave the page or turn spoken send off.
- On Mac, importing a settings file that shows your trophies no longer marks them all as seen.
- On Mac, if your word list is busy when you undo a spelling suggestion, you get the full time to try again.
- On Mac, a learned correction that couldn't be saved because your word list was busy can be offered again without an hour's wait.
- On Mac, an app that comes under two IDs, such as Microsoft Teams, can't end up in two Style contexts when you add it to one.
- On Mac, Style instructions you're still typing stay when the saved ones change somewhere else.
- On Mac, a speech model that failed to load once could be deleted, so dictation stopped working until you were online.
- On Mac, the words of a failed take could still be copied from Home after they expired, if the window stayed open.
- On Mac, the recording clock no longer crowds the buttons or the level meter at ten minutes, and the Hi-Fi padlock stays up while a locked take keeps recording.
- On Mac, long messages on the recording bar stay readable to the end with Reduce Motion on, and a long error no longer bends the light Matrix screen.
- The website's speed test no longer runs your typed words off the card, and an old error clears when you start again.
- `mouthtype transcribe` now names the file it can't open and says whether it's missing or you lack permission.
- The history and storage note on Mac said new limits applied at the next launch. They also apply about every six hours, and the note now says so.
- A failed dictionary export on Mac showed a success checkmark. It now shows an error.
- Setup and the microphone test on Mac now say what's wrong with the microphone and what to do, instead of a raw system error.
- The microphone settings on Mac said a device change during a take cancels it. Recording stops there, what was recorded is kept, and you're asked whether to insert it.
- AI transforms on Mac now tell you to choose and download the Thorough model. The old message could send you to the wrong download.
- On Mac, the confirm button for deleting a take on Home now has the same spoken name as its label, so Voice Control can press it.
- Serious problems and errors on Mac are now one readable red, and faint labels, bars and buttons are easier to see and read.
- On Mac, failed stats can be tried again, a search on Home that finds nothing can be cleared, and a mistyped website address no longer locks the Style page.
- On Mac, several windows no longer clip, crowd or repeat themselves, including Setup, Transform Selection and Transcribe Audio File.

## [0.14.0] - 2026-12-28

### Added

- Dictate in Arabic, Catalan, Mandarin Chinese (Simplified text), Hebrew, Indonesian, Korean, Malay, Norwegian Bokmål, Turkish and Vietnamese on Mac, all in Beta through Whisper Turbo. They get Basic cleanup, and nobody fluent has checked them yet.
- Run your own script when a recording starts, stops and finishes on Mac. Choose it under Settings > Advanced > Files and automation. It gets the event as JSON, and your words only if you turn **Include the text** on. Once Mouthtype spots a password field, or can't read a field well enough to check, later events leave out your words and the app name. An earlier event may already have named the app, and some password prompts look like ordinary text.
- Import past dictations on Mac from a VoiceInk CSV, a FluidVoice backup or a TypeWhisper export, under Settings > Advanced > History and storage. You see a preview first and can remove imported history later. Audio isn't imported and imported takes don't count in Stats.
- Import word lists from more apps on Mac. Dictionary > More… now reads FluidVoice and TypeWhisper dictionary exports, Aqua Voice files and plain word lists, with the same preview before anything is saved.
- Paste Markdown as formatted text on Mac. Add an app under Settings > Advanced > Paste with formatting and bold, italic, code, links, headings and lists in your text paste as formatting there, in the font and size of the text by the cursor when the field reports them. It's off by default, and terminals stay plain.
- Export your settings, dictionary and phrases to a file and import them on another Mac, under Settings > Advanced > Files and automation. Import shows what will change first, only adds spellings and phrases, and leaves history, audio, retention, automation and microphone choices alone.
- Run `mouthtype mcp` to connect a trusted local MCP client over stdio. The `mouthtype` script comes with the source, not the app. The server requires the automation switch and exposes history search, the latest take saved in History (even if it didn't paste), adding a saved spelling and file transcription. It answers `ping` during a long file transcription, `notifications/cancelled` cancels it, and a client that asks for MCP progress notifications gets one every 10 seconds until the reply.
- Run `mouthtype transcribe recording.wav` to write text to standard output, or SRT, WebVTT or JSON with `--format`. Add `--speakers` for speaker labels.
- Run `mouthtype serve` to transcribe files through a local, OpenAI-compatible API on this Mac. It listens on 127.0.0.1 only, needs the automation switch and a key, and stops with Ctrl-C.
- Choose or drop several files in Transcribe Audio File on Mac and they're transcribed one at a time, in order. You can add more while it runs, pause, cancel and resume, retry a failed file, and use **Save All…** to write finished transcripts into one folder without overwriting anything. Subtitle formats skip transcripts with no word timings.
- On Mac, keep text and finished recordings for 1 or 7 days independently. On Home, choose **Manage takes > Select takes** to delete several transcripts and their recordings together.
- Choose Return, Command–Return or Control–Return for automatic and voice sends in Advanced. Return stays the default.
- On Mac, right-click a take with saved audio and choose **Run again…** to try different settings. You can copy either version without changing your defaults.
- Setup offers an optional test take before optional model downloads. You can skip it. If the take has enough speech to measure and you spoke at least 10% faster than you type (or than an average typing speed), Setup compares the two. The test stays on your Mac, nothing is pasted or saved, and it doesn't count toward Stats.
- Pause and resume a Mac take with Control+Command+P or the round button beside the recording pill. The keys don't pause if your dictation shortcut uses them. Speech during the pause stays out of the transcript, and the recording time limit pauses too.
- Turn on **Keep Bluetooth mic ready** under Settings > Microphone to leave a Bluetooth microphone running for 1 or 5 minutes after a take, so the next take starts sooner. It's off by default. macOS keeps showing the microphone indicator during that time and headphone sound quality can drop. It hasn't been checked on a real Bluetooth headset yet.
- Translate a take as you dictate on Mac. Pick a language and a shortcut under Style > Cleanup. Translation runs on your Mac and needs a language download from Apple. If it fails, nothing is pasted and your words are on a Copy card. For new translated takes, Stats uses the word count after cleanup and before translation to work out speaking speed and time saved. Earlier takes keep their counts. Translated takes aren't used for spelling suggestions. Translation quality wasn't measured.
- Choose **Edit Last Take by Voice** or **Draft by Voice** from the Mac menu bar. Both need Accessibility and the Thorough cleanup model, and a draft starts in an empty field. Review the result and click **Accept** to write it into the original field.

### Changed

- Mac dictation now works without Accessibility access. A take started without it is now normally left on the clipboard with a note to press ⌘V, instead of disappearing. Mouthtype can't identify password fields in this mode. The shortcut works without it when it's a key with ⌘, ⌥ or ⌃, or a function key alone. The mouse button and Space to lock stay off until you allow access. The menu also has **Start Dictation**, and Setup has **Continue without it** on the Accessibility step. After that the menu bar icon, menu, Health, Home and cards no longer treat the missing access as a fault while your shortcut works.
- Trophies on the Stats page level up: bronze, silver, gold, then full color. There are 18, one tile each, showing the highest level, its day and how far the next one is, the toast names the level, and every trophy has new pixel art. What you've already earned stays, and new levels you already meet are filled in without a toast.
- The Mac installer window has a new background: the lips and **Drag Mouthtype to Applications** on lime, above an arrow from the app to Applications.
- Settings on Mac is redrawn with a search field that finds the settings in that window by name or description and takes you to the row. <kbd>Escape</kbd> clears a search, then closes Settings. Advanced’s Storage and History sections are now one, **History and storage**, and Files & keys is **Files and automation**.
- Setup on Mac is redrawn at the size of the main window, with Back and controls for each step, a live microphone check and a shortcut check that starts no dictation.
- The Mouthtype window on Mac opens bigger, 1350 by 850 or as much as your screen holds, with the page in its own panel and a sidebar you can hide with its button, ⌃⌘S or the View menu.
- Home and Stats on Mac are redrawn: Home shows your shortcut, your takes in one list and your numbers beside it, with Select takes and Export under **Manage takes**, and Play and Recover appearing when you point at or Tab to a take. The notice for a problem that stops dictation or saving history is red, with a warning triangle. The transcript stays put during playback. Right-click a take to copy the text before cleanup or delete the take.
- Dictionary and Transforms on Mac are redrawn and titled by name: one list each with edit and delete on the row, search behind a magnifier, and Transforms split into three tabs.
- Style and Appearance on Mac are redrawn and titled by name: tone and cleanup cards, app rows whose instructions and remove buttons appear when you point at or Tab to them, and style thumbnails drawn by the live pill.
- Unsaved cleanup instructions on Mac are kept when you switch tabs, rows or pages. Closing the window, quitting or removing the row asks before dropping them.
- Very casual on Mac now lowercases everyday message openers at the start of a sentence, such as "Quick", "Congratulations", "Reminder" and "Cheers", not just the most common words. It lowercases a sentence's first word only when that word is on a fixed list of common words and openers, or also appears in lowercase in the same take, so a name that is also one of those words is lowercased too. Words from your saved spellings and phrases keep their capitals.
- The recording pill and its cards are bigger on Mac. Standard is now 1.5 times its old size, and the old size is a new **Small** choice under Appearance > Pill size. If you'd picked Standard, you get the bigger one. Outside Hi-Fi, the pills and cards also have a new look: a paused take says "Paused" in place of the meter, errors carry a warning triangle, card text and buttons line up on the left, a ring around the close button shows how long a card has left, and the pill no longer repeats what a card says. The Notch style keeps its height, with a larger timer, meter and buttons.
- The Hi-Fi pill and cards on Mac are redrawn, with their own pixel art at each size, mixed-case card text and "Paused" spelled out.
- A single dictation on Mac can now run for 60 minutes of active recording (was 20). The limit stays 20 if Whisper is selected, as for Japanese, Hindi and Tamil, or filling in when the take starts. The "One minute left" card appears a minute before either limit. Mouthtype now stops idle display sleep while you're actively recording, so the display's timer can't end a hands-free take. A pause lets the display sleep. The recording clock on the pill now counts past 9:59, up to 59:59.
- Transcribe longer files on Mac, up to 2 hours and 4 GB (was 10 minutes and 512 MB). You can now pick Ogg Opus audio and MP4, M4V or MOV video as well, and a video with no sound says so.
- Mouthtype on Mac asks before **Clear Finished** or quitting would lose a file transcript you haven't copied or saved, and quitting also asks about files still being transcribed or waiting. A pending update waits for queued files and unsaved transcripts while the app stays open. If you confirm quitting, they're lost and the update can install as Mouthtype closes.
- **Quiet other audio** is now a menu with Off, Lower and Mute. Lower turns the current output down to 20% of its volume while you record, then puts it back. If you had the option on, it stays on Mute. Lower hasn't been checked on Bluetooth or USB outputs.
- The Classic and Hi-Fi controls on the desktop website have larger labels and click targets.
- Linux preview testers can report installation issues and include their desktop and microphone in the bug form. Added Fedora package checks and a virtual microphone test for GNOME and KDE.
- Updated FluidAudio to 0.18.8, WhisperKit to 1.2.0 and Sparkle to 2.11.0. On macOS 27, Whisper Turbo uses the CPU and GPU for its encoder on M1 through M3 Macs to avoid a Neural Engine loading failure.

### Fixed

- Whisper Turbo on Mac now drops many of the lines it makes up over silent parts of a recording, such as "thanks for watching" after the speech in a transcribed file. Background noise can still cause some.
- Auto-detect on Mac is better at recognizing Estonian, Latvian, Lithuanian, Slovenian and Maltese in longer takes, which could get English cleanup before. It can still guess wrong.
- A sentence that mixes English words into Japanese, Korean, Chinese, Hindi, Tamil, Arabic, Hebrew, Russian or Greek on Mac is read by its script, so it no longer gets English cleanup just because most of its letters are Latin. A short one with a single word in the other script can still read as English unless Whisper names the language.
- When Auto-detect uses Whisper Turbo on Mac, it now considers only the languages on your list. For longer Latin-script takes, Mouthtype usually checks the full text first, so a short or quiet ending is less likely to give German text English cleanup.
- The spelling import preview on Mac lists every everyday-word warning, not just those in the first rows, and opens quickly for a file with thousands of errors.
- The microphone on Mac could keep recording for a moment after you let go of the key when the app in front was slow to respond. It no longer waits for that app when you let go.
- A take on Mac could be thrown away when the screen locked during it. An ordinary take should now wait on a Copy card, and is saved to History unless History is paused. A take Mouthtype ties to a password field is still discarded.
- A take on Mac meant for a password field could leave text or a recording behind when it never went into a field: it failed, was cancelled, lost its microphone, had its paste refused or was cut off by a crash. Its saved text and audio are now removed and the History row stays without text; after a crash or quit, that can wait until the next launch. One released in a password field isn't pasted if the field can't be read at delivery. One that started in a password field and was pasted into an ordinary one is kept as before.
- Hi-Fi cards on Mac no longer drop accents. A card with a letter the pixel font can't draw, such as the é in "café", now shows in the Classic design.

## [0.13.8] - 2026-12-20

### Changed

- Turn on Easy Reader at the bottom of Settings for larger text, more space and stronger contrast. Advanced has a Jump to menu and separate sections for automatic sending and voice phrases.
- Home shows when history is paused and lets you resume saving. The export button makes clear it saves all history, even during a search.
- Style puts the built-in label below each app name so long names have more room.

## [0.13.7] - 2026-12-18

### Fixed

- If the screen locks during a slow focus check after Mouthtype has already typed part of a take, the spoken send phrase returns to the Copy card and History.

## [0.13.6] - 2026-12-14

### Changed

- Release builds pick the signing certificate by its fingerprint, so two Developer ID certificates with the same name no longer break signing.

### Security

- If a slow app can't report the focused field when the paste starts, Mouthtype still compares against the field you were in when you let go of the hotkey. Moving to another field in that app before the paste lands now holds the paste instead of sending it there.

### Fixed

- Links from browser web apps (Safari web apps, Chrome and Edge app shortcuts) now count as coming from a browser, so they can't start dictation or paste, and neither can a browser inside a folder whose name ends in .app.
- Saying a punctuation word right after a spoken line break, as in "new line, comma, bullet eggs", no longer leaves the word and a stray comma in the text.
- If the screen locks partway through typing a take that ended with your send phrase, the phrase stays on the Copy card and in History.
- A spoken tone or send phrase is no longer blocked by a dictionary rule that can't apply to the take, such as `mode, switch` next to `switch_lights`. Words joined by an underscore count as one word, the same as in the dictionary.
- A spoken tone or send phrase now checks dictionary rules exactly the way the dictionary applies them, so a rule's written form or a rule with no replacement no longer blocks it, and a cut that would create a new dictionary match keeps the phrase in the text.

## [0.13.5] - 2026-12-14

### Added

- **Switch tone by voice** on the Style page's Cleanup tab, off by default. Start a take with "formal mode", "casual mode" or "very casual mode", then pause, and that one take is cleaned in that tone, with the phrase cut from the text. Your saved tones don't change.
- **A shortcut per tone** on the Style page's Cleanup tab, off by default. Pick one for Formal, Casual or Very casual. One press starts a take cleaned in that tone and the next press ends it. Hold mode isn't supported for these, and a spoken tone phrase still wins.
- **Identify speakers** checkbox in the Transcribe Audio File window, off by default. It labels who is talking as `Speaker 1:`, `Speaker 2:` and so on in the transcript, the Text export, and SRT and WebVTT cues. It runs on your Mac. The first time, it downloads a 22 MB speaker model. If that fails, you still get the plain transcript.

### Security

- A take tied to a password field can no longer survive a hold when the screen locks or the Mac sleeps. The key-up check now reads whether the field is secure, the secure clear matches the transcript as it was remembered, a clipboard timeout on such a take discards it instead of leaving a Copy card, and a held secure take no longer puts its text back on a promise-only clipboard.
- A take started in a password field is discarded, not kept on a Copy card, when the screen locks while Mouthtype is still reading the clipboard. Letting go of the hotkey in a slow app still records which field you were in, so switching fields in that app before the paste lands holds the paste.

### Fixed

- A take that was already transcribed when the screen locked or the Mac slept keeps its spoken send phrase in History and on the Copy card. It was being cut, so the words you said were lost. Nothing is sent. A take that isn't held still cuts the phrase and presses Return.

## [0.13.4] - 2026-12-12

### Added

- Type instead of paste: in **Settings > Advanced**, add an app where paste doesn't work, like some Chromium and Electron apps, and Mouthtype types your dictation into it as key presses and never touches the clipboard. Line breaks are typed as Shift+Return so a chat box doesn't send. Remote desktop and VM clients may need paste instead. The list starts empty. It stops and leaves the rest on the Copy card if focus moves, can't be confirmed, or you start typing, and it never types into password fields. Typed text can't be confirmed, so Press Return after inserting and the spoken send phrase don't follow it.
- Say "send it" or "send message" at the end of a dictation to paste it and press Return, in any app. It is off by default, the phrases can be changed in Settings > Advanced, and it follows the same safety checks as Press Return after inserting.
- A recording now stops when the screen locks or the Mac goes to sleep. The audio is transcribed and saved to History, and the text waits on a Copy card instead of being pasted or typed while nobody is at the screen.
- **Match keyboard** checkbox next to Language in Settings > General, off by default. Each take starts in the language of the keyboard layout you're using, when Mouthtype supports it. Otherwise your Language setting applies, and that setting is never changed.

### Fixed

- Switching list type by voice now starts a fresh item. "Numbered list bullet eggs" gives "- Eggs" instead of "1. - Eggs", and "bullet milk new line end list bullet eggs" no longer leaves a blank line between the two lists.

## [0.13.3] - 2026-12-11

### Security

- `mouthtype://start`, `toggle`, `copy-last` and `paste-last` are ignored when the link was opened from a web browser, so a page can't start dictation into its own field or get your last transcript pasted or copied. Stop, cancel, open, the CLI and script launchers are unchanged. Apps that embed web content aren't detected.
- A take that started in a secure field and then ended cancelled, failed, too short or empty no longer keeps its raw text, word timings or edit rows.
- Clear History now also forgets the spelling pairs Mouthtype offered or you declined, and the text-retention sweep prunes them at the same cutoff. Rules it learned are kept.
- A selected-text range reported by another app, or a favicon size declared by a website, can no longer crash Mouthtype with an oversized number.
- If the app in front changes while the text waits to be pasted and Mouthtype can't tell whether the field is secure, the text goes to the Copy card and nothing is written to the clipboard.

### Fixed

- Deleting a take from History now also removes its Copy card, a late read-back or verdict for it, and any pending Paste Last for it. Correction analysis that finishes after Clear History no longer writes its pair back, and a deleted take can't be pasted by a Paste Last that was already waiting on the clipboard.
- Voice edit: Done waits until the microphone is open. It used to be pressable while the mic was still starting, which could fail the edit. The window reads Starting the microphone until then.
- A paste into a field with a long selection is no longer counted as landed just because the caret ended up in the right spot. This only came up with selections past about 2,048 characters in an app that ignored the paste, and it could have sent Return after the insert.
- A clipboard that never finishes loading (lazy data from another app) no longer freezes Mouthtype. The {clipboard} snippet, the clipboard snapshot before a paste and the second snapshot taken when the clipboard changes mid-paste are all read off the main thread with a short limit. If one times out, the text goes to the Copy card and the clipboard isn't touched.
- If you move to another field in the same app while a paste is waiting, the text goes to the Copy card instead of landing in the new field. This now holds when the first check found no focused element.
- Discarding a take typed in a secure field no longer clears an unrelated earlier take that had the same text.

## [0.13.2] - 2026-12-10

### Changed

- Text cleanup with a local model reuses its prompt work between takes, so going back to an app or switching between two starts sooner. The vocabulary it adds to the cleanup prompt is capped at 1,024 bytes.
- Pasting does less work on the main thread: one focus snapshot per take, the clipboard snapshot taken off the main thread, and shorter checks that the text landed. The pill shows before Mouthtype reads the app's details.
- History search checks its index in the background instead of at launch, and stats and the history menu refresh off the main thread.
- The selected microphone is reused between takes, and take audio is no longer re-copied or re-scanned while it's prepared.
- FluidAudio 0.18.6, mlx-swift 0.33.1 and swift-huggingface 1.0.2.

### Fixed

- Names hold on long takes. The vocabulary boost had a fixed time limit that ran out on takes over about 17 minutes and dropped the boost without any sign. The limit now grows with the take, up to 6 seconds, and a dropped boost is logged.
- A take recovered after Mouthtype quit mid-recording now also keeps its language or Auto-detect list, instead of reading it with the current language setting.

## [0.13.1] - 2026-12-06

### Fixed

- Recovering a take recorded with Auto-detect and several languages now reads it with the same language list instead of the default, when the recording had finished before the app quit.
- Transform Selection in the menu bar says "Accessibility access needed" when Accessibility is off, instead of just greying out its items.
- A take made while History is paused no longer gets stuck waiting on a speech model that started loading mid-recording, for example after the language changed. It waits for that load up to the usual limit and says "Try again" if the model isn't ready or the language moved to another model.

## [0.13.0] - 2026-12-02

### Added

- Appearance has a Pill position setting, Bottom or Top. Top centres the pill under the menu bar of the screen the pointer is on, grows messages downward and opens delivery cards below it. Bottom is unchanged and stays the default.
- Appearance has a Notch pill style. It is a black tab flush with the top of the screen that grows out of the notch, with the timer on the left wing and the level meter on the right. A locked recording adds Cancel and Stop to the wings, and a message drops below the tab. It measures the notch of the screen the pointer is on, and a screen without one gets the same tab hanging from its menu bar. It ignores Pill size and Pill position, which are greyed out while it is selected.
- You can dictate while the speech model is still loading. The take is recorded, the pill reads Loading model, and the text is typed once the model is ready. Click the pill to cancel. If you moved to another field in the meantime, the text waits on a Copy card instead of landing in the wrong place, and a take the model never got to stays in Saved Recordings.
- Auto-detect has a language list. **Auto-detect languages**, next to Language in Settings, picks which languages it chooses among. It starts as your Mac's preferred languages plus English, copied once, and at least one stays selected.
- The menu bar has a Language item to switch the dictation language without opening Settings. It is disabled while a take is running.
- Say an emoji by name. With **Say an emoji by name** on under Settings, Advanced, "thumbs up emoji" types the character. It is off by default, English only, and uses a fixed list of names.
- Custom transforms. The Transforms page has a **Your transforms** card for instructions you write, up to 20. They appear in the Transform Selection menu and panel and run on the Thorough model, with the same checks and preview as Edit Selection by Voice.
- Home can delete a single take (click Delete, then click again), shows older takes 50 at a time, copies a take's text from before cleanup with **Original**, and exports your history to a Markdown file with **Export…**.
- **Keep text for** under Settings, Advanced sets how long take text is kept: Forever (the default), 1 year, 90 days or 30 days. Older takes lose their text but stay in Stats, streaks and trophies.
- **Clear History…** under Settings, Advanced removes the text and saved audio of every take and keeps Stats, streaks and trophies.
- **Pause History** in the menu and under Settings, Advanced stops new takes from keeping their text, audio and page details. Stats still count them.
- Transcribe Audio File accepts MP3, CAF and FLAC as well as WAV, AIFF and M4A, and takes a file dropped on its window. **Save…** writes Text, SRT or WebVTT.
- Settings has a **Test microphone** row on the Microphone page, and Health shows the median speech, cleanup and insert times over your last 50 takes.
- Home shows why dictation needs attention, with a Fix button that opens Health. Open Advanced buttons sit next to the hints that point at an Advanced setting.
- The main menu bar gets Redo, Delete, Window and Help menus. VoiceOver reads the menu bar icon's state and announces pill errors and delivery cards.
- When a take fails after its audio was saved, the message says where the audio went. History now says so on Home when it stops accepting new takes.

### Changed

- The speech engine you aren't using is released from memory after 10 minutes without a take, and loads again from disk the next time you need it.
- A take that finishes while the cleanup model is reloading waits up to 2 seconds for it, so the first take after a break usually gets full cleanup instead of Basic.
- `{clipboard}` in a phrase is the clipboard from before you started talking, not after transcription.
- Leaving Settings or quitting with an unsaved custom transform asks first.

### Fixed

- A take held back while the speech or cleanup model loads no longer lands in a different field than you dictated into.
- The microphone is ready again after a Settings test take releases it.
- A failed recovery is announced once.
- Clear History holds dictation off while it runs.
- The notch tab and its card stay on one display, and a message that grew the tab shrinks back.
- Saved spellings that contain number words are no longer touched by number formatting.
- Cleanup counts selection words by Unicode segmentation, and Basic cleanup detects the selection's language first.
- Setup's Names model row shows a model that's already cached, is hidden when Whisper is the speech engine, and lets you cancel a download by switching it Off. The model downloads even when no words are saved yet.
- Home keeps a completed take's saved audio in the list after Keep text for clears its text, so the recording can still be played and recovered. Search only matches takes that still have text.
- Deleting a take on Home while its microphone-disconnect Insert or Discard card is showing dismisses the card, so that audio can't be inserted afterwards. Delete is refused while that take is being inserted.
- Paste Last no longer pastes, or shows a card for, text you cleared with Clear History while it was waiting for the clipboard.

## [0.12.5] - 2026-11-30

### Fixed

- Editor hints work in a linked worktree whose `.git` file holds a relative `gitdir:` path. It was resolved against the wrong folder before.

### Security

- The `.git` pointer check now validates the target as a path under the real git directory's `worktrees/` or `modules/` folder, so static analysis can follow it. Linked worktrees and submodules still work.

### Developer tools

- `mouthtype-bench stream-bench` feeds corpus clips to FluidAudio's streaming Nemotron Unified manager in 160 ms chunks and reports time to first partial, end of audio to final, and final WER. The app doesn't stream.
- `stream-bench --tier 2080|1120|560` picks the Nemotron Unified streaming latency tier, and the summary now includes the p95 time to first partial.
- `scripts/bakeoff-corpus.py --librispeech` builds the 409-clip ASR bake-off corpus from a pinned manifest of 300 LibriSpeech test-clean clips. Each download is checked against its SHA-256 and the dataset revision, and a mismatch aborts the build.

## [0.12.4] - 2026-11-27

### Security

- A project's `.git` pointer file is only followed into a linked worktree or submodule git directory.

### Added

- Click the pill while a take is processing to cancel it. This includes a click during stop. The pill shown during recovery stays click-through.

### Changed

- Speech recognition uses FluidAudio 0.18.4.
- Cleanup's length limit scales with the take, so long takes aren't held to a fixed word budget.
- Smart cleanup keeps a negation on its word when it drops a modifier between them, and holds long outputs to a tighter limit on new words.
- Edit Selection by Voice no longer lets a refusal clause or a faithful "can't be done" rewrite fool its guard.
- The menu refreshes only the parts that depend on takes after a take, Home search waits for a pause in typing, achievement scans use the stats index, phrases.json is read only when it changes, and the dictionary list renders lazily.

### Fixed

- Esc cancels a take that is still processing, and only Esc does. The next take no longer drops the previous paste's read-back, and dismissing the microphone card releases the microphone.
- If a crash left your output muted, Mouthtype unmutes it on the next launch.
- A cancelled file transcription run keeps the last result instead of clearing it.
- Recovery lists and prunes audio that has no history row, and a take with a history row recovers in the language it was dictated in. Recover and Discard now stick. Audio retention is reapplied every six hours instead of only at launch.
- A history database saved by a newer Mouthtype is left untouched, with a message to update.
- Cancelling a quit that had already skipped history's recovery step reopens history properly.
- "Had second thoughts" no longer turns into a list.

## [0.12.3] - 2026-11-23

### Security

- A take dictated into a secure field keeps no transcript, word timings, edits, search entry or audio. Existing secure takes are scrubbed on upgrade.
- The Whisper tokenizer is fetched from a pinned revision and verified against a SHA-256 digest. A cached Whisper model loads without the online file listing.
- The Style page no longer fetches favicons for built-in sites, and icon fetches refuse redirects off the requested host.
- Press Return after inserting skips the Return when focus moved since the take started, waits for a terminal to read the paste, and no longer treats a same-text paste as confirmed.

### Fixed

- Dictation works again after a quit for an update is cancelled.
- Typing during a locked hands-free recording no longer blocks the shortcut that stops it.
- The microphone has one owner at a time. Starting dictation during the setup test take shows the busy message.
- The audio converter flushes its tail when the input format changes mid-take.
- Edit Selection by Voice accepts rewrites that add an apology or regret.
- A cancelled cleanup-model download is a cancel, not a failure, and partial files are removed.
- One-line messages in the Matrix pill no longer scroll.

### Performance

- History opens off the main thread at launch, and Paste Last reads through the date index.

## [0.12.2] - 2026-11-14

### Fixed

- Fn/Globe dictation no longer stops responding when macOS reports the Power key as held.

### Build and maintenance

- Updated docs and website development dependencies.
- Swift security scans use a supported toolchain and serialize extraction to fit the runner.

## [0.12.1] - 2026-11-07

### Security

- Secure Input: Mouthtype could paste into a password field while Secure Input was on, in some apps (web and Electron apps, or a slow native password field). It now pastes only when it can confirm a normal text field, and otherwise keeps the text on the card with a note that Secure Input is on.

### Fixed

- History: if the history database can't be opened, the menu and Diagnostics say so instead of failing silently. A damaged database is set aside with its recordings, nothing is deleted, and a fresh one starts.
- History search: a damaged search index is rebuilt from saved history before the database is set aside, including when the index's copied text is damaged.
- A second Mouthtype instance defers to the running app before opening history or changing audio and Fn state. Startup ownership is released when the process exits.
- Clipboard: slow destinations get time to read the transcript before restoration. Supported rich and multi-item clipboard data is restored; an un-restorable file-promise clipboard leaves the transcript on the clipboard with a warning.
- Paste checks account for slow accessibility reads and missed deadlines. A change in an unreadable field needs a collapsed selection to confirm delivery; an expanded selection cannot arm Return.
- Recordings: deleting a take removes its audio too. Failed and interrupted recordings age out with the retention setting after a 30-day grace, and saved recordings stay listed after an account rename.
- Retention cleanup keeps the saved path and expiry of an existing recording outside the current archive, including when it removes an old archive copy with the same take ID.
- Counted lists no longer leave a stray "and", "then" or similar joining word at the end of an item.

### Changed

- Bench: `ProcessMemory.vmInfo()` and `BenchDate.today()` are shared helpers, and cleanup shares one `shortSHA` helper.

### Tests and CI

- Store upgrade fixtures from the v0.1.0, v0.3.0 and v0.10.0 schemas, a frozen-migration test and a downgrade round trip.
- Release tests cover `dmg_identity`, `notarize` and `verify_disk_image` with mocked tools.

## [0.12.0] - 2026-11-02

### Added

- Achievements: 27 trophies on a shelf on the Stats page, with a quiet in-window toast when you earn one. Trophies you'd already earned are filled in silently. Settings > Mac has an Achievements switch; off hides the shelf and stops the work.
- Support Mouthtype links: a menu bar submenu after About with GitHub Sponsors and Donate, the same links in the About panel, a footer line on the website and a Support section in the README. Nothing prompts and nothing shows at launch.
- Linux client: Debian, RPM and AUR packaging, a desktop settings app and a NAS-hosted package test. Still experimental source, not a supported release.

### Changed

- Website: bigger footer text, 44px tap targets and a 10px type floor at phone width, and the principles strip pauses on hover or focus and respects reduced motion.
- Website `security.txt` now expires 2027-11-02 (was 2027-05-01).

### Fixed

- Profanity cleanup no longer reads a bare "to be" after a fronted place ("back there to be") as an existential chain.
- Linux testbed: the VNC gate binds to loopback by default, and acceptance tests wait on the listening socket and disable GNOME hot corners.
- CI: Codecov upload is isolated and test waits fail loudly. Website and docs browser checks now run on three engines.

## [0.11.0] - 2026-11-02

### Added

- Edit Selection by Voice: select text, speak one instruction and review the result in a preview before it replaces the selection. Start it from the Edit Selection by Voice menu item, or set an optional shortcut on the Transforms page (the shortcut is off by default). It refuses secure fields, an empty selection and selections over 8,000 characters. The audio and text aren't saved; Accept logs only the process ID, selection range and replacement length at info level, never the text.
- Typing calibration on the Stats page: type a short passage in the app to measure your typing speed, so time saved reflects your own baseline.

### Changed

- Updated FluidAudio, the speech recognition library, from 0.17.7 to 0.18.0.

### Fixed

- Profanity cleanup no longer treats a locative "there" as the subject of a verb.
- Transform Selection now checks the target app's own focus before Accept replaces the selection.

## [0.10.0] - 2026-10-31

### Added

- Search retained raw and final transcripts and app names from Home, and play or stop a take's retained audio. Search finds older takes beyond the recent list; audio retention settings stay the same.

### Fixed

- Profanity cleanup preserves clear verbs after forms of “be”, including plural person subjects, split phrasal verbs and standalone frequency phrases, while retaining noun-predicate emphasis.
- Delivery card buttons in Classic, Glass, Matrix and Minimal now expose their labels and actions to accessibility tools, including Copy, Undo and Dismiss. Completed actions report their updated label and stay disabled.

## [0.9.1] - 2026-10-29

### Changed

- Updated Sparkle, the updater, from 2.10.0 to 2.10.1. It fixes an update that could install before the app quit when Mouthtype sits in a folder with an NFC Unicode name, and it improves update feed parsing and translations.

### Fixed

- The first dictation after opening a listed Electron app like the Claude desktop app can now press Return too, because Mouthtype waits briefly for the app's accessibility to come up.

## [0.9.0] - 2026-10-28

### Changed

- Press Return after inserting now works in terminals you add (Terminal, iTerm2, Ghostty, WezTerm, Warp, kitty, Alacritty, Hyper and Orca). They can't confirm a paste, so Mouthtype presses Return a moment after it without checking, never in password fields, after a recovered take, or if you typed or clicked after the paste. Settings shows a note on those rows.
- Press Return after inserting now works in Electron apps like the Claude desktop app even with context names off. Mouthtype turns on their accessibility when a recording starts in a listed app, so it can confirm the paste.

## [0.8.0] - 2026-10-27

### Added

- A Press Return after inserting list in Settings > Advanced. Add an app and Mouthtype presses Return once after a dictation lands there, only when the paste is confirmed in a text field you haven't touched since. It starts empty and never sends in password fields. Apple Terminal can't confirm a paste, so it never sends there. Other apps send only when Mouthtype can confirm the text landed; this hasn't been tried in live apps yet.

### Fixed

- Formal cleanup no longer drops a swear word used as a verb in one narrow case: after he, she or I with a form of "be" (including he's, she's and I'm) and before a word for people such as women, men or guys. It now becomes "sleeping with".

## [0.7.0] - 2026-10-25

### Added

- Dictation in Japanese, Hindi and Tamil, marked Beta in Settings. They run through the pinned multilingual Whisper Turbo model, a separate 1.6 GB download. Live words are unavailable whenever Whisper Turbo is used, including English takes in an Auto-detect set containing Japanese, Hindi or Tamil; the saved Live words preference returns when you switch back to Parakeet. Auto-detect candidate sets can include them. A recording, a Setup test take or a file import keeps its starting language if Settings changes mid-take. They were checked with synthetic speech only, never a fluent speaker or a physical microphone. See [`docs/LANGUAGES.md`](docs/LANGUAGES.md).
- A Start typing button and a 3-2-1 countdown prepared for screen-reader announcements on the website typing speed test, with focus and reset handling. Words per minute is timed from the first key.
- A libFuzzer target for the phrase matcher, run in the security workflow.

### Changed

- The website typing speed test is styled apart from the illustrative example card.
- CI runs the Swift tests on every pull request and holds an exact 80% Swift line-coverage floor.
- The Formal profanity model prewarms at startup only when Formal cleanup is enabled.
- Removed unused Cleanup, Paste and Pill Style menu code. Settings keyboard and window tests are more reliable, with added regression coverage for domain-field selection on keyboard re-entry.

### Fixed

- Selected-text cleanup applies the website tone first, then the app tone, then the global tone, and captures the selection off the main thread with a timeout.
- Punctuation across a boost alignment boundary no longer lands inside a saved multiword term.
- Cleanup timeout fallbacks (Basic, Fast and Thorough) still expand saved phrases.
- Dictionary rule usage honours apostrophes exactly, so a quoted rule is no longer counted as used by unquoted speech.
- The streak no longer resets when travel moves the local date backward.

## [0.6.0] - 2026-10-23

### Added

- Dictation in the 25 languages Parakeet v3 covers. Auto-detect is the default and picks each take's language from among English and the languages in your Mac's preferred list. You can also pick one language in Settings > General. Thorough cleanup covers English, German, Spanish, French, Italian, Portuguese, Dutch, Polish and Russian. Other languages get Basic cleanup. Fillers, spoken commands, slash commands, counted lists, self-correction, number formatting and swearing removal are English only. See [`docs/LANGUAGES.md`](docs/LANGUAGES.md).
- A Mouse button setting (None, Middle, Back or Forward) in Settings > General that dictates like the shortcut, in hold or toggle mode.
- Export the dictionary as CSV, and import Wispr Flow CSV and VoiceInk JSON dictionaries with a preview before anything is saved.
- A Models page in Set Up Mouthtype that puts every model download in one place, and a last card to get names right.
- A warning card when a take of a second or more heard nothing, naming the microphone that was recording, and an optional test take on Setup's last card. The test take never pastes and saves no transcript or audio.
- Each website in the Style lists shows its own favicon.
- A Microphone page in Settings, right after General, for the microphone picker and priority list.
- A Homebrew cask: `brew install --cask codeswhat/tap/mouthtype`.
- Instructions for Thorough cleanup. Write up to 500 characters on the Cleanup tab for every app, or on a single app or website row, such as "Keep it warm and short". They change tone and formatting only. The checks Thorough always runs still throw out any result that changes a name, number, negation or the language. Fast ignores them.
- A Start from menu beside each instructions box with three ready-made instructions: Slack, Keep my wording and Code comments. Choosing one fills the box for you to edit, and nothing is saved until you choose Save.
- An Excited tone beside Formal, Casual and Very casual. A short message ends with an exclamation mark, and Thorough uses them where you sound enthusiastic.

### Changed

- Release builds run in a repeatable mode with a fixed scratch path, and the manifest records it with the toolchain versions. See [`docs/REPEATABLE-BUILD.md`](docs/REPEATABLE-BUILD.md).
- Names on screen is now on by default. It still only acts when Boost saved words is on (off by default). If you turned it off before, it stays off. It also reads names from wider Accessibility text on screen.

## [0.5.0] - 2026-10-21

### Added

- Spoken slash commands in coding apps. Saying "slash research" types `/research`, and "dash", "hyphen" and "underscore" join more words ("slash code dash review" is `/code-review`). It only runs in terminals, editors, JetBrains, and the Claude, ChatGPT, Codex and Orca apps (plus claude.ai and chatgpt.com in a supported browser). There's an Advanced toggle, on by default.
- Show in Dock in Settings > Mac: Never, While a window is open (the default) or Always. The menu bar icon stays in every mode.
- A docs site at docs.mouthtype.app.
- A notarized DMG installer is now the first-install download. The ZIP stays as the update archive.
- Real app icons in the Style lists. Built-in apps that aren't installed are hidden from the Counts as lists.

### Changed

- Launch is faster. The status item appears before anything draws with a bundled font, bundled fonts register off the launch path, the Settings window is built on first present, and unchanged phrase files aren't re-read.
- Dictation is faster. Voice activity detection and Parakeet transcription run concurrently, and the editor-hint bias build starts at key-down.
- Thorough cleanup is faster. The unchanging part of the cleanup prompt is cached between takes, so each take only processes what follows it. In one benchmark the median per-case time went from 823 ms to 435 ms.
- The cleanup model unloads after 10 minutes without use and reloads when you start your next take.
- Per-take dictionary setup is cached on the rule list.
- The Transform Selection panel no longer shows an eyebrow header.
- The website hero puts the mouth first in the menu bar.

### Fixed

- Fn remap: repairs are bounded and re-verified against the live HID mapping, and the crash guard restores your own Fn mapping.
- SIGTERM and SIGINT go through the normal quit path, drafts saved on a signal quit are offered back on the recovery card at the next launch, and open-URL events wait for launch to finish.
- Paste is refused when the focused element belongs to another process, and the paste owner is judged by AX application instead of raw pid.
- An undone take is archived before waiting on the earlier job.
- Completed-audio listing ignores a stale stamped expiry.
- Cleanup keeps dictated quotes and a dictated preamble, strips model framing from the output, applies joined saved spellings when the model result isn't used, and no longer reads "no one" as a self-correction.
- Copies made from the card, Recent Takes and cleanup are marked concealed on the clipboard.
- Editor hints turn off git lazy fetch and fsmonitor when listing files.
- The corrections similarity check caps word length.

## [0.4.0] - 2026-10-21

### Added

- Transform Selection from the menu bar: Clean up, Fix grammar, Make shorter, More formal and More casual. A preview panel shows removed words struck through and an editable result with Accept, Copy result, Retry and Cancel. Accept replaces text only if the app, field and selection are unchanged.
- A Transforms page listing your phrases (text, lines, clipboard or date) and the five selection transforms with model status.
- Transcribe Audio File in its own window, with name, length, size, raw transcript, word count, Copy and Save Text.
- Automation through `mouthtype://` URLs and a `mouthtype` command-line script: start, stop, toggle, cancel, copy-last, paste-last and open a page. Dictation commands stay off until you turn on the automation switch.
- Editor hints: with Boost my saved words on, up to 40 code names from VS Code, Cursor, Xcode and Terminal can boost one take. Off by default, nothing is kept after the take.
- History limit and audio retention in the experimental Linux client source.

### Changed

- One redesigned window with a new palette and SF Symbols sidebar: Home, Stats, Dictionary, Transforms, Style, Appearance and a Settings modal. Saved spellings and Phrases are pages in that window. Leaving with an unsaved draft still asks first.
- Quiet other audio is on by default. If you turned it off before, it stays off.
- The menu bar menu is plain text.
- Saved phrases and Very Casual are no longer in the Transform Selection menu.

### Fixed

- A failed audio import keeps the previous transcript.

## [0.3.0] - 2026-10-20

### Added

- Home page with your last 50 takes, each with Copy and Recover.
- Stats page with words today, this week and all time, a 14-day chart, speed, streaks, records and time saved compared with typing at 40 WPM. Takes from secure fields are never counted.
- Saved spellings suggest spellings from your recent takes, with examples, Add, Remove, Dismiss and Undo. They also flag heard forms that rewrite everyday words.

### Changed

- With Keyboard navigation on, Settings scrolls to follow Tab and Shift-Tab.

## [0.2.0] - 2026-10-19

### Added

- Transform selected text: Fix grammar, Make shorter, Make more formal and Make more casual on the Thorough model, with an editable preview.
- Boost my saved words while recognising, off by default. It downloads an English speech model of about 100 MB on first use, and dictation never waits for it.
- App and website rules can set a cleanup level as well as a tone.

### Changed

- Formal tone removes or softens swearing at Basic, Fast and Thorough.
- Saved spellings warn when a heard form is an everyday word. Those aren't used as boost hints.
- Appearance preview offers Light and Dark, and Desktop is gone. Glass no longer judges itself against Apple's placeholder picture for live wallpapers.

### Fixed

- With Keyboard navigation on, Tab reaches the page controls and Shift-Tab steps back. Sidebar rows show focus.

## [0.1.0] - 2026-10-19

First stable release for Apple Silicon Macs on macOS 26 or later. Hold Fn, speak, release, and clean text is pasted where you're typing. Recognition and cleanup run on your Mac.

### Added

- Recovery of an interrupted take on the next launch.

### Changed

- The docs say plainly that Tab doesn't reach Settings controls yet. This is fixed in 0.2.0.

## Pre-releases

0.1.0 was preceded by `v0.1.0-alpha.1` through `v0.1.0-alpha.9`, `v0.1.0-beta.1` and `v0.1.0-rc.1` through `v0.1.0-rc.4`. Each has a tag on the [releases page](https://github.com/CodesWhat/mouthtype/tags). Their notes are folded into the 0.1.0 entry in [`packaging/ReleaseNotes.txt`](packaging/ReleaseNotes.txt).

[Unreleased]: https://github.com/CodesWhat/mouthtype/compare/v0.15.0...HEAD
[0.15.0]: https://github.com/CodesWhat/mouthtype/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/CodesWhat/mouthtype/compare/v0.13.8...v0.14.0
[0.13.8]: https://github.com/CodesWhat/mouthtype/compare/v0.13.7...v0.13.8
[0.13.7]: https://github.com/CodesWhat/mouthtype/compare/v0.13.6...v0.13.7
[0.13.6]: https://github.com/CodesWhat/mouthtype/compare/v0.13.5...v0.13.6
[0.13.5]: https://github.com/CodesWhat/mouthtype/compare/v0.13.4...v0.13.5
[0.13.4]: https://github.com/CodesWhat/mouthtype/compare/v0.13.3...v0.13.4
[0.13.3]: https://github.com/CodesWhat/mouthtype/compare/v0.13.2...v0.13.3
[0.13.2]: https://github.com/CodesWhat/mouthtype/compare/v0.13.1...v0.13.2
[0.13.1]: https://github.com/CodesWhat/mouthtype/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/CodesWhat/mouthtype/compare/v0.12.5...v0.13.0
[0.12.5]: https://github.com/CodesWhat/mouthtype/compare/v0.12.4...v0.12.5
[0.12.4]: https://github.com/CodesWhat/mouthtype/compare/v0.12.3...v0.12.4
[0.12.3]: https://github.com/CodesWhat/mouthtype/compare/v0.12.2...v0.12.3
[0.12.2]: https://github.com/CodesWhat/mouthtype/compare/v0.12.1...v0.12.2
[0.12.1]: https://github.com/CodesWhat/mouthtype/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/CodesWhat/mouthtype/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/CodesWhat/mouthtype/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/CodesWhat/mouthtype/compare/v0.9.1...v0.10.0
[0.9.1]: https://github.com/CodesWhat/mouthtype/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/CodesWhat/mouthtype/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/CodesWhat/mouthtype/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/CodesWhat/mouthtype/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/CodesWhat/mouthtype/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/CodesWhat/mouthtype/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/CodesWhat/mouthtype/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/CodesWhat/mouthtype/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/CodesWhat/mouthtype/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/CodesWhat/mouthtype/releases/tag/v0.1.0
