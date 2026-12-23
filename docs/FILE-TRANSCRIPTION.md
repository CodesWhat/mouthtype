# Transcribe an audio file

Mouthtype can turn one audio or video file into a raw transcript using the speech model already loaded on your Mac. It doesn't record the microphone or upload your audio.

## Transcribe a file

1. Choose **Transcribe Audio File…** in Mouthtype's menu, or the **Transcribe a file…** button on Home. The window opens even when no Mouthtype window is up.
2. Choose one WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus, MP4, M4V or MOV file, or drop it on the window. If you drop several, Mouthtype takes the first. Drops are ignored while a transcription is running.
3. Wait for the status chip to finish. Mouthtype reads and resamples the file in small chunks and shows preparation, transcription and cancellation states.
4. Use **Copy** to put the transcript on the clipboard, or **Save…** to write a UTF-8 file. The save panel has a Format menu: Text, SRT or WebVTT. SRT and WebVTT are built from the speech model’s word timings (cues break at sentence ends, pauses over 0.6 s, 84 characters or 7 seconds) and are greyed out when the model gave no timings. Times are measured from the start of the file. Neither action runs automatically.

## From Terminal (unreleased)

With a matching build of the [command-line script and app](guides/automation.md), run `mouthtype transcribe recording.wav`. Add `--format srt` or `--format vtt` for subtitles, or `--format json` for structured output. Add `--speakers` to identify speakers for this file.

## Identify speakers

Turn on **Identify speakers** in the window to label who is talking. It is off by default and Mouthtype remembers your choice.

- **First use downloads a model.** The speaker model is about 22 MB and downloads once, with a progress bar in the file row. After that it works offline. If the download fails or you have no network, you get the plain transcript and a note saying why.
- **It runs on your Mac.** Mouthtype finds the speakers in the same decoded audio it transcribes, in the background. Nothing is uploaded.
- **How words get a speaker.** Each word goes to the speaker who is talking at the middle of that word. Words in a pause take the speaker before them. Neighboring words from the same speaker are merged into one turn, and speakers are numbered in the order they first talk.
- **What you see.** The transcript, Copy and the Text export show `Speaker 1:`, `Speaker 2:` and so on at each change of speaker, with a blank line between turns. In SRT, the first cue of each turn starts with the label. In WebVTT, every cue carries a `<v Speaker 1>` voice tag.
- **Word timings are needed.** If the speech model gave no word timings, or the words don't add up to the whole transcript, the transcript stays plain and says so.
- **Mistakes happen.** Speaker detection can mix up people with similar voices, miss short interruptions or split one person into two. It works best on clear audio with a few people taking turns.
- **Off means unchanged.** With the checkbox off, the text and every export are exactly what they were before.

The 2-hour and 4 GB limits apply as usual. The model comes from `FluidInference/speaker-diarization-coreml` at a pinned commit in `ModelPins`.

## Limits

| Limit | Value |
| --- | --- |
| Audio | WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus (`.ogg` or `.opus`) |
| Video | MP4, M4V, MOV. Only the sound is read. |
| Length | Up to 2 hours |
| Size | Up to 4 GB. The limit is high because a video's size says little about its audio. |

WebM and Ogg Vorbis aren't supported. A video with no sound is refused with a message that says so.

## What you get

The window shows the file's name, length and size with a status chip, then the full raw transcript with a word count and a RAW · NO CLEANUP tag. The text is selectable. Your original audio is preserved, and Mouthtype refuses to save the transcript over that source file.

## What it doesn't do

- It doesn't apply cleanup, saved spellings or phrase replacements.
- It doesn't paste into another app.
- It doesn't add to recent dictations.
- It doesn't change dictation statistics.

## While it runs

Cancel stops further work when the current recognition operation returns. A file that fails to import, or a run you cancel, leaves the previous transcript on screen. A failure also says which file failed.

> [!NOTE]
> Closing the Transcribe Audio File window also cancels a running import. Closing or switching the Mouthtype window does not; the transcript is there when you reopen it.

Dictation, saved-recording recovery and update installation wait until file transcription has finished or cancellation has settled. Finish any dictation or recovery before importing a file.
