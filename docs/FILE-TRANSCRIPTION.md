# Transcribe an audio file

Mouthtype can turn audio and video files into raw transcripts using the speech model already loaded on your Mac. It doesn't record the microphone or upload your audio.

## Transcribe a file

1. Choose **Transcribe File…** in Mouthtype's menu, or the **Transcribe a file…** button on Home. The window opens even when no Mouthtype window is up.
2. Choose WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus, MP4, M4V or MOV files, or drop them on the window. Several files are transcribed one at a time, in order.
3. Wait for the status chip to finish. Mouthtype reads and resamples the file in small chunks and shows preparation, transcription and cancellation states.
4. Use **Copy** to put the transcript on the clipboard, or **Save…** to write a UTF-8 file. The save panel has a Format menu: Text, SRT or WebVTT. SRT and WebVTT are built from the speech model’s word timings (cues break at sentence ends, pauses over 0.6 s, 84 characters or 7 seconds) and are greyed out when the model gave no timings. Times are measured from the start of the file. Neither action runs automatically.

## Several files

With two or more files, the window lists them with a status for each. You can add more while one is running, by drop or with **Add files…**.

- **Picking a file.** The window shows the running file until you pick one. Click a row, or use the arrow keys, to see that file's transcript or error. Copy and Save act on the file shown.
- **Pause** lets the running file finish and then stops, so you can dictate. **Resume** carries on with the next waiting file.
- **Cancel** stops the running file and pauses the rest.
- **Failures.** A file that fails never stops the files after it. **Try again** puts a failed or cancelled file back in line, and so does adding it again. Adding a file that is waiting or running does nothing.
- **Running a done file again.** Change **Identify speakers**, then press **Run again** or add the file again. You can do the same without a change when the speaker step failed. Adding a done file also runs it again if it has changed on disk. Otherwise, adding it does nothing. A [meeting](MEETINGS.md) that's listed with a transcript is only selected when you add it again, unless its file has changed on disk. If the second run fails or you cancel it, the earlier transcript stays. If the transcript you have is unsaved, or the meeting has notes or is still making them, Mouthtype asks before it starts, because the new one replaces it.
- **Unsupported files** and folders in a drop are listed as Failed, with the reason.
- **Remove** (the × on a row) takes a file off the list, cancelling it first if it is running, and asks first if its transcript is unsaved. A single waiting file has no list, so it has a **Remove** button beside it. **Clear finished** leaves meetings on the list while Mouthtype is making notes. It asks before removing a finished transcript you haven't copied or saved. Neither touches anything on disk.
- **Save all…** appears once two or more transcripts are ready. Pick a folder and one format, and each transcript is written as the source file's name with `.txt`, `.srt` or `.vtt`. Nothing is overwritten: a name that is taken gets " 2", " 3" and so on. SRT and WebVTT skip files with no word timings and say which.
- **If Mouthtype is busy** with a dictation, voice edit, selected-text preview, recovery or update when the next file is due, the list pauses and says why. Press Resume when it's done.
- **If the speech model isn't ready**, the list pauses and the files keep waiting. Press Resume when it has loaded.

The list is kept while Mouthtype is running, and quitting clears it. A [meeting](MEETINGS.md)'s transcript and notes are saved on your Mac too, and open again from the **Meetings** menu.

## Unsaved transcripts

A transcript is unsaved from the moment its file finishes until you use **Copy**, **Save…** or **Save all…** on it. Selecting the text and copying it yourself doesn't count. A save that fails or that you cancel doesn't either, and nor does a file Save all skips. Naming speakers makes a transcript unsaved again. Running a file again makes its new transcript unsaved. A second run that fails or is cancelled changes nothing. A meeting's transcript, speaker names and notes count as saved once they're written to disk.

- **Running again** asks first when it would replace an unsaved transcript or a meeting's notes, whether you press **Run again** or **Try again** or add the file again. Cancel keeps the transcript you have, and so does closing the window. Mouthtype asks once for each file, after any other sheet has closed.
- **Quitting** asks first while there are unsaved transcripts, speaker names you've typed and not saved, notes still being made, waiting files or a file still being transcribed. A file you've already cancelled doesn't count. If another transcript finishes while the question is up, it asks once more. Cancel keeps Mouthtype open. This includes logging out and shutting down.
- **Installing an update.** While Mouthtype stays open, installation waits for running or queued files, for transcripts you haven't copied or saved, and for speaker names you've typed and not saved. If you confirm quitting, the queue, unsaved transcripts and typed names are lost and a pending update can install as Mouthtype closes, without reopening it. Once the list is clear, the install goes ahead by itself. Checking for and downloading updates aren't held up, and you can keep using the list in the meantime.

## From Terminal

With a matching build of the [command-line script and app](guides/automation.md), run `mouthtype transcribe recording.wav`. The script is in the source archive, not the app. It writes plain text unless you ask for another format. Add `--format srt` or `--format vtt` for subtitles, or `--format json` for structured output. Add `--speakers` to identify speakers for this file.

## Identify speakers

Turn on **Identify speakers** in the window to label who is talking. It is off by default and Mouthtype remembers your choice.

- **First use downloads a model.** The speaker model is about 22 MB and downloads once, with a progress bar in the file row. After that it works offline. If the download fails or you have no network, you get the plain transcript and a note saying why. To try again, keep the checkbox on and press **Run again**, or add the file again.
- **It runs on your Mac.** Mouthtype finds the speakers in the same decoded audio it transcribes, in the background. Nothing is uploaded.
- **How words get a speaker.** Each word goes to the speaker who is talking at the middle of that word. Words in a pause take the speaker before them. Neighboring words from the same speaker are merged into one turn, and speakers are numbered in the order they first talk.
- **What you see.** The transcript, Copy and the Text export show `Speaker 1:`, `Speaker 2:` and so on at each change of speaker, with a blank line between turns. In SRT, the first cue of each turn starts with the label. In WebVTT, every cue carries a `<v Speaker 1>` voice tag.
- **Word timings are needed.** If the speech model gave no word timings, or the words don't add up to the whole transcript, the transcript stays plain and says so.
- **Mistakes happen.** Speaker detection can mix up people with similar voices, miss short interruptions or split one person into two. It works best on clear audio with a few people taking turns.
- **Off means unchanged.** With the checkbox off, the text and every export are exactly what they were before.

The 2-hour and 4 GB limits apply as usual. The model comes from `FluidInference/speaker-diarization-coreml` at a pinned commit in `ModelPins`.

## Name speakers

When a transcript has speaker labels, **Name speakers** appears above it. It opens a sheet that lists each speaker with the first thing they said and a box for their name. Press **Save**, or <kbd>Command</kbd>+<kbd>Return</kbd>. <kbd>Escape</kbd> or **Cancel** closes it without changing anything.

- **Where names show.** The transcript, **Copy**, the Text, SRT and WebVTT saves and **Save all…** use them. The words and their timings stay as they were.
- **Saving again.** A transcript you had already copied or saved counts as unsaved once you name someone. Copy or save it again to get the names.
- **What a name can hold.** One line of up to 60 characters. Line breaks become spaces, and invisible characters and `< > { } \` are dropped, so a name can't break a subtitle file. The invisible joiners that Persian and Indic names and joined emoji are spelled with stay, between letters or emoji and at the end of a Malayalam chillu typed the older way. An empty box goes back to `Speaker 1`.
- **Input methods.** While you're still composing text, for example before picking a Japanese conversion, <kbd>Command</kbd>+<kbd>Return</kbd>, <kbd>Escape</kbd> and <kbd>Tab</kbd> go to the input method.
- **Same name twice.** Two speakers with the same name stay two speakers in the sheet, so you can tell them apart again later.
- **This transcript only.** Names aren't remembered for other files. A [meeting](MEETINGS.md)'s names are saved on your Mac with its transcript. For any other file, nothing is stored beyond the transcript in the window. Running the file again starts over with `Speaker 1`.
- **If the transcript changes** while the sheet is open, or the file is being transcribed again, the sheet says so and won't save. What you typed stays in the boxes.
- **Not in Terminal or automation.** `mouthtype transcribe`, the local API and MCP keep the numbered labels, and JSON output is the same as before.

## Limits

| Limit | Value |
| --- | --- |
| Audio | WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus (`.ogg` or `.opus`) |
| Video | MP4, M4V, MOV. Only the sound is read. |
| Length | Up to 2 hours |
| Size | Up to 4 GB. The limit is high because a video's size says little about its audio. |

WebM and Ogg Vorbis aren't supported. A video with no sound is refused with a message that says so.

## What you get

For the file shown, the window has its name, length and size with a status chip, then the full raw transcript with a word count and a RAW · NO CLEANUP tag. The text is selectable. Your original audio is preserved, and Mouthtype refuses to save the transcript over that source file.

## What it doesn't do

- It doesn't apply cleanup, saved spellings or phrase replacements.
- It doesn't paste into another app.
- It doesn't add to recent dictations.
- It doesn't change dictation statistics.

## While it runs

Cancel stops further work when the current recognition operation returns. A file that fails to import, or a run you cancel, never touches the transcripts of other files. A failure also says which file failed.

> [!NOTE]
> Closing the Transcribe File window also cancels the running file and pauses the rest. Finished transcripts are there when you reopen it. Closing or switching the Mouthtype window cancels nothing.

Dictation and saved-recording recovery wait while a file is running or cancelling, and through the whole list unless you pause it. Update installation waits longer, as described under Unsaved transcripts. Finish any dictation, selected-text editing or recovery before importing a file.
