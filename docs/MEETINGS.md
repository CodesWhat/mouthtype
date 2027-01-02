# Record a meeting

On Mac, Mouthtype can record a call or a meeting and give you a transcript that says who is talking. It records your microphone and everything the Mac plays into one file, and transcribes it on your Mac. Nothing is uploaded.

## Start and stop

1. Choose **Record Meeting…** in Mouthtype's menu.
2. Read the question and click **Record**. Make sure everyone knows they're being recorded. In some places they have to agree first. Mouthtype asks every time.
3. A small panel stays on screen with a red dot, the running time and a **Stop** button. It sits at the top right, on every Space and over full-screen apps, and you can drag it somewhere else. The menu bar icon shows the recording too.
4. Click **Stop**, or choose **Stop Meeting Recording** in the menu.

Only you can start a recording, from the menu. Links, scripts, the local API, MCP and Shortcuts can't.

## The transcript

The recording opens in [Transcribe File](FILE-TRANSCRIPTION.md), where speakers are identified automatically. Your saved **Identify speakers** choice stays as it was. The first time, Mouthtype downloads the 22 MB speaker model. Speakers are labelled "Speaker 1", "Speaker 2" and so on. If the model can't be downloaded or identifying speakers fails, you still get a plain transcript.

The transcript and its speakers are saved on your Mac, so they're still there after you quit.

Click **Name speakers** to put names on the speakers. A meeting's names are saved with its transcript as soon as you save them in that window.

## Open an earlier meeting

Choose **Meetings** in Mouthtype's menu. It lists your 10 newest recordings by the date and time they started. Picking one opens it in Transcribe File with its saved transcript and notes, without transcribing it again. One with no saved transcript is transcribed like a new recording. The menu item is there once you have a recording.

A recording from the meetings folder that you choose or drop into Transcribe File opens the same way. If a recording stopped by itself or is missing some audio, the note saying so is saved with its transcript.

If [Pause history](SETTINGS.md#advanced) is on at any point while you record, transcribe or make notes, Mouthtype keeps the recording and skips saving that result and any further changes to it. Resuming history before the work finishes doesn't change that. The same applies if you rename a speaker while history is paused. Any transcript and notes already saved stay on disk. Use **Copy** or **Save…** to keep new text yourself.

After a crash, Mouthtype can recover the audio and show a transcript without saving the text automatically. To save text again, run a fresh transcription with history on, or remove the unsaved meeting from the list and open it again. A meeting with saved text opens that version. **Keep text for** doesn't apply to meetings.

## Summary and action items

On a meeting's transcript, click **Make notes**. Mouthtype reads the transcript on your Mac and puts a summary and a list of action items above it. An action item names someone only when the transcript says who. Notes are never made unless you click.

- A long meeting is read in parts, and the window shows which step it's on. **Cancel** stops it.
- **Copy** and a text save include the notes above the transcript. SRT and WebVTT files stay as they are.
- Once there are notes, the button reads **Make notes again**, which replaces the old ones. If it fails or you cancel, the transcript and any earlier notes stay.
- Notes need the Thorough model, about 5.2 GB. If you don't have it, the button offers the download.
- Notes work in the languages Thorough does: English, Dutch, French, German, Italian, Polish, Portuguese, Russian and Spanish.
- A dictation or an edit you start while notes are being made goes first, and the notes carry on after it.

Notes use the names the speakers had when you made them. After a rename, **Make notes again** picks up the new names.

Read them before you rely on them, since the model can get things wrong or miss an action item. Notes are saved with the transcript. If a change to a meeting can't be saved, the meeting says so, and you can keep it with **Copy** or **Save…**.

Mouthtype asks before transcribing a meeting again if that would replace notes or speaker names. This includes names you’re still typing when you drop a changed recording into the window.

## Where the recordings and text are

Recordings are WAV files in `~/Library/Application Support/Mouthtype/meetings/audio/`, named for the date and time they started, like `Meeting 2026-12-29 at 11.05.23.wav`. Choose **Meetings > Show Meeting Recordings** in the menu to open the folder.

Each meeting's transcript and notes are in `~/Library/Application Support/Mouthtype/meetings/text/`, one JSON file named like its recording. They aren't synced, and no export, script, MCP client or the local API reads that folder.

A meeting stays on your Mac until you delete it. The audio age and size limits don't apply to meetings.

To delete one, open it from **Meetings**, or choose its recording in Transcribe File, and click **Delete meeting…**. That removes the recording, transcript and notes, and you can't undo it. **Remove** and **Clear finished** only take it off the list. **Clear finished** skips meetings while Mouthtype is making notes. **Clear history…** removes every meeting along with your history and takes them off that list. It removes every recording in the meetings folder and their text files, and leaves other files in the text folder alone. If you delete a recording in Finder, its text file stays until you clear history.

## Permissions

macOS asks for two:

- **Microphone**, for your voice.
- **System audio recording**, for what the Mac plays. You can change it under System Settings > Privacy & Security > Screen & System Audio Recording.

If the panel says there's no sound from this Mac while someone is talking, check the second one.

## Headphones help

On speakers, your microphone also picks up the other people, so their words arrive twice and speakers are harder to tell apart. Wear headphones when you can.

## Limits

- A recording stops by itself at 1:59 (one hour and 59 minutes). The panel warns you at 1:50.
- It also stops if the screen locks, the Mac goes to sleep, you switch users, the microphone changes, no audio arrives or the disk is nearly full. Mouthtype keeps what it recorded and says why it stopped. The Mac doesn't go to sleep on its own while a meeting records.
- It needs 500 MB of free disk space to start.
- Everything the Mac plays is recorded, including music and notification sounds. Mouthtype's own sounds are left out.
- If Mouthtype quits while recording, it saves the file first. If it crashes, the recording is finished the next time it opens.
- An update doesn't install while a meeting records.
