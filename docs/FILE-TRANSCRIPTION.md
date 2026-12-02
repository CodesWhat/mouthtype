# Transcribe an audio file

Mouthtype can turn one audio file into a raw transcript using the speech model already loaded on your Mac. It doesn't record the microphone or upload your audio.

## Transcribe a file

1. Choose **Transcribe Audio File…** in Mouthtype's menu, or the **Transcribe a file…** button on Home. The window opens even when no Mouthtype window is up.
2. Choose one WAV, AIFF, M4A, MP3, CAF or FLAC file, or drop it on the window. If you drop several, Mouthtype takes the first. Drops are ignored while a transcription is running.
3. Wait for the status chip to finish. Mouthtype reads and resamples the file in small chunks and shows preparation, transcription and cancellation states.
4. Use **Copy** to put the transcript on the clipboard, or **Save…** to write a UTF-8 file. The save panel has a Format menu: Text, SRT or WebVTT. SRT and WebVTT are built from the speech model’s word timings (cues break at sentence ends, pauses over 0.6 s, 84 characters or 7 seconds) and are greyed out when the model gave no timings. Times are measured from the start of the file. Neither action runs automatically.

## Limits

| Limit | Value |
| --- | --- |
| Formats | WAV, AIFF, M4A, MP3, CAF, FLAC (audio only, no video files) |
| Length | Up to 10 minutes |
| Size | Up to 512 MB |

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
