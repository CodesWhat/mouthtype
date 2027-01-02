# Settings

Everything you can change in Mouthtype, page by page, in sidebar order.

> [!NOTE]
> The Mouthtype menu has **Settings…**. <kbd>Command</kbd>+<kbd>,</kbd> opens the same window while Mouthtype is active.

The Mouthtype window has six pages in the sidebar: **Home**, **Stats**, **Dictionary**, **Transforms**, **Style** and **Appearance**. A **Settings** row at the foot of the sidebar opens the Settings modal. The modal has General, Microphone, Mac, Health and Advanced pages.

The window opens at 1350 by 850, or smaller if your screen is, and resizes down to 900 by 620. To hide the sidebar, use the button beside the window's close, minimize and zoom buttons, press <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>S</kbd> or choose **View > Hide sidebar**. Mouthtype remembers the choice on this Mac.

**Search settings** at the top of the modal's sidebar finds settings on the modal's pages by name or description, whichever page they're on. It lists the ones that apply to your Mac, and doesn't search the Style or Appearance pages. Arrow keys move through the matches and <kbd>Return</kbd>, or a click, opens the page at that row. A search with no matches says so. <kbd>Escape</kbd> clears the search first, then closes Settings.

Turn on **Easy Reader** at the bottom of the Settings sidebar for larger text, more space between rows and stronger contrast. Mouthtype remembers the choice on this Mac. It only changes the Settings sheet.

**Open Mouthtype** in the menu opens Home. **Settings…** (<kbd>Command</kbd>+<kbd>,</kbd>) opens the modal on General.

## Defaults at a glance

| Setting | Default | Where |
| --- | --- | --- |
| Recording behavior | Hold to talk | Settings > General |
| Match keyboard | Off | Settings > General |
| Live words | Off | Settings > General |
| Quiet other audio | Mute (on from 0.4.0; stays Off if you turned it off before) | Settings > General |
| Show in Dock | While a window is open | Settings > Mac |
| Sync with iCloud | Off | Settings > Mac |
| Automatic update checks | On, with no prompt | Settings > Mac |
| Show trophies | On | Settings > Mac |
| Boost saved words | Off | Settings > Advanced |
| Code names from your editor | Off | Settings > Advanced |
| Names on screen | On (from 0.6.0; stays off if you turned it off before). Still does nothing until Boost saved words is on. Setup's Names model download turns both on | Settings > Advanced |
| Send after inserting | Off | Settings > Advanced |
| Type instead of paste | Off (no apps listed) | Settings > Advanced |
| Paste with formatting | Off (no apps listed) | Settings > Advanced |
| Say a phrase at the end to send | Off | Settings > Advanced |
| Run a script | No script, Include the text off | Settings > Advanced > Files and automation |
| Switch tone by voice | Off | Style > Cleanup |
| Tone shortcuts (Formal, Casual, Very casual) | Off | Style > Cleanup |
| Translate to, Translate shortcut | Not set, Off | Style > Cleanup |
| Identify speakers | Off | Transcribe File window |
| Override individual fonts | Off | Appearance |

## The menu

The daily menu is plain text, top to bottom. Pill style, text font, cleanup level, launch at login and the other settings aren't in the menu; they're in the Mouthtype window.

| Menu item | What it does |
| --- | --- |
| Open Mouthtype | Opens Home |
| Settings… | Opens the Settings modal on General |
| Language | Switches the dictation language: Auto-detect, the languages in your Auto-detect list, or the current choice. More Languages… opens Settings on General. Disabled while a take is recording or processing |
| Paste Last Take, Copy Last Take | Act on the latest take, with their global shortcuts |
| Recent Takes | Lists recent takes (shown when there are takes). Stats live inside it |
| Pause History | Checked while new takes keep no text or audio. Stats still count them. Stays on until you turn it off |
| Transform Selection | Clean up, Fix grammar, Make shorter, More formal, More casual, then any custom transforms you saved, then Edit Transforms… |
| Edit Selection by Voice | Records one spoken instruction for the selected text and shows the replacement to accept or cancel. Needs the Thorough model and Accessibility. See [transforms](guides/transforms.md#edit-selection-by-voice) |
| Edit Last Take by Voice | Put the cursor immediately after your most recent take or select its exact text. Review the edit before choosing **Accept**. |
| Draft by Voice | Click an empty text field, describe the draft and review it before choosing **Accept**. Both commands need Accessibility and the Thorough model. |
| Transcribe File… | Opens the Transcribe File window |
| Saved Recordings | Interrupted or failed recordings |
| Check for Updates… | Checks for a new version |
| How to Use Mouthtype… | Opens the how-to window with the quick start for your current shortcut |
| About Mouthtype, Quit | Standard app items |

A few items only appear when they apply:

- Retry Speech Model and Update Available… appear above Open Mouthtype only while they apply.
- Stop and Cancel appear during hands-free recording.
- Healthy model and permission lines stay out of the menu. An attention message opens Settings > Health when something needs repair.
- Recent items copy their full text and leave out takes discarded for a detected password field.
- When a take fails after its audio was saved, the pill message says where it went: "Audio saved. Recover it from Saved Recordings" when the take is listed there, or "Audio saved on this Mac" when it isn't. With no audio saved it says "Try again".

While the Mouthtype window is in front, the menu bar at the top of the screen also has File, Edit (Undo, Redo, Cut, Copy, Paste, Select All, Delete), Window (Minimize, Zoom, Bring All to Front) and Help (Mouthtype Help) menus.

VoiceOver reads the menu bar icon's state ("Mouthtype", "recording", "processing" or "needs attention"), announces pill error messages and reads the header of a delivery card when it appears. None of this has been checked with VoiceOver on a Mac (see [known limits](KNOWN-LIMITS.md)).

### Transcribe File

**Transcribe File…** in the menu opens the Transcribe File window. Home also has a Transcribe a file button. Choose or drop WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus, MP4, M4V or MOV files, which are transcribed one at a time, then explicitly Copy, Save or Save all (Text, SRT or WebVTT). Save all skips transcripts with no word timings when saving SRT or WebVTT.

> [!NOTE]
> Closing the Transcribe File window cancels the running file and pauses the rest. The Mouthtype window can close without affecting it.

See [file transcription](FILE-TRANSCRIPTION.md) for limits and cancellation behavior.

## Home

Home shows how to start a take with your own shortcut, then lists your recent dictations by day, newest first. It shows the newest 50 takes, and **Show older takes** adds 50 more each time. The page goes back to 50 when you close the window. **Transcribe a file…** is at the top.

Use **Search saved takes** to find a take by its words or app name. Use the menu beside it to pick a day, week, month or custom date range. You can also search with a question in English. See [Find an old take](USAGE.md#find-an-old-take).

Beside the list are your words this week and today, your streak and the time saved, the same numbers as Stats. In a narrow window they're one line under the heading. A number with nothing behind it isn't shown. With nothing to show, the card keeps its place and says why, such as before your first take.

When something needs repair, a line at the top says what, with a **Fix** button that opens Settings on Health. The reasons are the same ones Health shows: microphone or Accessibility access, the speech or cleanup model, the dictation input, saved spellings or phrases, and history that can't be opened, isn't saving or was reset after damage.

- Click the copy icon at the right of a take to put the text on the clipboard. A checkmark confirms the copy.
- To copy what the speech model heard, right-click the take and choose **Copy before cleanup**. This option appears only when the original text is available.
- Right-click a take with saved audio and choose **Run again…** to try another tone, cleanup level, language or model. New models download on first use. Your defaults stay the same and nothing gets pasted. You can copy the original and the latest rerun separately, even after the audio expires. Running again replaces only the latest rerun.
- If the audio is still saved, open the three-dot menu on the take and choose **Play**. **Stop** ends playback. You can play or recover a recording even if it has no transcript.
- To [delete a take](guides/privacy-and-data.md#deleting-a-take), right-click it, choose **Delete this take** and confirm within three seconds. To delete several, choose **Manage takes > Select takes**, check the takes, then click **Delete selected** and confirm.
- **Recover** in the same menu transcribes saved audio again. On a take without a transcript, the button also stays visible on the row. It is disabled while a dictation, recovery, file transcription or update is busy or the speech model isn't ready, and updates as that changes.
- **Manage takes > Export all history…** saves your whole history, not just the takes on screen, as one Markdown file. Takes are grouped under a heading per day, newest first, each with its time and app. An imported take names the app it came from. A take's text from before cleanup follows it under "Before cleanup:" when it differs, or on its own for a take interrupted before cleanup finished. Text sits in a fenced block so it can't change the file's headings. Takes discarded for a detected password field, takes with no text and takes whose text was cleared or has aged out aren't included.

New takes show up as they finish without reopening the window. Takes discarded for a detected password field never show. With no takes yet the page says so.

## Stats

Stats is built from the dictation log on this Mac (nothing extra is stored). It updates as takes finish while the page is open, never shows transcript text and leaves out takes discarded for a detected password field. With no takes yet the page says so.

| Panel | What it shows |
| --- | --- |
| Top | Estimated time saved (the time to type the same words at 40 words per minute or your previously saved speed, minus your speaking time), your talking time, and words today, this week (the last seven days) and all time, with the number of takes |
| Today's tape | Every take as a needle at its time of day, taller for more words, with a hollow needle for a take whose audio is saved but has no transcript |
| Speaking speed | Average speed in WPM, counted only for takes of at least 5 words and 3 seconds, with the peak and the typing speed used for comparison |
| Streak | The last 30 days. A streak is consecutive days with at least one take; the current streak carries through today until you miss a full day |
| Your day | Words by hour of the day over 30 days |
| High scores | Your fastest speaking, biggest day, longest streak and longest take, each with the day it was set. Ties go to the earliest |
| Trophies | 17 trophies to earn. If you already earned Honest Baseline, it stays on your shelf and counts toward your total. Most level up from bronze to silver, gold and full color; a few go straight to full color. Your three latest levels sit beside the high scores, and every trophy is at the bottom with its highest level, the day, and how far the next one is. Point at one, or Tab to it, to read what it's for |

**Show trophies** in Settings > Mac controls the shelf and trophy notifications. If you previously hid the shelf, Show trophies starts off. Turning it back on catches up quietly.

## General

**General** (Settings modal) contains the dictation shortcut, Recording behavior, Language, Match keyboard (its own switch, which starts each take in your keyboard's language when Mouthtype supports it) and Mouse button. While Language is Auto-detect, an Auto-detect languages menu picks which languages it chooses among. It starts as your Mac's preferred languages plus English, and a list you save replaces them. It also has Recording sounds, Live words and Quiet other audio. **Microphone** (its own page, right after General) holds the microphone picker, Refresh inputs and the priority list. **Mac** holds Launch at login, Show in Dock and the update settings. The cleanup level lives on the Style page (Cleanup tab).

### Shortcut and recording behavior

Changing the shortcut (here or from Health) opens the recorder as a sheet on the Mouthtype window. Dictation is paused while the sheet is open. Press <kbd>Escape</kbd>, or choose Cancel, to close it without changing anything. Escape is recorded as the shortcut only while it is waiting for a key.

Choose **Hold to talk** or **Press to toggle** under Recording behavior beside the shortcut.

- Hold is the default. Keep the shortcut down while speaking and release to finish.
- Toggle starts on one press, ignores release while you speak and finishes on the next press.
- Your chosen key stays the same.
- Caps Lock keeps its existing toggle behavior in either mode; its system state may also change.
- <kbd>Escape</kbd> cancels unless Escape itself is your chosen shortcut. Use Cancel Dictation in the menu in that case. Without Accessibility, <kbd>Escape</kbd> on its own still cancels when your shortcut is Escape with ⌘, ⌥ or ⌃.
- The pill and menu retain Stop and Cancel. Once the take is processing, clicking the pill cancels it. <kbd>Escape</kbd> cancels it too when Mouthtype has Accessibility access.

> [!NOTE]
> Changing behavior cancels an active recording instead of inserting it, and Settings says so under the row when it happens. If the listener cannot change mode, the previous mode remains saved and Settings shows the error.

Without Accessibility access, the shortcut still works when it's a key with ⌘, ⌥ or ⌃, or a function key alone, and the take is normally left on the clipboard for you to paste with ⌘V. Fn, Caps Lock and a modifier key by itself need the access, and the recorder won't save one without it. <kbd>Escape</kbd> cancels only while you're recording, and the mouse button and Space to lock are off until you allow access. **Start Dictation** in the menu starts a take either way.

### Mouse button

**Mouse button** (None, Middle, Back or Forward) sits under Recording behavior and is None by default. Pick a button and it dictates like the shortcut, in whichever recording behavior you chose.

- Hold mode: keep the button down while speaking and release to finish. A press shorter than the minimum hold is discarded.
- Toggle mode: click once to start and again to finish.
- It follows the same guards as the keyboard shortcut. A press made while a key or modifier is down is ignored, <kbd>Escape</kbd> cancels, and another key typed early in a hold discards it.
- While you hold one of them to dictate, the other is ignored. Either one stops a hands-free take, and a double-tap has to use the same one twice.
- While it is set, Mouthtype consumes only that button's presses, releases and drags, so the button no longer reaches other apps. Left and right clicks, scrolling and every other button are untouched, and with None nothing is listened to.
- It uses the Accessibility permission Mouthtype already needs for the shortcut. No new permission is requested.
- Changing the button cancels an active recording, and Settings says so under the row when it happens. If the listener cannot start, the previous choice remains saved and Settings shows the error.

### Microphone

Find this under Settings > Microphone. Choose **System Default** to follow macOS, or select a microphone for Mouthtype only. The explicit choice is remembered by its persistent device identity, so reconnecting it under a new runtime ID keeps the choice. This does not change the Mac's system input. Use Refresh inputs after connecting a device.

**Test microphone** records a few seconds with a live level bar, then shows what Mouthtype heard, or why it could not. It uses the same test take as Setup, is refused while a dictation is running or another feature holds the microphone, and pastes and saves nothing.

**Keep Bluetooth mic ready** is **Off** by default, with **For 1 minute** and **For 5 minutes** as the other choices. A Bluetooth headset switches to its microphone mode each time recording starts, which can cost the first words. With this on, the microphone keeps running for that long after you stop or cancel a take, and the next take uses it without starting it again. The time restarts when that take ends. If the microphone was failing or had stopped sending audio when a take ended, or hadn't sent any yet, it stops right away and the next take starts it again.

While it runs, macOS keeps showing the microphone indicator and headphone sound quality can drop. Mouthtype reads no audio between takes, and a take gets nothing captured before it began. It stops early if you turn the setting off or pick a time that has already passed, choose a different microphone, the device or its format changes or disconnects, the screen locks or sleeps, the Mac sleeps, you switch to another user or Mouthtype quits. It doesn't start again on its own. The row shows when a Bluetooth input is connected or the setting is on. Built-in, USB and other microphones aren't affected. This hasn't been checked on a real Bluetooth headset.

An unavailable saved microphone stays selected and visible. Reconnect it or explicitly select another input; Mouthtype does not silently record from a different microphone. An unreadable saved choice is retained until you explicitly choose a replacement.

Changing the setting applies to the next dictation and does not replace an active capture.

> [!NOTE]
> Physical device switching and Bluetooth acceptance remain unverified.

Choose **Priority list** in the microphone picker. Order connected inputs and separately choose whether System Default may be used when none are available. The first connected listed input is chosen at the start of a take. Fixed-device choices keep their explicit missing-input behavior. See [writing tools](WRITING-TOOLS.md) for limits.

> [!NOTE]
> System Default fallback stays enabled while the microphone priority list is empty. Add an input before turning fallback off.

### Live words

**Live words** is off by default and applies to the next recording. While recording, it shows provisional recognition above the pill without replacing the meter or Stop and Cancel.

- It uses recent audio and may change or omit earlier words.
- Only the ordinary full-take result is cleaned up and inserted once after stopping.
- Cancelling discards the preview.
- Preview text is never added to history or inserted into another app.
- The current Parakeet engine reuses loaded model weights; no additional model download is required.

Live words pause while the finished take is being transcribed.

Preview input is bounded to eight seconds of audio; that is not an eight-second processing deadline. The wait depends on model execution and hardware.

### Quiet other audio

**Settings > General > Quiet other audio** offers Off, Lower and Mute. Mute is the default from 0.4.0 (it stays Off if you turned it off before). Capture starts immediately.

- **Lower** turns the current output down to 20% of the volume it had when quieting started, then puts the earlier volume back. Where there is no main volume control, it lowers and restores each channel. Where there is no volume control at all, it mutes instead. An output that is muted or at zero is left alone.
- **Mute** mutes the current output and unmutes it afterwards. It doesn't change the volume. Outputs without a settable main mute are left unchanged and dictation continues.
- With recording sounds enabled, Mouthtype lets the start cue finish before quieting the current default output. It waits for the decoded cue duration and checks playback for at most one additional second; a cue that remains active skips quieting for that take.
- With sounds disabled there is no cue delay.
- Ending the recording cancels any pending quieting.
- On supported outputs it restores the same device after capture ends, including Stop, Escape, pause, a discarded tap, microphone interruption and capture failure.
- Transcription and delivery do not keep other audio quiet.
- Turning the option Off or normally quitting Mouthtype also restores the output.

A device that was already muted is left alone. If you or something else changes the volume during a take, or unmutes an output Mouthtype muted, Mouthtype leaves the output as it is. If you mute while the volume is lowered, the mute stays on and the earlier volume comes back under it. It checks the device UID again before restoring, rather than writing to an unrelated device that reused its numeric ID. Switching output during a recording can make the new output play at its normal level; Mouthtype only restores the original output. If a lowered output is disconnected before it can be restored, Mouthtype restores it at the start of your next take or the next launch, as long as its volume is still the one Mouthtype set.

> [!WARNING]
> A crash or force-quit cannot run normal restoration. Mouthtype records what it changed before changing it, and the next launch restores that output if it is still muted, or still at the lowered volume. A muted output that is gone at launch isn't retried, so check its mute yourself.

> [!NOTE]
> If you change the volume while recording, Mouthtype leaves your change alone when it can tell. This option does not pause media players or prevent call apps from hearing the microphone. Lower has not been checked on Bluetooth or USB outputs.

### Show in Dock

**Settings > Mac > Show in Dock** chooses when Mouthtype has a Dock icon. The menu bar icon stays in every mode.

| Mode | `dockIconMode` value | Behavior |
| --- | --- | --- |
| Never | `never` | Keeps Mouthtype out of the Dock, as before. |
| While a window is open (the default, including for existing users) | `whileWindowOpen` | Shows the Dock icon while the Mouthtype window, Transcribe File or Set Up Mouthtype is open, and drops it when the last one closes. A minimized window still counts. The Transform Selection panel never brings the icon up. Opening a window activates the app and keeps that window key; closing the last one doesn't take focus from the app in front. |
| Always | `always` | Keeps the icon in the Dock from launch. Clicking it with no window open opens the Mouthtype window, and the Dock menu has Open Mouthtype above the standard Quit. |

The choice applies as soon as you change it. A missing value means While a window is open. Mouthtype still launches as a menu bar app (`LSUIElement`) and switches at runtime.

### iCloud sync

**Settings > Mac > iCloud sync** keeps some of your libraries and settings the same on your Macs, through your own private iCloud database. It's off until you turn it on, and needs no Mouthtype account. The signed Mac release includes iCloud sync. Builds from source need an iCloud provisioning profile to show this section.

| Syncs | Stays on each Mac |
| --- | --- |
| Your spellings, phrases and custom transforms | History, transcripts, saved audio and recordings |
| App and website rules, and each context's tone, cleanup level, apps and sites | Stats and earned trophies |
| Your shortcuts and mouse button, recording behavior, dictation language and Auto-detect list, and Match keyboard | Dismissed suggestions and downloaded models |
| Cleanup settings and default tone, instructions for every app, Switch tone by voice and the translate target | The automation switch, Run a script and Include the text |
| Type instead of paste apps, Paste with formatting apps and split-paste terminals | The send shortcut, Send after inserting apps, and Say a phrase at the end to send and its phrases |
| Live words, Boost saved words, Learn from my corrections, Names on screen, Code names from your editor, recording sounds, Quiet other audio, Keep Bluetooth mic ready and Identify speakers | Microphone choice and priority, audio and history retention, Pause history and Remap Fn |
| Pill style, size, position and readout color, text fonts, Show in Dock, Easy Reader and Show trophies | Permissions, setup, the choice to go without Accessibility, a typing speed you measured earlier, the hidden sidebar, Launch at login, update checks and the sync switch itself |

Automatic sending stays on each Mac, so turning sync on never makes another Mac press Return by itself.

#### Turn it on

1. Sign each of your Macs in to the same iCloud account.
2. Turn on **Sync with iCloud** on each one.

The first sync on a Mac deletes nothing. It adds what iCloud has and sends what only this Mac has. Where both have the same spelling, phrase, rule or setting, iCloud's copy replaces the one on this Mac. Turn it on first on the Mac whose copy you want to keep.

After that, if two Macs changed the same thing, the newer change wins, and a change beats a delete. Mouthtype syncs a few seconds after you change something, when you switch to it, when your Mac wakes, every 30 minutes and when you click **Sync now**. Changes from your other Macs wait while you dictate, record a shortcut, transcribe a file or have an unsaved edit.

#### Turn it off

Turn off **Sync with iCloud**. What's on this Mac and what's in iCloud both stay. Mouthtype remembers what it last synced, so what you delete while sync is off is deleted from your other Macs after you turn it back on.

#### When a lot is deleted

If 10 or more of one kind of item are gone from a Mac, and that's at least half of them, that kind stops syncing and Mouthtype asks what to do:

- **Delete everywhere** deletes them from iCloud and your other Macs. Your other Macs don't ask again.
- **Put them back** brings back what iCloud has. A change of that kind that hadn't synced yet can lose to iCloud's copy.

Smaller deletes sync without asking.

#### A different iCloud account

If a Mac signs in to another iCloud account, it stops syncing and says so. Turn sync off and on again to start with the new account. The old account's data is left as it is.

#### Delete from iCloud

**Delete from iCloud…** asks first, then removes Mouthtype's data from iCloud and turns sync off on this Mac. Your other Macs turn it off when they next check and find the data gone. Nothing in the libraries or settings on any Mac is deleted. To start again, turn sync back on. A Mac that had sync off during the delete turns it off again the first time you turn it on. Turn it on once more.

If the deletion fails, sync stays off. Mouthtype keeps track of what it last synced so that turning sync back on can pick up edits you made on this Mac.

#### Macs on an older version

A Mac on an older Mouthtype that has sync leaves alone the kinds of item and settings it doesn't know. If the data in iCloud is in a format it can't read, it stops syncing and asks you to update. A version without sync doesn't take part.

#### Where it's kept

Your synced data is in the private database of your iCloud account. The contents of each item, including its name, are in a CloudKit [encrypted field](https://developer.apple.com/documentation/cloudkit/encrypting-user-data), which CloudKit encrypts with keys from your iCloud Keychain. Record names are scrambled with a key that's also kept in an encrypted field, so they don't show your words or app names. A format number isn't encrypted, and Apple can see how many records there are and when they change. Each Mac also keeps a copy of what it last synced in Mouthtype's [data folder](guides/privacy-and-data.md#where-the-data-lives).

For each message you can see, look in [iCloud sync troubleshooting](TROUBLESHOOTING.md#icloud-sync).

### Updates

Updates are in **Mac**, and **Check for Updates…** is also in the menu.

- Automatic checks are on by default without a prompt; turn them off in Mac.
- You choose when to download and install; automatic installation is disabled.
- Checks wait while dictation, recovery or file transcription is busy.
- While Mouthtype stays open, installation waits for running or queued files and for transcripts you haven't copied or saved. If you confirm quitting, the queue and unsaved transcripts are lost and a pending update can install as Mouthtype closes, without reopening it. Otherwise it goes ahead by itself once the list is clear, and checks and downloads aren't held up. See [unsaved transcripts](FILE-TRANSCRIPTION.md#unsaved-transcripts).
- Scheduled offers update the menu and Settings without raising a window. Choose Review update… in Settings (Update Available… at the top of the menu) when you are ready.
- If you agree to install while a take is running, installation waits for it and queued processing to finish, then pauses new recording and replay work until the update completes or is cancelled.
- Unconfigured source builds and diagnostic runs never start the updater.

**Mac** also holds Launch at login, which reports when macOS approval is still needed, and Show in Dock.

## Style

**Style** has five tabs: Personal messages, Work messages, Email, Other and Cleanup, with **Add an app or website** beside the title on the three tabs that keep a list. Each context tab shows four tone cards (Formal, Casual, Very casual, Excited) with the same sample dictation run through the real tone rules, and the characters the tone adds are highlighted.

Tone changes capitalization and ending punctuation. Formal removes or softens swearing at Basic, Fast and Thorough (Off bypasses cleanup): exclamations, emphasis and dismissals like "fuck off" are dropped, and swear nouns and verbs become a plain word ("asshole" becomes "jerk", "fucking around" becomes "messing around"). It does not otherwise authorize paraphrasing.

Excited ends a short message with an exclamation mark instead of a period, and Thorough also uses exclamation marks where you sound enthusiastic (English takes only). It never adds or changes a word.

**Switch tone by voice** on the Cleanup tab is off by default. With it on, a take that starts with "formal mode", "casual mode" or "very casual mode" and a pause is cleaned in that tone, and the phrase is cut from the text. The same tab has an optional shortcut for each of Formal, Casual and Very casual. One press starts a take in that tone and the next press ends it. Hold mode isn't supported for these, and a spoken tone phrase wins. Your saved tones don't change. See [usage](USAGE.md#choose-cleanup-strength-and-writing-style).

**Translate to** and **Translate shortcut** on the same tab are off by default. The shortcut can be Control+Option+T or Control+Option+Command+T, and needs a language chosen. One press starts a take whose cleaned text is translated before it's pasted, and the next press ends it. Ordinary takes and tone takes aren't translated. It uses Apple's translation on your Mac and needs a language download from Apple, which the Download button on that tab starts. With Auto-detect, the tab checks each language in your Auto-detect list and offers missing ones one at a time. If a translation can't be made, nothing is pasted and your original words are on a Copy card. Nothing is translated for a password field. Translation quality wasn't measured.

Cleanup Off bypasses the tone-detail switches under Settings > Advanced. If you already saved a custom tone, Style > Other keeps it until you choose a new default tone. Raw file actions use your Mac's default editor and preserve unreadable originals.

### Contexts

A context is a tone plus an optional cleanup level, applied to a list of apps and websites.

| Context | Starts with |
| --- | --- |
| Personal messages | Messages, WhatsApp, Telegram, Discord and Signal (Casual) |
| Work messages | Slack, Teams, linkedin.com and teams.microsoft.com |
| Email | Mail, Outlook, mail.google.com and outlook.office.com (Formal) |
| Other | No list. It is everything not listed elsewhere, its tone is the default tone, and it can hold a cleanup level |

Built-in entries say Built in and yours Added by you. Open the three-dot menu on a row to show its instructions or remove it. A dot marks a row with saved instructions. Apps show their real icons, and built-in apps that aren't installed are hidden from the lists. Choose **Add an app or website** to add one, which moves it out of any other context.

In an app row, **Default** follows the group. For a website, **Default** first checks the browser’s own rule. A Chrome tone rule can override the Email tone for Gmail, for example. Cleanup follows the same order independently.

**Cleanup here** overrides the cleanup level for the context (Same as everywhere, Off, Basic, Fast or Thorough). The Cleanup tab sets the global level and lists the contexts that override it. There, Fast and Thorough show their actual download/loading state. A rule can turn cleanup on for one context even when the global level is Off. A loaded cleanup model unloads after 10 minutes without use and reloads on the next take.

> [!NOTE]
> A level that needs a model that isn't installed runs as Basic, and the take records the level that actually ran. Dictations use Basic while the selected cleanup model is unavailable.

### Instructions

Free-text **Instructions** (500 characters at most) tell Thorough how text should read, for example "Keep it warm and short". The Cleanup tab holds the ones for every app and website. Choose **Show instructions** from the three-dot menu on an app or website row, including under Your own rules on the Other tab. An app or website with its own instructions uses those instead. **Save** keeps them and **Clear** removes them. Text you haven't saved stays when you switch tabs, rows or pages, and closing the window, quitting or removing the row asks before dropping it.

Each box has a **Start from...** menu with three ready-made instructions: Slack, Keep my wording and Code comments. Choosing one puts its text in the box for you to edit. Nothing is saved until you choose **Save**, same as typing. Each was checked against the same guard that checks your own instructions.

Instructions can change tone, wording style and formatting, never meaning. Names, numbers, dates, negations and the language stay as spoken, and a result that drifts from what you said is discarded for the Basic text. Fast ignores instructions because it isn't driven by a prompt. The tone cards don't preview instructions, since that would mean loading the model on the settings page.

### Icons in the lists

Apps show their real icon from the installed app, and a plain letter tile when the app isn't installed. Websites show their own favicon, with a globe until it loads or when the site has none. Mouthtype fetches a site's icon, straight from that site (its home page, then the icon it names, then `/favicon.ico`), and caches it in the Mac's Caches folder for 30 days. It fetches again after the cache expires, and retries a failed lookup after a day. No third-party icon service is used, and there's no setting for it. Only websites you add are contacted. Built-in sites keep the globe and make no request. An icon link or redirect can lead to a subdomain of the site, but nowhere else. The server sees ordinary request details, including your IP address and the `Mouthtype` User-Agent.

### Which rule wins

The app where recording starts determines the rule for that take. Resolution runs per field, tone and cleanup level each falling through on their own:

1. Your website rule for the longest matching domain.
2. Your app rule, including a rule for the browser.
3. The website’s context, then the app’s context.
4. Other, for cleanup only, when neither the website nor the app belongs to a context.
5. The global default.

Instructions resolve the same way: your website rule, then your app rule, then the instructions for everywhere. Contexts don't carry instructions.

A per-app browser rule applies to that browser, and a website rule can override it for a matching HTTP/HTTPS domain and subdomains when the focused window exposes its document URL. Missing URL support falls back; document URLs are not retained. See [writing tools](WRITING-TOOLS.md).

Rules you made before the redesign keep working unchanged as explicit overrides. A tone rule shows as Added by you under the context whose tone it matches, and a rule no context claims shows under Your own rules on the Other tab.

> [!NOTE]
> Unreadable saved rules are kept intact and cannot be overwritten from the editor; Reload retries after repair.

## Advanced

**Jump to…** stays at the top of Advanced as you scroll. Pick a section to go straight there. **Send after inserting** sends automatically in the apps you choose. **Send by voice** listens for your phrase in any app. You can use either one on its own.

- Boost saved words, Learn from my corrections, Code names from your editor and Names on screen. When Boost is off, saved switches that depend on it show **Inactive**. You can still change them.
- Remove fillers, Spoken commands and lists, Slash commands in coding apps (on by default; "slash research" types /research in terminals, editors and agent apps), Say an emoji by name (off by default; English only, "thumbs up emoji" types the character, see [spoken commands](SPOKEN-COMMANDS.md#emoji)), and Format numbers.
- Split long pastes per supported terminal. It starts off, applies to the chosen terminal's windows and does not identify the command-line program inside them.
- **Send shortcut** applies to both automatic and voice sends. Choose Return (the default), Command–Return or Control–Return. Changing the shortcut alone never turns on sending.
- Send after inserting, a list of apps that get the send shortcut after a dictation is pasted. The list starts empty, which is off everywhere. Add app… opens the app chooser, and the x on a row removes the app. Mouthtype uses the send shortcut only when the paste read-back confirms (except in terminals, below) the text landed in a text field it can read, you haven't typed or clicked since, no new recording has started, the take wasn't salvaged or recovered, and it's within two seconds. It skips the send when it detects a password field or Secure Input is on. Terminals (Terminal, iTerm2, Ghostty, WezTerm, Warp, kitty, Alacritty, Hyper and Orca) can't confirm a paste. When you add one, Mouthtype sends after something reads the clipboard, without knowing what did. See [send after inserting](USAGE.md#send-after-inserting) for what that means and when it's skipped. Other apps send only when Mouthtype can confirm the text landed; this hasn't been tried in live apps yet. Mouthtype turns on Electron apps' accessibility for listed apps when a recording starts, so it can confirm the paste.
- **Type instead of paste**, a list of apps where paste doesn't work, like some Chromium and Electron apps. Mouthtype types your dictation into them as key presses and never touches the clipboard. The list starts empty. See [usage](USAGE.md#type-instead-of-paste).
- **Paste with formatting**, a list of apps where Markdown in your text, like bold, links and lists, pastes as formatting. That includes Markdown you typed into a phrase. The list starts empty. Terminals and split pastes stay plain, and Type instead of paste wins if an app is on both lists. Rich text takes the font and size of the text by the cursor when the field reports them. Otherwise, as in an empty field or an empty line after large text, some Mac apps use Helvetica 12 and keep it for what you type next. Some dark text fields may show the text in black. Taking the app off the list stops both. See [usage](USAGE.md#paste-with-formatting).
- **Say a phrase at the end to send**, off by default. End a take with "send it" or "send message" (you can change the phrases) and Mouthtype cuts the phrase off, pastes the rest and uses the send shortcut, in any app. It follows the same checks as Send after inserting. In an app on the Type instead of paste list, Mouthtype still cuts the phrase but doesn't use the send shortcut, because it can't confirm typed text landed. See [usage](USAGE.md#say-a-phrase-at-the-end-to-send).
- Keep recordings for, **Keep text for** (Forever, 1 year, 90 days, 30 days, 7 days or 1 day; older takes lose their text but still count in Stats, and older imported takes are deleted), Dictionary file, and Remap Fn.
- **History and storage > Pause history** (also **Pause History** in the menu) stops new takes from keeping their text, audio and page details. Each take still leaves a row with its word count, time and app, so Stats, streaks and trophies keep counting. Takes made while paused don't appear on Home or in search, and Export leaves them out. It applies to the next take you start, stays on across launches until you turn it off, and doesn't touch history you already have. See [privacy and data](guides/privacy-and-data.md#pausing-history).
- While history is paused, **Resume history** on Home turns saving back on.
- **History and storage > Import history** brings in past takes from a VoiceInk history CSV, a FluidVoice backup or a TypeWhisper history JSON. You see what would be added before anything is saved. Audio isn't imported and imported takes don't count in Stats. See [import history](#import-history).
- **History and storage > Remove imported history…** shows once you've imported something. It deletes the imported takes after a confirmation and leaves your own.
- **History and storage > Clear history…** removes the text and saved audio of every take, and every meeting recording with its transcript and notes, after a confirmation. Stats, streaks and trophies keep their totals. Imported takes are deleted outright. See [privacy and data](guides/privacy-and-data.md#clearing-history).
- **Files and automation > Run a script** runs a script you pick when a recording starts, stops and finishes. **Choose…** picks the file and **Remove** clears it. **Include the text** is off by default, needs a script, and turns off again when you remove the script or choose another. Mouthtype doesn't wait for the script. If it can't run it, the row says so. The script can send what it gets elsewhere. Some terminal password prompts look like ordinary text, so don't dictate passwords. See [run a script](AUTOMATION.md#run-a-script).

### Import history

**Settings > Advanced > History and storage > Import history** reads one file that you pick:

| Choose | File | What it brings |
| --- | --- | --- |
| VoiceInk (CSV)… | A CSV from History → Export in VoiceInk, with the rows you selected there | The enhanced text, or the original when that's blank, the original as the text before cleanup, and the time |
| FluidVoice backup (JSON)… | A FluidVoice settings backup | Its dictation history: the processed and raw text, the time and the app name |
| TypeWhisper (JSON)… | A TypeWhisper history export, one record or several | The text, the raw text, the time, and the app's name and bundle ID |

The preview shows how many takes would be added, their date range, how many are already imported, the first few takes, and how many were left out and why. A take is left out when it has no text, its time can't be read or is in the future or before 2000, it's longer than 100,000 characters, or it's older than **Keep text for**. A row that can't be read is left out too and doesn't stop the rest. Files over 100 MB or with more than 100,000 takes are refused, and so is a JSON file holding more than 15 million values, where each named field counts as three and each item in a list as one. A FluidVoice backup with long lists of voice training numbers counts them too. Files need to be UTF-8.

Nothing is saved until you click **Import**, and a cancel or a failure leaves your history as it was. Importing the same file again adds nothing. **Pause history** doesn't stop an import.

You can pick a file and preview it at any time. **Import** and **Remove imported history…** wait until no dictation is recording, transcribing or being inserted, and you can't start a dictation while either is saving.

Audio, window titles, website addresses, prompts, model names and settings are never imported. Imported takes show on Home, in search and in **Export all history…**, marked with the app they came from. They don't count in Stats, streaks, trophies or speed, **Paste Last Take** skips them, and spelling suggestions don't read them. There's no saved audio, so they can't be played, recovered or run again.

Superwhisper, Wispr Flow, Handy, MacWhisper and Spokenly history isn't supported.

### Boost saved words

**Boost saved words** in Settings > Advanced is off by default. It makes the speech model favor the spellings in your dictionary, so a name you saved comes out right while recognizing instead of being fixed afterwards.

You can also turn it on from the Names model row on the Setup Models step, which turns on Names on screen too and uses the same download and status line.

The first time you turn it on, Mouthtype downloads an extra speech model of about 100 MB (Parakeet CTC 110M, CC BY 4.0, see the third-party notices). The line under the switch shows the download, then ready.

| Fact | Detail |
| --- | --- |
| Fallback | Until it is ready, and whenever it fails to download, load or answer within 1.5 seconds, dictation uses the ordinary transcript, so a take never fails because of it |
| Limit | Up to 200 saved spellings, starred ones first, with the heard forms you saved as aliases |
| How it works | Rescores the finished Parakeet transcript against the audio, so it is not live in the preview |
| Language | English only. The model is English, so it helps English names best, and it is skipped when a take can't be English |
| Timing | Replaced words keep the times of the words they replaced |
| History | The spellings applied to a take are saved with it in history |
| Switching off | Unloads the extra model |
| Whisper engines | Use the same switch as a prompt hint instead, with no extra download |

### Code names from your editor

**Code names from your editor** in Settings > Advanced is off by default and needs the boost above. While you dictate in VS Code, Cursor, Xcode or Terminal, iTerm2, Ghostty, kitty or WezTerm, it adds up to 40 file, folder and identifier names to the boost, after your saved spellings and inside the same 200-term limit. A name like `viewDidLoad` or `AppDelegate` is recognised instead of fixed afterwards.

Names come from three places:

- The window title (file and project).
- Identifiers around the cursor in the editor's text field (the same 300 characters before and 40 after that cleanup already reads).
- The git-tracked file names of the project in front.

Where the project comes from:

- For a terminal, the working directory of its foreground shell, read from the process list.
- For Xcode, the open document's folder.
- For VS Code and Cursor, the folder named in the title, used only when exactly one matching folder is found.

Names shorter than four letters and everyday words ("value", "item", "user") are dropped so they can't replace ordinary speech. The whole lookup has a 150 ms limit and uses whatever is ready when it ends.

Nothing is stored: the names live in memory for that one dictation, aren't logged, and are left out of the spellings saved with each take in history.

- Mouthtype doesn't read terminal screens or scrollback, other windows, or file contents.
- It doesn't switch on extra accessibility in the editor, and doesn't ask for Automation permission.
- Terminals give a folder only, never text.

> [!NOTE]
> Which of these an editor actually exposes over Accessibility varies, and is unverified for Cursor and VS Code until checked on a real install.

### Names on screen

**Names on screen** in Settings > Advanced is on by default (stays off if you turned it off) but needs the boost above, which is off by default, so it does nothing until you turn that on. In any app except a terminal, it reads up to 2000 characters of the focused text field around your cursor (1500 before, 500 after) and the window title, picks out capitalized names such as people and projects, and adds up to 30 of them to the boost for that one take. A name you were just reading in the message you're replying to comes out spelled right. The same names are also offered to project-name joining in Fast and Thorough cleanup.

- Names nearest the cursor come first, then the window title. Words that only start a sentence, everyday words ("Thanks", "Monday"), all-caps acronyms and words under four letters are dropped.
- The read has the same 150 ms limit as editor names. A field that answers late is skipped and the title alone is used, so recording never waits for it.
- Secure (password) fields and terminals are never read, and nothing is read while secure input is on.
- Slack, VS Code, Discord and other Electron apps hide their text from Accessibility until asked. With this switch on, Mouthtype sets the standard `AXManualAccessibility` flag on that app once, the first time you dictate in it. An app that doesn't support the flag ignores it. The first take in an app you've just opened may see no text yet, since the app builds it after the flag is set.
- Only Accessibility text is read: no screenshots, no other windows. Nothing is stored or logged, and the names are left out of the spellings saved with each take in history.

### Settings file

**Settings file** is the last pair of rows under Files and automation in Advanced, with **Export…** and **Import…**. Export writes one JSON file named `Mouthtype Settings YYYY-MM-DD.json`, so you can set up another Mac or keep a copy.

The file holds:

- Your shortcuts and mouse button, recording behavior, dictation language and Auto-detect list, and Match keyboard.
- Cleanup settings and default tone, app and website rules, contexts, Switch tone by voice and the translate target.
- The send shortcut and Send after inserting apps, Say a phrase at the end to send and its phrases, Type instead of paste apps, Paste with formatting apps and split-paste terminals.
- Live words, Boost saved words, Learn from my corrections, Names on screen, Code names from your editor, recording sounds, Quiet other audio, Keep Bluetooth mic ready and Identify speakers.
- Pill style, size, position and readout color, text fonts, Show in Dock, Easy Reader and Show trophies.
- Your dictionary, with stars, and your phrases.

These stay on this Mac:

| Stays on this Mac | Why |
| --- | --- |
| The automation switch | A file mustn't open the app to other programs. |
| Run a script and Include the text | A file mustn't choose a program for the app to run, or send your words to one. |
| Audio and history retention, Pause history | Importing them could delete history or stop saving it. |
| Remap Fn to hide the emoji picker | It changes the keyboard for the whole system. |
| Microphone choice and priority | It's this Mac's hardware. |
| Permissions, setup, earned trophies and saved typing speed | They belong to this Mac. |

An older file with a saved typing speed can still restore it. A file that hid the trophy shelf turns Show trophies off.

History, audio, transcripts, stats, device names and file paths are never in the file. Launch at login and update checks are macOS and updater settings, so they aren't in it either. The file does hold your instructions, app and website rules, dictionary and phrases as plain text, so treat it like any other document with that in it.

**Import…** shows what will happen before anything changes: the settings that will change, new spellings and phrases, ones you already have, and anything skipped. Nothing is applied until you click **Import**. The list shows every value in full, with invisible characters written out as `\u{...}` codes. A dictation shortcut on a letter or symbol key is named after what that key types on this Mac's keyboard layout, not by the name in the file. When the two differ, the preview shows the key code too. For apps, websites, contexts and phrases it says what gets added, removed or changed.

- Spellings and phrases are only added. If you already have the same heard form or phrase, yours is kept.
- A shortcut that clashes with another one is skipped and listed. So is a value that's the wrong type or out of range, including a dictation shortcut whose name doesn't match its key.
- If your dictation shortcut can't be changed, your other shortcuts stay as they were too.
- Settings this version of Mouthtype doesn't know are skipped and counted, so a file from a later version still imports.
- If the dictionary or phrases can't be saved, nothing is imported. In the rare case that new spellings can't be taken back out, Mouthtype says so.
- If something changes while the preview is open, Import shows the new list first.
- You can't import during a dictation, voice edit or recovery, while you're recording a new shortcut, or with an unsaved spelling, phrase or cleanup instructions.
- Mouthtype refuses a file that isn't a settings file, comes from a newer version, is over 5 MiB or has more than 5,000 spellings or phrases.

## Appearance

**Appearance** contains the pill style (Classic, Hi-Fi, Glass, Matrix, Minimal or Notch), Pill size, Pill position, a Hi-Fi readout color and text fonts. A live preview uses the app's actual pill drawing, with its pause button, over a Light or Dark swatch, and each style has a thumbnail drawn the same way, scaled to fit. Glass uses the system glass material and goes solid only under Reduce Transparency or when the material is unavailable.

Delivery cards are drawn for the chosen style and scale with Pill size; Hi-Fi has its own pixel-art card.

While a card is up, the pill doesn't repeat its message. VoiceOver still reads it. A card that closes by itself counts down with a ring around its close button, or with a segmented bar on Hi-Fi, and a failure shows a warning triangle by its title. A paused take reads "Paused" where the level meter was. Readout color is Amber, Cool white or Red and applies to Hi-Fi only.

### Pill size

Pill size is Automatic, Small, Standard or Large and applies to every style except Notch.

- Automatic chooses Large when the screen the pill appears on is at least 2000 pt wide and Standard otherwise.
- Small is the compact size, which used to be Standard (Hi-Fi at 146×32 pt).
- Standard draws everything at about 1.5 times the Small size (Hi-Fi at 219×48 pt). Cards are 336 pt wide.
- Large draws everything at about twice the Small size (Hi-Fi at 292×64 pt). Hi-Fi has separate pixel art for each size, so it stays sharp on any display.
- If you'd picked Standard before, you keep Standard, which is now bigger. Pick Small to get the old size back.
- Sizes are in points, so Automatic only adjusts proportion on large screens.
- A size change applies the next time the live pill appears, and the preview shows Automatic as Standard.

### Pill position

Pill position is Bottom (the default) or Top and applies to every style.

- Bottom is the bottom center of the screen the pointer is on, just above the Dock.
- Top is the top center of that screen, just under the menu bar and the notch area. A message grows downward from it, and a delivery card opens below the pill.
- A top pill never folds the delivery card into itself, so Matrix and Minimal show the card in a separate panel under the pill, as Classic does.
- A position change applies the next time the live pill appears. The Appearance preview always draws the pill at the bottom.

### Notch style

Notch is a black tab that sits flush with the top of the screen and grows out of the notch.

- The tab is the notch plus a wing on each side. The left wing holds the red recording lamp and the timer, and the right wing holds the level meter. A locked recording is wider and adds Cancel and Stop on the outer edges of the wings.
- While Mouthtype transcribes, three dots light in turn on the right wing. A message drops below the notch row and grows downward, and a delivery card opens below the tab in its own panel using the Classic card at the Standard size.
- The notch is measured on the screen the pointer is on, so the tab follows the pointer between displays. A screen with no notch, or a scaled display mode that hides it, gets the same tab at a 40 pt width flush with the top of the screen and reaching just below the menu bar, centered on the display. The scaled-mode fallback hasn't been checked on hardware (see [known limits](KNOWN-LIMITS.md)). The tab and its card stay on the display the take began on, even if the pointer moves.
- Pill size and Pill position don't apply. Both rows are grayed out while Notch is selected, and the pill is always at the top, sized to your notch.
- The tab is always black, so it reads the same over Light and Dark. Under Reduce Motion it fades in and out without resizing.
- The Appearance preview draws the tab inside the preview frame rather than flush with a screen edge.

### Controls by style

Only the controls that apply to the selected style show:

| Style | Controls |
| --- | --- |
| Classic, Glass, Matrix, Minimal | Pill size, Pill position, Text font and Override individual fonts |
| Hi-Fi | Pill size, Pill position and Readout color |
| Notch | Text font and Override individual fonts. Pill size and Pill position are grayed out |

A sample in the selected font shows under the font rows once you pick a font other than Default or turn overrides on; Hi-Fi's bitmap readouts keep their own artwork. Choose font opens the existing native font chooser for the same global text-font preference.

### Override individual fonts

**Override individual fonts** is below the text-font choice in Appearance. It starts off. Turn it on to reveal Heading, Body and Readout family choices, each with Use base font as its default.

| Role | Applies to |
| --- | --- |
| Heading | The card header and pill messages |
| Body | Transcripts, button labels and pill details |
| Readout | Numeric text |

Role sizes, weights and tabular figures are retained. These choices affect the Classic pill and delivery cards; Hi-Fi bitmap readouts keep their artwork.

- Turning overrides off hides the controls and keeps their saved choices.
- Changing the base font preserves the overrides.
- A saved family that is unavailable uses the base font without erasing its name.
- Choose Reset fonts to defaults to clear all overrides, turn them off and restore Default. Reset stays available for saved custom choices even with overrides off; the untouched Default view keeps it hidden.
- Existing global presets and custom families keep their previous behavior; Choose font edits the base family.
- The sample under the rows shows the active choices.

## Health

**Health** (Settings modal) holds Set up Mouthtype, the speech and cleanup model status, permissions, the shortcut listener and the Globe key conflict. It shows:

- Actual speech-model progress and retry.
- Cleanup download/cancel and fallback state.
- Microphone and Accessibility status with System Settings links.
- Shortcut-listener health.
- Speed: median speech, cleanup and insert times over your last 50 completed takes, once there are at least five. Takes discarded for a detected password field are left out, and only timings are read.
- The Globe conflict (Remap Fn is under Advanced). Custom shortcuts leave Fn behavior alone.

Secure Input is explained without bypassing it. File errors retain access to their raw files. Status refreshes when the menu opens, Settings activates or Refresh status is clicked; model progress and listener health update through the existing observable services.

## Dictionary

**Dictionary** (saved spellings) is a page in this window, with the same save, cancel and draft protection as before. A word groups every rule with the same written spelling, and New word and Edit word open as a sheet. The magnifier above the list opens search. Point at a spelling or phrase, or Tab to it, to reveal the trash button. For a custom transform, use the three-dot menu. After deleting one item, you have eight seconds to choose **Undo**. Leaving the page or deleting another item ends that offer. Mouthtype asks first if deleting would discard unsaved edits. Settings changes save immediately. <kbd>Command</kbd>+<kbd>W</kbd> closes the window.

Switching to another page, or closing the window, with an unsaved spelling or phrase asks first: **Keep Editing** stays on the page with your draft, **Discard** drops it. Suggestions are only looked up while Dictionary is showing.

### Import CSV

**Import CSV…** opens a sheet that previews a selected UTF-8 CSV before changing the library.

- The sheet shows a summary (new, already saved, errors) and a Row, Heard as, Write as, Result table with the first rows, every invalid row and an everyday-word warning under any row that has one, then a count of the remaining rows.
- Use a `name` header for names alone, or `heard,written` headers for exact aliases (either column order works). For example, `shawn,Sean` replaces the exact heard name with Sean.
- A name-only row saves that name as both the heard and written form; it does not guess pronunciations.
- Quoted commas, doubled quotes and multiline fields are supported.
- Files can contain up to 5,000 data rows and 1 MiB, with the same 128-character field limits as manual editing.

> [!NOTE]
> Import stays off, with the reason beside it, while any row is invalid. A conflicting alias or invalid row blocks the whole import until the CSV is fixed.

The preview shows new rows, already-saved aliases, repeated rows and errors. Every error and every everyday-word warning is listed. Identical aliases are skipped. **Import** adds only the previewed new spellings and preserves existing entries, their order and metadata. **Cancel** changes nothing. Save or cancel a dirty spelling draft first. If another writer changes the library after preview, cancel and choose the file again to review the current state.

### Import from another app

The **More…** menu next to Import CSV reads word lists from other dictation apps into the same preview, so nothing is overwritten and nothing changes until you confirm. It only reads the file you pick.

- **Wispr Flow (CSV).** Wispr Flow has no dictionary export. This reads the CSV layout its own bulk import takes: one word per row, or `misspelling,correction`, with no header row. Empty fields are dropped. A row with more than two filled columns is an error.
- **VoiceInk (JSON).** A VoiceInk dictionary export. Each vocabulary term saves as a name, and each source phrase of a replacement saves as a heard form for that replacement. A replacement with no text to write (empty, or only spaces and line breaks) is left out and counted.
- **FluidVoice (JSON).** The `FluidVoice_Dictionary_*.json` dictionary export. Each custom word saves as a name, and each source phrase of a replacement saves as a heard form. Mouthtype has no word weights, so a weighted word is imported without its weight. Mouthtype matches without case, so a case-sensitive replacement such as `US` to `United States` would also change "us". Those are left out, as are replacements with no text to write, and the preview says how many.
- **TypeWhisper (JSON).** The `dictionary-export.json` dictionary export. A term saves as a name and a correction saves as a heard form for its replacement. Entries that are off or are regular expressions are left out. So are corrections with no text to write and case-sensitive corrections, because Mouthtype matches without case. Terms aren't affected by the case setting. The preview says how many of each were left out.
- **Aqua Voice (TXT, CSV, JSON).** A dictionary or replacements file. In TXT, one word per line or `from<TAB>to`, and lines starting with `#` are comments. A word followed by a tab and nothing else is a plain word. In CSV, one column of words or two of `from,to`, with an optional `word`, `from,to` or `heard,written` header. In JSON, a list of words or of `{"from", "to"}` objects, on its own or as the only list inside an object. A replacement with no text to write is left out and counted. Aqua doesn't document what surrounds the list, so other shapes are refused.
- **Word List (TXT).** One word or phrase per line, each saved as a name. It works for OpenWhispr's `dictionary.txt` and any other plain list. CSV and TSV files are refused. Use Import CSV for those.
- Superwhisper, Handy, MacWhisper and Spokenly files aren't supported.

Text and JSON files from FluidVoice, TypeWhisper, Aqua Voice and word lists must be UTF-8, with or without a byte order mark. Blank lines in text files are skipped.

The preview, duplicate handling and limits are the same as Import CSV. Rows already saved are skipped. In every import on this list, a name that differs only in capitals from a saved spelling, or from an earlier name in the file, is skipped too, so the saved or earlier one stays. If the file itself corrects a name's capitals, such as `kubernetes` to `Kubernetes`, the correction is imported in place of the name. A skipped name still counts, so a row that gives the same heard phrase a different spelling blocks the import. A heard phrase that is saved with a different spelling blocks the import until the file is fixed.

### Export

**More… > Export dictionary as CSV…** saves every spelling as `heard,written`, one row per heard form, the same headers Import CSV reads. Importing that file into an empty Dictionary restores the same spellings. Starred state is not part of the CSV.

Phrases has **Export CSV…**, which saves `trigger,expansion` with multiline expansions quoted. Phrases can be exported but not imported.

### Suggestions

**Suggestions** sits at the top of Dictionary. Mouthtype looks at your last 1,000 takes (secure-field, imported and translated takes are left out) and your saved spellings, and offers:

- Names it keeps mishearing.
- Lowercase names and brands.
- Split compounds like "dry doc" for Drydock.
- Saved spellings that backfire: an everyday word like "win" that rewrites to a name, or a rule that has matched nothing in a long history.

While you have no words yet and there's nothing to offer, it shows one line saying so. Each suggestion shows what it would save, and **Examples** with how many times it was heard and short fragments of the takes.

- **Add** saves it through the same path as New Spelling (a hazard shows **Remove** instead and deletes the rule), and a brief **Undo** appears under the list.
- **Dismiss** is remembered in `dismissed-suggestions.json` next to `dictionary.json`, and the suggestion only comes back if its count doubles.
- Weaker guesses sit under **Maybe**.
- Everyday words are never offered as something you said.
- Add and Remove are unavailable while a spelling draft has unsaved changes.

## Transforms

**Transforms** (phrases) is a page in this window with three tabs, **When you say**, **On selected text** and **Your transforms**, and the same save, cancel and draft protection as Dictionary. See the Dictionary section for the unsaved-draft prompt. For the Transform Selection panel, see [writing tools](WRITING-TOOLS.md).

**Edit by voice shortcut** on the **On selected text** tab sets an optional global shortcut for Edit Selection by Voice: Off (the default), ⌃⌥E or ⌃⌥⌘E. The same command is in the menu. It records an instruction up to 20 seconds, works on up to 8,000 selected characters and uses the Thorough model. See [transforms](guides/transforms.md#edit-selection-by-voice).

**Your transforms** is the tab for custom transforms. **New transform** opens a sheet with a name (up to 40 characters) and an instruction (up to 500), for example "Turn this into a bullet list." Up to 20 can be saved, names can't repeat or reuse a built-in name, and Save, Cancel and Delete work like the phrase sheet. They're stored in `custom-transforms.json` next to `phrases.json`. A file that doesn't parse is reported on the tab and never overwritten. The four built-in transforms can't be edited or removed.

## First-run setup

On the first ordinary launch with missing Microphone or Accessibility access, **Set Up Mouthtype** opens once. Permission requests follow the setup buttons.

- Closing it or choosing Set up later does not mark the app ready, and relaunching does not repeat the window or automatically ask for permissions.
- Existing users with both grants do not get an upgrade window.
- Reopen it from **Settings > Health > Set up Mouthtype**. A permission attention item in the menu also opens setup.

The Accessibility step has **Continue without it**. It saves that choice, so Setup no longer stops there, and Mouthtype normally copies your dictation for you to paste with ⌘V. Voice editing, Transform Selection, website style rules, learned corrections and nearby-text hints stay off. It can't identify password fields in this mode, so don't dictate passwords. Secure Input at the start or end of a take, or a screen lock, can leave the text on a Copy card. An undetected password take can reach the shared clipboard and be saved if History is on. The menu line and Health then read "Copies your words · Accessibility adds pasting", and nothing flags the missing access while your shortcut is listening. Allowing Accessibility ends the choice, so losing it later is reported as a problem again. The choice isn't part of exported settings.

With Fn, Caps Lock or a modifier key by itself, the shortcut check asks for another key: one with ⌘, ⌥ or ⌃, or a function key.

Setup opens in a window the size of the Mouthtype window and goes one step at a time: Welcome, Microphone, Accessibility, a microphone check, the speech model, a shortcut check, a test take and its result, the optional models and Done. **Back** goes back one step and never undoes a permission, download or setting. The button that moves you on depends on the step. A step that needs something (Microphone access, Accessibility or your choice to go on without it, the speech model or a working shortcut) keeps later steps from showing until it has it, and losing it takes you back there. A permission granted while its step is showing moves on by itself. **Set up later** is on every step but the last. Welcome shows on a first run and when you open Setup from Settings. A permission item in the menu opens it at the step that's missing. No permission is requested merely by moving between steps.

The **microphone check** shows the live input level and names the microphone. Nothing is recorded, saved or pasted, and it stops when you leave the step or the window, or the Mac sleeps or locks. **Microphone settings…** opens Settings > Microphone.

The **shortcut check** lights the key when you press your shortcut and turns Continue on. While that step is showing, the press starts no dictation. Other steps and other windows behave normally.

The **Models** step lists every model download in one place, each as the same row: name and size, one line on why you'd want it, and its state (Ready, a Download button, or a progress bar). Speech model is required and shows its status there. Fast cleanup, Thorough cleanup and Names model are optional: **Download** starts the same download as in Settings, **Cancel** stops a cleanup download, and **Continue** skips whatever you left alone. Optional downloads keep going in the background if you close setup. Names model is the Boost saved words model of about 100 MB (see Boost saved words in Settings > Advanced). Its Download button turns on Boost saved words and Names on screen, exactly as the switches in Settings > Advanced do, then shows the same progress and ready line. Nothing here touches settings unless you press that button, and the Models step shows up again each time you reopen setup.

The **test take** step is optional: **Try a test take** records until you press Stop (at most 15 seconds), shows the transcript, and if nothing was heard shows the input's peak level and names the microphone. It never pastes, never touches the clipboard and saves no transcript or audio. If nothing came in, it says so and links to Sound settings. It won't start while a dictation is running.

After a take that heard speech, the next step says how fast you spoke next to typing, using the same typing speed, word count and speaking time as Stats, rounded down. A take under five words or three seconds of speech is too short to measure, and it compares only when you spoke at least 10% faster than typing, using your measured typing speed or an average one. Otherwise it shows the text. **Try again** goes back to the test take. The result isn't saved and doesn't count toward Stats, streaks or trophies. Skipping the test take goes straight to the models.

Setup shows real speech download/preparation/warm-up status and a retry after failure. The speech engine's existing download is reused.

Ready to dictate requires:

- Microphone authorization and preparation.
- Accessibility, or your choice to go on without it.
- An active shortcut listener.
- No unresolved Fn/Globe conflict.
- A warmed speech engine.

> [!NOTE]
> Secure Input keeps setup unready. The hint follows the saved shortcut and Hold/Toggle behavior. Fast/Thorough cleanup can still be preparing; Basic is used until its model is available.

Refresh status or return from System Settings to recheck permissions. A denied permission links to its System Settings pane. An authorized microphone that could not prepare can be retried. Change shortcut opens Settings > Health for the existing shortcut, Fn remapping and keyboard controls. Diagnostic command-line probes retain their previous permission behavior and do not show or consume first-run setup.

Saved Recordings loads on demand in pages; older saved audio remains reachable.

> [!TIP]
> Use Download to repair an incomplete cleanup-model cache.

See [writing tools](WRITING-TOOLS.md) for website tone, selected-text cleanup and microphone priorities.
