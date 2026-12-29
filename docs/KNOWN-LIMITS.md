# Known limits for 0.14.0

> [!NOTE]
> This page covers what 0.14.0 doesn't promise. Most of it is evidence the maintainer didn't collect, not behavior known to be broken. For fixes to problems you can hit today, see [troubleshooting](TROUBLESHOOTING.md).

## Not verified

| Area | What isn't verified | Safe assumption |
| --- | --- | --- |
| Fresh install | Installing on a Mac that has never run Mouthtype wasn't verified for 0.14.0. That was a maintainer scope decision. The redrawn Setup hasn't been run on a fresh macOS 27.3 install, so what a new user sees there is unverified. | The first-run permission prompts and model downloads were tested only on machines that already had grants and caches, so they may behave differently on yours. |
| Dictating without Accessibility | It hasn't been tried with Accessibility off in the running app. | Try it in a throwaway field first. Without the access you normally paste with ⌘V yourself. |
| Password prompts | Some password prompts, such as `sudo` in a terminal, look like ordinary text to Mouthtype. What you say there can be pasted, copied, saved to History or passed to your script, and Send after inserting or a send phrase can send it. | Don't dictate passwords. |
| Screen lock during a take | Covered by tests, not with a real lock during a take. | Keep the screen unlocked until your text lands, and check History if it doesn't. |
| Long takes and long files | An hour-long take and a 2 hour file on Whisper haven't been run. | Try a shorter one first, and keep the original file. |
| Updating with files queued | A real update while files are queued hasn't been run. | Copy or save your transcripts and finish the list before updating. |
| Installer window | It hasn't been checked in dark mode. | Drag Mouthtype to Applications as usual. |
| Non-English speech | Dictation in languages other than English was checked with fixtures and synthetic voices, not by people speaking those languages on a Mac. Auto-detect's language picks weren't measured on real speech. | Expect more corrections outside English, most of all in the Beta languages. Pick the language yourself if Auto-detect guesses wrong. |
| Arabic, Catalan, Chinese, Hebrew, Indonesian, Korean, Malay, Norwegian, Turkish and Vietnamese (Beta) | Measured on read speech only (FLEURS), never in the app by a fluent speaker. They use the separate 1.6 GB Whisper Turbo model, with no live words. Chinese comes back in Simplified characters, and Chinese and Arabic often have no punctuation. Dictionary entries and snippets match whole words, so in Chinese they only match when spaces or punctuation set them off. | Expect corrections, and add punctuation yourself where it's missing. Cleanup is Basic only. |
| Japanese, Hindi and Tamil (Beta) | These languages were never checked by a fluent speaker or with a physical microphone. On recordings of read speech Japanese does well, but Hindi gets about a third of its words wrong and Tamil about 7 in 10. The Whisper Turbo model is a separate 1.6 GB download, and live words are unavailable while it is in use, including English takes in an Auto-detect set that contains these languages. | Expect more corrections than in the Parakeet languages. Cleanup is Basic only, and the download path hasn't been run on a fresh machine. |
| Send after inserting | The list in Settings > Advanced was checked with unit tests and offscreen renders only, never in a live app. | Try it in a throwaway chat before relying on it. Terminals can't confirm a paste, so when you add one Mouthtype uses the send shortcut after something reads the clipboard following the paste, and skips it if nothing does within 2 seconds. It can't tell who read it or whether the text landed, so a clipboard manager can trigger the send early. Other apps send only when Mouthtype can confirm the text landed. Neither has been tried in live apps yet. |
| Type instead of paste | Typing into the apps on the list was checked with unit tests and renders, never in a live app. Remote desktop and VM clients may type the wrong characters, because the keys carry a placeholder key code. | Try it in a throwaway field before relying on it, and use paste for remote clients. |
| Say a phrase at the end to send | The spoken send phrase was checked with unit tests, never in a live app. | Try it in a throwaway chat first. It sends only when Mouthtype can confirm the text landed, except in a terminal. Terminals can't confirm a paste, so Mouthtype uses the send shortcut after something reads the clipboard following the paste. It can't tell who read it, so a clipboard manager can trigger the send early. A read before the paste doesn't count, so the shortcut can also be skipped even though the terminal got the text. |
| New screens | The redrawn Settings, Setup and main window, the Models page, the test take, the Microphone page and the cleanup instructions were checked by renders and tests, not all by using them on a device. | They should work as described, but not every one has been run through on a Mac for this release. |
| Test microphone and file drop | The Test microphone row and dropping a file on Transcribe File were checked with unit tests and renders, not with a real microphone or a real drag. | Use the file picker if a drop doesn't register, and run the test row once before you rely on a new microphone. |
| Bluetooth and USB microphones | Not physically verified, including Keep Bluetooth mic ready and Lower under Quiet other audio. Microphone removal, reconnection and sleep are only lightly covered. | Built-in microphones are the tested path. Setup's microphone status can lag a recovered input until you return to the app and refresh it. |
| History playback | Play/Stop and capture/lifecycle behavior have automated coverage, but speaker output has not been verified on a device. | Missing or expired audio cannot be recreated by playback; text remains available. |
| Achievements | Trophy rules, the backfill and the toast are covered by tests and renders, and nobody has used the shelf or toast with VoiceOver on a Mac. | Trophies only count what is already on this Mac. Turn Achievements off in Settings > Mac if the toast gets in the way. |
| Support links | The menu bar and About panel links were checked in tests, not opened in a live default browser. | They should open GitHub Sponsors and the Donate page in your default browser. |
| Edit Selection by Voice | Automated tests cover the flow, but it was not run on a device after its final review fixes. | Check the preview before you accept. Nothing changes until you do. |
| Typing calibration | Scoring is covered by tests, and the Stats card has not been used with VoiceOver. | Your measured speed only affects the time-saved figure. |
| Speech recognition engine | FluidAudio 0.18.8 was compared with the earlier version on synthetic speech only. | Real recordings, especially long takes, can produce different results. |
| VoiceOver | Acceptance testing is deferred, including for the redrawn windows. | Controls have accessibility identifiers and render correctly offscreen, but that doesn't show they work with VoiceOver. |
| Update installation | Other macOS versions and fresh installs aren't verified. | Signed update checks are tested. An update from one release to the next was observed installing and relaunching on one Mac. |
| Automation links | Browser filtering depends on macOS identifying the sender. Coverage varies by browser. | Leave URL and command-line automation off if you don't use it. |
| Other apps | Other browsers, terminals and Electron apps need more testing. | TextEdit and Chrome have physical coverage. An unknown delivery status isn't proof the text failed to land. |

## Appearance

| Problem | Workaround |
| --- | --- |
| Clear Glass over a dark window on a light wallpaper can be hard to read. Glass picks clear or smoked from the wallpaper it measures, so a dark window behind it on a bright desktop can lower the contrast. | Switch Pill style on the Appearance page. Under Reduce Transparency, Glass is solid instead. |
| The Matrix padlock sprite is low-detail at its 9 px size. It's a pixel-art sprite. | Choose Pill size Large on the Appearance page for more room. |
| The Hi-Fi ears and 4 px gap were positioned by eye and haven't had a physical display check. | Use Classic if the spacing looks wrong on your display. |
| The Notch style's wing widths come from the notch measurements macOS reports, and the tab's top-flush placement under AppKit and its fallback in a scaled display mode (such as Scale to Fit Below Built-in Camera) were only checked with stubbed screen metrics. None of it has had a physical check on a notched Mac or after a display change. | Use another style if the tab doesn't line up with your notch. |
| The Hi-Fi card falls back to the Classic card for text its pixel font can't draw, including any accented letter. The font would drop the accent or show a question mark. | Nothing to do. The card shows your text in the Classic style instead, and the text is unchanged. |

## Paste with formatting

- It hasn't been tried in live apps yet. It was checked with tests on private clipboards and a text view inside the test.
- Only bold, italic, inline code, http, https and mailto links, headings, bulleted and numbered lists with one nested level, and line breaks are read. Tables, quotes, images, strikethrough, code blocks, HTML and backslash escapes paste as typed. So does a list nested two levels deep, a list with a blank line between items or numbers that don't count up by one, and `__one_word__`.
- Bold and italic don't carry across a line break.
- A symbol that could be part of what you said stays as typed, so some formatting is missed: a single `*` or `_` against Chinese or Japanese characters, code with no letter or digit in it, and emphasis whose brackets don't match. A link to a host name with no punycode form stays as typed too.
- Text written exactly like Markdown is still read as Markdown, so "dial *100*" loses its stars.
- Text over 20,000 bytes, about 3,500 English words, pastes plain.
- A field that only takes plain text gets a link's words without its address.
- Each app decides what to keep. Apps that take rich text (RTF) rather than HTML show inline code as ordinary text and headings as bold.
- In Mac apps that take rich text (RTF), the pasted text uses the font and size of the text by the cursor when the field reports them. An empty field, an empty line after large text (over 18 points), or a field that doesn't report its font gets Helvetica 12, and what you type next may keep it. Taking the app off the list stops that.
- No text color is pasted, so some dark text fields may show the pasted text in black. A field reports the color it's showing, not whether that changes with light and dark mode, and a fixed copy can turn unreadable. Taking the app off the list stops it.
- A paste with a numbered list isn't watched by Learn from my corrections, because an app that draws the list itself doesn't keep the numbers as text.
- An editor that turns a formatted paste back into Markdown, or rewrites it in some other way, can't be confirmed, so Send after inserting and the spoken send phrase don't send there.

## iCloud sync

These apply to a build that has [iCloud sync](SETTINGS.md#icloud-sync).

- It hasn't been tried against real iCloud. The tests use a stand-in.
- Changes aren't pushed to your other Macs. Each one picks them up the next time it syncs.
- A deleted item leaves an encrypted marker in iCloud, which still holds its name, such as the heard form or website, until you use **Delete from iCloud…**.
- Transforms from two Macs can end up with the same name, or more than 20 of them.
- The order of the apps and sites in a Style context isn't synced.

## Secure Input

- Secure Input safeguards depend on the destination's accessibility metadata. A missing subrole can still be accepted when the app reports an allowed text role without secure or protected markers and no lookup failed. Requiring a writable value or a caret range has not been validated as a stronger discriminator.
- Without Accessibility, Mouthtype normally copies your dictation for you to paste with ⌘V. It can't identify password fields in this mode, so don't dictate passwords. Secure Input at the start or end of a take, or a screen lock, can leave the text on a Copy card. An undetected password take can reach the shared clipboard and be saved if History is on.

## Recognition and cleanup

- Names and context-dependent words can be recognized wrongly. Check text before sending. Mouthtype doesn't read earlier chat messages to resolve them.
- Cleanup models don't paraphrase. Ambiguous names are still a gap, especially with Fast.
- Languages other than English get fewer cleanup rules. Fillers, spoken commands, counted lists, self-correction, number formatting and swearing removal are English only, and Fast cleanup uses Basic. Thorough covers German, Spanish, French, Italian, Portuguese, Dutch, Polish and Russian. The Whisper Turbo languages, such as Japanese, Hindi and Chinese, are supported in Beta with Basic cleanup; other Indian languages are not supported. See [languages](LANGUAGES.md).
- Linux is experimental and source-only, with no supported desktop release.

> [!WARNING]
> Long terminal pastes can lose text. Split pastes are off by default and are not proof of insertion.

## Linux

- **Accepted on one desk only.** The Linux client targets x86_64 Arch/Omarchy with Hyprland and PipeWire. The full flow (microphone takes, pill, paste delivery, file import and local cleanup) ran on one Arch/Omarchy desk. HiDPI, multi-monitor, other distros and other compositors haven't been tried, and automated tests use fake capture, fake engines and sockets.
- **Fast and Thorough cleanup are slower than on the Mac.** Basic is on by default. Fast (S1-mini) and Thorough (Qwen3 4B, not the Mac's Gemma) run on the CPU through a local llama.cpp server, after an explicit prepare step. Thorough took about 2.7 seconds for a short take on the maintainer's test machine and 38 seconds at 220 words, while its time budget is capped at 30 seconds, so long takes (roughly 140 words and up) are likely to time out and keep the Basic text. The Basic text is kept when a model times out, fails, or its output trips the guards that check for dropped negations, numbers and names. Those guards are heuristics and can miss a changed word.
- **Delivery is recovery-only until you choose otherwise.** The Omarchy plugin asks on first open whether to paste; typing is opt-in. Hyprland window identity doesn't show which field has focus or whether it's a password field, so there's no secure-field detection or insertion check, and a successful helper exit doesn't prove the text landed.
- **Paste restore is partial.** The earlier clipboard is put back only if it was text. If the clipboard holds an image or files, Mouthtype leaves it alone and keeps the text in recovery instead of pasting. A password manager's sensitive hint isn't carried over, and a slow target can read the restored text instead.
- **Raw hold bindings aren't ordered.** The hold examples in `hyprland.lua`, `hyprland-legacy.conf` and the client README launch separate press and release clients with no ordering, so a delayed press can start recording after the key is up. The Omarchy plugin's hold shortcut goes through its own ordered wrapper, and automated tests confirm a press delivered after its release never leaves a take recording, in every arrival order of rapid taps. Neither has been tested on real Hyprland hardware. Use toggle with the raw examples.
- **The pill can stall during delivery.** Delivery runs while the session holds its lock, so status and the pill can freeze for a few seconds during a paste, and up to 15 seconds if `wtype` hangs.
- **Imported files go through the system `ffmpeg`.** One WAV, AIFF or M4A file up to 10 minutes and 512 MB is accepted, with no cleanup pass. The content check also lets MP4-family containers through as M4A and decodes only their first audio stream.
- **No live word previews.**

For the evidence behind each item, see [release readiness](RELEASE-READINESS.md).
