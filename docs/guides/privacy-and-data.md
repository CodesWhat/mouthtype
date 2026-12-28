# Privacy and data

Mouthtype is built to keep your voice and text on your Mac. This page covers where things live and the few things that touch the network.

## What stays on your Mac

Recognition, cleanup, your history, your dictionary, your settings and your recordings. Automation URLs carry a command and a page name, never text or audio.

## Where the data lives

The data directory is `~/Library/Application Support/Mouthtype`.

| File | Holds |
| --- | --- |
| `mouthtype.sqlite` | Your history. |
| `audio/` | Recordings, next to the database. |
| `dictionary.json` | Your spellings. |
| `phrases.json` | Your transforms. |
| `dismissed-suggestions.json` | Dismissed suggestions. |

> [!WARNING]
> Don't delete the data folder when upgrading. Mouthtype doesn't encrypt its database, recordings or backups.

A history database saved by a newer Mouthtype is left untouched, and the app tells you to update.

Uninstalling the app doesn't remove the folder. Quit Mouthtype before you remove it, and delete the data folder only if you mean to erase it.

## Removing downloaded models

Downloaded models stay on your Mac after you uninstall, even with Homebrew's `--zap`. They can take up several gigabytes. To remove them, quit Mouthtype and delete the ones you have:

| Folder | Holds |
| --- | --- |
| `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3` | Parakeet speech recognition. |
| `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v2` | An English-only Parakeet model, if you picked it in **Run again…**. |
| `~/Library/Application Support/FluidAudio/Models/parakeet-ctc-110m-coreml` | Matching your saved spellings. |
| `~/Library/Application Support/FluidAudio/Models/silero-vad` | Speech detection. |
| `~/Library/Application Support/FluidAudio/Models/speaker-diarization` | Speaker labels. |
| `~/Documents/huggingface/models/argmaxinc/whisperkit-coreml` | Whisper speech recognition. |
| `~/Documents/huggingface/pinned-vocabularies` | Small text files Whisper needs. Older versions kept them in `~/Documents/huggingface/models/openai`. |
| `~/.cache/huggingface/hub/models--superwhisper--s1-mini` | The Fast cleanup model. |
| `~/.cache/huggingface/hub/models--mlx-community--gemma-4-e4b-it-4bit` | The Thorough cleanup model. |

> [!WARNING]
> Other apps can use these folders too. Don't delete a whole `huggingface` or `FluidAudio` folder unless you're sure nothing else needs it. An app that does will have to download its models again.

If you set `HF_HUB_CACHE` or `HF_HOME`, the cleanup models may be in that location instead of `~/.cache/huggingface/hub`.

## Retention

Text history is kept forever unless you choose a limit. Completed recordings are pruned by the rules under **Settings → Advanced → History and storage**.

- **Keep text for:** Forever (the default), 1 year, 90 days, 30 days, 7 days or 1 day. A take older than the limit loses its text, the text from before cleanup, its search entry, word timings, page title and website, and the words in its edit and correction records.
- The take itself stays as a row with its date, app and word counts, so Stats, streaks and trophies keep their totals. It no longer appears on Home, in search or in an export. An [imported take](#importing-history) counts in none of those, so its row is deleted.
- The limit applies at launch and again every six hours while Mouthtype is idle, the same pass that applies the audio limits. Picking a shorter limit clears text at the next pass, not at the moment you choose it, and cleared text can't be restored.
- Recordings aren't touched by this setting. They follow the audio limits below.

- Age: 1, 7, 14, 30 or 90 days, or No age limit.
- Size: 2 GB or 10 GB.
- Defaults are 90 days and 2 GB.
- Limits apply at launch and again every six hours while Mouthtype is idle, to completed recordings only. The text and word timings stay.
- Unfinished recordings, crash-recovery audio, failed takes and audio with no history row are exempt for their first 30 days, so they can use extra space.
- Removed audio can't be restored.

Details are in [saved audio](../AUDIO-RETENTION.md).

Takes from secure fields are never shown and never counted in stats. Audio you import with Transcribe Audio File stays where it is and isn't part of the archive.

## Importing history

**Settings → Advanced → History and storage → Import history** reads only the file you pick, on your Mac. Nothing is uploaded or written until you confirm the preview. An import adds text rows to your history: the text, the text from before cleanup, the time, the app's name and bundle ID when the file has them, and which app it came from. It adds no audio, window titles, website addresses, prompts, model names or settings, and imported takes don't count in Stats, streaks or trophies. **Keep text for** applies to them too: an imported take older than the limit is deleted outright, since there's nothing else to keep it for.

To take an import back out, choose **Remove imported history…** in the same place. It deletes only imported takes. **Clear History…** deletes them too, and you can delete a single one from Home. See [import history](../SETTINGS.md#import-history) for the files that can be read.

## Deleting a take

To remove several takes from Home, choose **Manage takes > Select takes**, check the ones you want to remove, then click **Delete selected** and confirm. Changing the search clears your selection. Takes being recovered or inserted stay in your history.

On Home, right-click the take, choose **Delete this take** and confirm on the row within three seconds. Delete is permanent: the text, the saved audio and the history row are removed, and the take's words leave Stats. Paste Last falls back to your previous take. A take that is being recovered can't be deleted until recovery finishes.

## Exporting history

**Manage takes > Export all history…** on Home writes every take that still has text to a Markdown file you choose, including the text from before cleanup. Nothing is uploaded. The file is plain text, so keep it as private as the database.

## Pausing history

**Pause History** in the menu, or **Settings → Advanced → History and storage → Pause history**, stops new takes from keeping anything they said. The take is still dictated and pasted. Its row keeps the word count, time and app so Stats, streaks and trophies count it, but not the text, the saved audio, the page title or the website. There is no Home entry, no search hit and no export for it, and Mouthtype doesn't offer to learn a spelling from it. A take interrupted while paused can't be recovered, because no audio was saved. Pause stays on, across launches, until you turn it off. It applies to the next take you start and leaves existing history alone. Paste Last Take still has the last text until you quit.

## Clearing history

**Settings → Advanced → History and storage → Clear History…** asks once, then removes the text and the saved audio of every take, including saved recordings that were never recovered. Your Stats, streaks and trophies keep their totals, because the word counts, days and apps behind them stay on a text-free row for each completed take. Failed and cancelled attempts are removed too, unless one used a saved phrase or gave you a remembered spelling. Those keep a row without text, because trophies count them. Clearing is permanent, and Paste Last has nothing to fall back to afterwards. It is refused while a dictation or recovery is running.

## What uses the network

- **Model downloads.** The speech model and detector on first launch, the optional Fast and Thorough cleanup models when you ask, and a roughly 100 MB extra model the first time you turn on Boost saved words (off by default). These need internet access.
- **Translation languages.** If you set up Translate a take, macOS downloads the language from Apple when you ask.
- **Website icons.** When you add a website to a Style list, Mouthtype asks that site, or its subdomains, for its home page and icon. The server sees ordinary request details, including your IP address and the `Mouthtype` User-Agent. Built-in sites make no icon requests.
- **Update checks.** On by default and switchable in Settings → Mac. They and update downloads go over HTTPS, include no transcripts or recordings, and anonymous system profiling is disabled. Installation is always your choice.

Ordinary request metadata is visible to the hosting providers, like any download.

Transcription, cleanup, Transform Selection and file transcription don't upload your audio or text.

## Secure fields

Mouthtype doesn't paste into a password field it can spot, and cleanup never reads text from one.

- If a take that didn't go into a field started or ended in that password field, there's nothing to copy. Mouthtype removes its saved text and audio.
- If the password field only got focus after you finished speaking, a card offers the text to copy, but it isn't saved in History.
- If macOS Secure Input blocks a paste and Mouthtype can't confirm a password field, the take is kept and you can copy it. Mouthtype doesn't get around Secure Input.
- Without Accessibility, Mouthtype can't tell which fields are password fields. While Secure Input is on it doesn't copy a take by itself. It saves the take as usual and offers it on a card. Otherwise your words are copied to the clipboard.

Some password prompts, such as `sudo` in a terminal, look like ordinary text to Mouthtype. What you say there can be pasted, copied, saved to History or passed to your script. Don't dictate passwords.

## Scripts and MCP clients

Mouthtype transcribes and cleans up on your Mac, but two things you set up yourself can receive your words, and may send them elsewhere:

- [Run a script](../AUTOMATION.md#run-a-script) gets your words if you turn **Include the text** on. It gets the app name either way. Mouthtype leaves both out when it spots a password field or can't rule one out, but the start event may already have named the app.
- A connected [MCP client](../AUTOMATION.md#local-mcp-server) gets your saved transcripts and file transcriptions.

**Pause History** only controls what Mouthtype saves. A script with **Include the text** on still gets your words while history is paused.

See [Troubleshooting](../TROUBLESHOOTING.md) for Secure Input problems.

## More

The [security reference](../SECURITY.md) lists the controls and their limits.
