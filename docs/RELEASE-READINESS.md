# Mac 0.15.0 release readiness

What each stable release added:

- Stable 0.15.0 (build 43) adds opt-in iCloud sync, meeting recording and notes, saved meetings, speaker names, history date filters and English question search. It also shortens Settings.
- Stable 0.14.0 (build 42) redraws Settings, Setup and the main windows, makes Accessibility optional, raises the recording limit to 60 minutes, or 20 if Whisper is selected or filling in when the take starts, adds pause and resume, translation, voice edits to the last take and drafts, several long audio and video files at once, ten more Beta languages, history, word list and settings import, paste with formatting and local automation (command-line transcription, MCP, a local API and your own script).
- Stable 0.13.8 (build 41) adds Easy Reader, shortcuts to sections in Advanced, a reminder when history is paused and more room for app names in Style.
- Stable 0.13.7 (build 40) keeps the spoken send phrase when the screen locks during a slow focus check after part of a take has been typed. The hosted smoke suite also checks that dictation reaches a real TextEdit document.
- Stable 0.13.6 (build 39) counts links from browser web apps as coming from a browser, keeps a spoken punctuation word out of the text after a spoken line break, keeps the send phrase on the Copy card when the screen locks mid-typing, checks spoken tone and send phrases against dictionary rules the way the dictionary applies them, and holds a paste when you moved to another field in a slow app.
- Stable 0.13.5 (build 38) adds switching tone for one take by voice, a shortcut per tone, and speaker labels in a transcribed file, keeps the spoken send phrase on a take held by a screen lock or sleep, and closes gaps where a take from a password field could survive that hold, including a clipboard timeout, a lock during delivery and the key-up field lookup.
- Stable 0.13.4 (build 37) adds typing into apps where paste doesn't work, a spoken send phrase that presses Return after a dictation, a Match keyboard setting for the take language, and stopping a recording when the screen locks or the Mac sleeps, and fixes list-type switching by voice.
- Stable 0.13.3 (build 36) ignores dictation and transcript links from web browsers, scrubs takes that ended without a result in a secure field, forgets offered and declined spelling pairs on Clear History, removes a deleted take's Copy card, reads the clipboard off the main thread with a limit, sends text to the Copy card when focus moves to another field in the same app or the field's secure status is unknown, makes voice edit's Done wait for the microphone, and stops oversized selection ranges and favicon sizes from crashing.
- Stable 0.13.2 (build 35) makes the time around each take faster (cleanup reuses its prompt work, pasting and History search do less on the main thread, the selected microphone is reused), keeps names on takes over about 17 minutes by growing the vocabulary boost's time limit with the take, keeps the language or Auto-detect list on a take recovered after Mouthtype quit mid-recording, and updates FluidAudio to 0.18.6, mlx-swift to 0.33.1 and swift-huggingface to 1.0.2.
- Stable 0.13.1 (build 34) fixes a History-paused take that waited on a speech model loading mid-recording, keeps the Auto-detect language list when a take is recovered after a crash, and makes Transform Selection say Accessibility access needed when Accessibility is off.
- Stable 0.13.0 (build 33) adds Pill position and the Notch pill style, dictating while the speech model loads, an Auto-detect language list and a menu bar Language item, emoji by name, custom transforms, per-take delete, history export, Keep text for, Clear History and Pause History, more Transcribe Audio File formats with drop and Save, a Test microphone row and Health timings, and VoiceOver and menu bar improvements. It also fixes held takes landing in another field, microphone release after a Settings test take, number formatting inside saved spellings and the Names model row in Setup.
- Stable 0.12.5 (build 32) fixes editor hints in a linked git worktree whose .git file holds a relative gitdir path, and checks the .git pointer as a path under the real git directory's worktrees or modules folder.
- Stable 0.12.4 (build 31) adds click-to-cancel on the processing pill, and fixes Esc during processing, paste read-back across the next take, cleanup length and negation handling, Edit Selection by Voice guard bypasses, recovery of audio without a history row, a crash-muted output, a history database from a newer version and a cancelled file transcription, confines the .git pointer read to the project, and updates FluidAudio to 0.18.4.
- Stable 0.12.3 (build 30) keeps no transcript, timings, edits, search entry or audio for a take dictated into a secure field and scrubs existing secure takes on upgrade, pins and verifies the Whisper tokenizer, stops fetching favicons for built-in Style sites, tightens Press Return after inserting, and fixes dictation staying blocked after a cancelled update quit, a locked hands-free recording blocking its stop shortcut, microphone ownership between setup and dictation, and the audio converter tail on a mid-take format change.
- Stable 0.12.2 (build 29) fixes Fn/Globe dictation that stopped responding when macOS reported the Power key as held.
- Stable 0.12.1 (build 28) makes Mouthtype paste only when it can confirm a normal text field while Secure Input is on, and otherwise keeps the text on the card with a note.
- Stable 0.12.0 (build 27) adds Achievements (27 trophies on the Stats page, with an off switch in Settings > Mac) and Support Mouthtype links, and fixes profanity cleanup after a fronted place.
- Stable 0.11.0 (build 26) adds Edit Selection by Voice and typing calibration on the Stats page, updates FluidAudio to 0.18.0, and fixes profanity cleanup after a locative "there" and the Transform Selection focus check before Accept.
- Stable 0.10.0 (build 25) adds search across retained raw and final transcripts and app names from Home, and playing a take's retained audio, and fixes profanity cleanup after forms of "be" and the accessibility labels on delivery card buttons.
- Stable 0.9.1 (build 24) fixes the first Press Return after inserting in a listed Electron app like the Claude desktop app, which now waits briefly for the app's accessibility to come up, and updates Sparkle to 2.10.1, which fixes an update installing before the app quit when Mouthtype sits in an NFC Unicode path.
- Stable 0.9.0 (build 23) makes Press Return after inserting work in terminals you add (Terminal, iTerm2, Ghostty, WezTerm, Warp, kitty, Alacritty, Hyper and Orca), where Mouthtype can't confirm a paste and presses Return a moment after it without checking, and in Electron apps like the Claude desktop app with context names off, by turning on their accessibility when a recording starts. The guards stay: never in password fields or secure input, after a recovered take or Paste Last, or if you typed or clicked after the paste.
- Stable 0.8.0 (build 22) adds Press Return after inserting, an opt-in list in Settings > Advanced of apps where Mouthtype presses Return once after a confirmed paste (off by default, never in password fields or secure input, and never for recovered takes or Paste Last; Apple Terminal can't confirm a paste, so it never sends there, and other apps send only when Mouthtype can confirm the text landed), and a narrow Formal cleanup fix: a swear word used as a verb after he, she or I with a form of "be" and before a word for people such as women, men or guys now becomes "sleeping with" instead of being dropped.
- Stable 0.7.0 (build 21) added Japanese, Hindi and Tamil dictation in Beta through the multilingual Whisper Turbo model (a separate 1.6 GB download, no live words while Whisper Turbo is in use), selected-text cleanup that applies website, then app, then global tone and reads the selection off the main thread, fixes for punctuation near saved multiword terms, cleanup timeout fallbacks, dictionary rule usage with boundary apostrophes and the streak when the local date moves backward, a website typing speed test with a countdown, Swift tests on every pull request with an 80% line-coverage floor, and a fuzz target for the phrase matcher.
- Stable 0.6.0 (build 20) added dictation in 25 languages with Auto-detect, a mouse-button trigger, dictionary export and Wispr Flow and VoiceInk import, a Models page and name accuracy card in Setup, a silent-microphone warning with a Setup test take, cleanup instructions with presets and an Excited tone, website favicons in the Style lists, a Microphone settings page, repeatable release builds and a Homebrew cask.
- Stable 0.5.0 (build 19) added faster launch, dictation and Thorough cleanup, spoken slash commands in coding apps, Show in Dock, the docs site, Fn remap and quit-path hardening, cleanup fixes, real app icons in the Style lists, and a notarized DMG as the first-install download.
- Stable 0.4.0 (build 18) added the one-window redesign, Transform Selection from the menu bar, the Transforms page, a separate Transcribe Audio File window, the mouthtype:// URL scheme and command-line script behind an automation switch, optional editor hints for the saved-word boost, and Quiet other audio on by default.
- Stable 0.3.0 (build 17) added the Home page with recent takes and Recover, local stats and records, saved-spelling suggestions from recent takes, and Settings scrolling that follows Tab.
- Stable 0.2.0 (build 16) added selected-text transforms, optional saved-word boosting during recognition, cleanup levels in app and website rules, the Formal swearing change, Settings keyboard access and the Appearance preview change.
- Stable 0.1.0 (build 15) was cut from the rc.4 tree plus the quit-recovery fix and a docs correction.

## 0.15.0 verification

The hosted desktop smoke test placed a dictation result on the clipboard before Accessibility was granted, then inserted it into TextEdit after the grant. A native check recorded tones from the built-in microphone and system audio. A file transcription identified both speakers in six alternating speech clips.

Two simulated Macs on one machine passed sync checks against the development iCloud database. The Production schema was deployed and checked in CloudKit Console. End-to-end sync against Production, two physical Macs and a live meeting while dictating are unverified.

## Still unverified on a device

- Setup on a fresh macOS 27.3 install.
- A real screen lock during a take.
- An hour-long take, and a 2 hour file on Whisper.
- A real update while files are queued.
- The installer window in dark mode.
- The ten newest Beta languages in the app with a fluent speaker.
- VoiceOver.
- Bluetooth and USB microphones.
- Real speech in languages other than English. Those paths were checked with fixtures and synthetic voices only.
- Send after inserting, which was checked with unit tests and offscreen renders and never in a live app.
- The Japanese, Hindi and Tamil Beta paths and their 1.6 GB model download, which were checked with synthetic speech and renders only.
- Full interaction with the current Settings, Setup, Microphone and Style screens.
- The Notch pill style on a notched Mac and on external displays, which was checked with stubbed screen metrics only.
- The Test microphone row on a real microphone.
- Dropping a file on Transcribe Audio File, which was checked with unit tests only.

## Evidence and remaining gates

| Area | Evidence | Limit or remaining gate |
| --- | --- | --- |
| Audio quieting | Released source reproduced its own delayed mute callback; actual production adapter passed ten restoration cycles after the fix and preserved observed user mute/volume changes. | Built-in output only. HAL provides state notifications, not the author of a change; coalesced unobservable transitions cannot establish intent. |
| Clipboard ownership | Real unique native pasteboards preserve rich/multiple items and a newer copy. Existing delayed-read, cancellation, ordered-delivery and shutdown regression tests pass. | No general clipboard or keys are used by these tests. They do not prove cross-app clipboard restoration or explain the earlier additional Chrome take. |
| Saved data | Read-only SQLite backup, production-store reopen on a disposable copy, unchanged schema/counts/typed-value digests and a committed-WAL regression. Existing v1-to-v2 migration coverage passes. | No live database edits or personal-text fixtures. Fresh-machine data transfer is separate. |
| Setup and permissions | Authorized/denied/missing-device state logic and normal/minimum offscreen rendering pass. Existing developer-machine microphone and Accessibility grants are retained. | Fresh user/machine permission prompts are unverified. Existing grants and caches do not prove first install. |
| Updater | Signed feed/archive verification, tamper rejection, packaging checks and idle/busy/termination logic pass. A disposable external-host Sparkle check app was prepared. | Native control could not attach to that check window, so no update was initiated. An rc.2 to rc.3 Sparkle update was later observed installing and relaunching on one Mac. Data and permissions survived, no prompt appeared, and quit/relaunch passed. Other macOS versions and fresh installs are unverified. |
| Settings access | Persisted settings, action routing, keyboard shortcuts in menus and offscreen views have automated coverage. | Settings Tab and Shift-Tab, focus rings, arrow navigation and Tab scrolling passed on device on 2026-10-19 and 2026-10-20. Recover after quit passed on device on 0.1.0 (2026-10-19), and quiet-audio restore passed once Quiet other audio was turned on. The maintainer deferred VoiceOver acceptance; it is not a release gate. Rendering and identifiers do not establish native accessibility behavior. |
| Supported apps/devices | Earlier beta.1 TextEdit/Chrome ordered takes and live words, plus the current built-in output checks. | Broader browser/terminal/Electron, Bluetooth, removal/reconnect, sleep/clamshell and imported-file recognition remain unverified. |

## Repeating the native component checks

Run the normal Mac/Core suite with `swift test`. Real output tests are opt-in: `MOUTHTYPE_NATIVE_AUDIO_TESTS=1 swift test --filter CoreAudioQuietOutputTests`. They require an initially unmuted, supported output and briefly change its owned mute/volume state before restoring it. Do not run them concurrently with a person changing audio or another output check.

NativePasteboardTests run against separate unique pasteboards and emit no keyboard events. The optional SavedDataCompatibilityTests snapshot case uses MOUTHTYPE_COMPAT_DATABASE to identify an existing consistent snapshot or an active WAL database. It opens that source read-only and uses SQLite backup into its disposable copy. Finalize an offline snapshot to a standalone journal before read-only access; do not checkpoint or change the user's live database for a test. Logs contain schema metadata/counts/digests rather than personal text. The synthetic WAL case runs without that setting.

## Release procedure

Follow [RELEASING.md](RELEASING.md). Update packaging, SECURITY.md, website version/build labels and redirects together. Require actual included-capacity review of changed blobs, relevant checks, normal development-to-main sync and tree equality. Sign the exact main tag, notarize/staple, preserve immutable older downloads and verify actual public ZIP/source/feed/site bytes. An RC may document open gates; stable must not claim those gates passed without evidence.
