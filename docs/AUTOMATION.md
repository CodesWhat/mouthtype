# Automation

Use `mouthtype://` links to control the Mac app. The `mouthtype` command also supports local file transcription, an opt-in MCP server over stdio and an opt-in [local API](#local-api). The Mouthtype app never opens a port. Only `mouthtype serve` listens on one, on 127.0.0.1, while you run it.

Mouthtype can also [run your own script](#run-a-script) when you dictate.

## Turn it on

> [!WARNING]
> Verbs that record, copy or insert are off until you opt in, because any web page can open a `mouthtype://` link.

Opening a page works without the switch. Start, Toggle, Copy Last and Paste Last links are ignored when opened from a web browser. Apps that embed web content, like Electron apps and in-app browsers, aren't detected, so only enable automation if you trust the apps you click links in. If you have an unsaved spelling or phrase, the window asks before leaving that page.

```sh
defaults write com.codeswhat.mouthtype automationEnabled -bool true
```

Turn it off with `defaults delete com.codeswhat.mouthtype automationEnabled`. A refused URL does nothing, shows "Automation is off" in the pill and is logged (Console, subsystem `com.codeswhat.mouthtype`, category `app`).

## Local MCP server

Only connect a client you trust with your transcripts and local audio. The client receives tool results and may pass them to a remote model. It can also add saved spellings. The server has no HTTP endpoint.

Enable automation as shown above. Set your MCP client’s command to the absolute path of `scripts/mouthtype` and its arguments to `["mcp"]`. Alternatively, use `/Applications/Mouthtype.app/Contents/MacOS/Mouthtype` with the same argument. The client starts the process and closes its input to stop it. When automation is off, the server refuses initialization, listing and calls. Reconnect after re-enabling it.

| Tool | Arguments | Result |
| --- | --- | --- |
| `search_history` | `query` | Up to 20 matching transcripts, newest first |
| `last_take` | None | Latest dictated transcript still saved in History, even if it didn't paste |
| `add_spelling` | `heard`, `written` | Adds a spelling without replacing an existing one |
| `transcribe_file` | `path` | Transcribes a local audio or video file by absolute path without saving it in history |

Takes discarded for detected password fields are excluded. File transcription uses the same limits and language setting as `mouthtype transcribe`. It can download a missing speech model.

The server keeps answering while a file is transcribed. Files are transcribed one at a time, in the order requested. A `notifications/cancelled` message cancels a running or waiting transcription, and no response is sent for it.

A long file takes a while, so the server sends MCP progress notifications every 10 seconds to a client that asks for them, from the request until its reply, including while the file waits its turn. A client with a fixed request timeout may need a longer one.

## Local API

`mouthtype serve` is a transcription API in OpenAI's format for programs on this Mac. It runs in the foreground until you press Ctrl-C or close the terminal, and listens on 127.0.0.1 only. There's no option for another address.

Enable automation as shown above. Then run it:

```sh
mouthtype serve
mouthtype serve --port 9000
```

It prints where it listens and a key made for this run, on standard error:

```
Listening on http://127.0.0.1:8787/v1. Press Ctrl-C to stop.
API key for this run: <64 characters>
```

Every request needs that key. To use the same one each time, set `MOUTHTYPE_API_KEY` to at least 16 characters with no spaces. There's no command-line option for the key, because other programs can read a command's arguments.

With `curl`, and `MOUTHTYPE_API_KEY` set in both terminals:

```sh
curl http://127.0.0.1:8787/v1/audio/transcriptions \
  -H "Authorization: Bearer $MOUTHTYPE_API_KEY" \
  -F file=@recording.wav -F model=mouthtype -F response_format=srt
```

With the `openai` Python package:

```python
import os
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8787/v1", api_key=os.environ["MOUTHTYPE_API_KEY"])
with open("recording.wav", "rb") as audio:
    print(client.audio.transcriptions.create(model="mouthtype", file=audio).text)
```

Use `127.0.0.1` in the base URL. `localhost` is accepted, but some programs try it over IPv6 first, where this server doesn't listen.

### Requests

| Request | Result |
| --- | --- |
| `POST /v1/audio/transcriptions` | Transcribes the uploaded file. The body is `multipart/form-data` |
| `GET /v1/models` | Lists one model, the one your dictation language uses |

| Field | What Mouthtype does with it |
| --- | --- |
| `file` | Required. The same [types and limits](FILE-TRANSCRIPTION.md#limits) as in the app, and the file name has to end in one of them |
| `model` | Required, because OpenAI clients send it. Any value is accepted and ignored. Mouthtype uses the model you chose |
| `language` | A two letter code Mouthtype supports, such as `de`. Norwegian is `no` or `nb`. Left out, your dictation language applies |
| `response_format` | `json` (default), `text`, `srt`, `vtt` or `verbose_json` |
| `timestamp_granularities[]` | `segment` or `word`, with `verbose_json` only |
| `stream` | `true` is refused. Streaming isn't supported |
| `prompt`, `temperature`, `include`, `chunking_strategy` | Accepted and ignored, as is any other field |

`verbose_json` holds `task`, `language`, `duration`, `text` and `segments`, plus `words` when you ask for `word`. Segments are always there and hold `id`, `start`, `end` and `text` only. Mouthtype doesn't have OpenAI's other segment fields.

`srt` and `vtt` need word timings, so a file with no speech gets a `400` for those two.

Errors use OpenAI's shape, `{"error":{"message","type","param","code"}}`.

### How it behaves

- It loads its own copy of the speech model, separate from the app, as the MCP server and `mouthtype transcribe` do. That takes memory of its own, and a first run can download the model. The model stays loaded until the language calls for another one.
- One file is transcribed at a time, in the order the uploads finish. A client that disconnects cancels its own file. A client that closes its sending side counts as disconnected, so keep the connection open until the answer arrives.
- The automation switch is read on every request. With it off, requests are refused and results already being worked on are withheld.
- An upload is written to a private temporary folder as it arrives and deleted when the request ends, also after an error, a disconnect, Ctrl-C or SIGTERM. Anything a crash left behind is removed at the next start, unless the old run's process ID is in use again by then. Each upload can be as large as the file limit, so 8 at once can use up to 8 times that on disk.
- Nothing goes in History, and no text, file name or audio is logged.
- Up to 8 requests with the key can be open at once, `GET /v1/models` included. The next one gets `503`, or is dropped if many connections are waiting. Each connection closes after its answer.
- Connections that haven't shown the key don't count toward those 8. Up to 1,024 of them are held, and a full set drops one to take the next. `serve` raises its open file limit to fit them, and holds fewer if macOS won't allow it. Headers have 5 seconds to arrive, and an upload that stops moving for 30 seconds is dropped.
- Uploads need a `Content-Length`. Chunked uploads get `411`.
- Requests with an `Origin` header, or with a `Host` other than `127.0.0.1` or `localhost` with this port, are refused. Web pages can't use this API.
- If the port is taken, it says so and exits with 1. It does the same if it stops listening later.

## Foot pedals and macro keys

A pedal or macro key can dictate without the automation switch. Set it to send F13 to F18 or F20 in its own software, then choose that key under Settings > General > [Pedal or key](SETTINGS.md#pedal-or-key). You can hold it, double-tap it or use it as a toggle. A tool that can only open a URL can use `mouthtype://toggle`, which is hands-free only.

## URLs

| URL | What it does | Same as |
| --- | --- | --- |
| `mouthtype://start` | Starts a hands-free recording. Ignored if one is running. | The toggle shortcut, first press |
| `mouthtype://stop` | Stops a hands-free recording and delivers it. | Stop Dictation in the menu |
| `mouthtype://toggle` | Stops a hands-free recording, or starts one when idle. | The toggle shortcut |
| `mouthtype://cancel` | Cancels a hands-free recording. | Cancel Dictation in the menu |
| `mouthtype://copy-last` | Copies the latest take, even if it didn't paste. | Copy Last Take in the menu |
| `mouthtype://paste-last` | Pastes the latest take. | Paste Last Take in the menu |
| `mouthtype://open?page=<page>` | Shows that page in the Mouthtype window. `settings` or no page shows the window on whatever page it's on. | Settings in the menu |

### Pages

The old page names keep working.

| Page | Opens | Also accepted |
| --- | --- | --- |
| `home` | Home | n/a |
| `dictionary` | Dictionary | `spellings` |
| `transforms` | Transforms | `phrases` |
| `style` | Style | `writing` |
| `stats` | Stats | `records` |
| `appearance` | Appearance | n/a |
| `transcribe` | Opens or focuses the Transcribe File window, which is its own window and leaves the Mouthtype window where it is | n/a |
| `settings` | The window on whatever page it's on | n/a |
| `general` | The Settings modal on General | n/a |
| `microphone` | The Settings modal on Microphone | n/a |
| `health` | The Settings modal on Health | `diagnostics` |

Every verb goes through the same code as the menu and hotkeys, so the busy, permission, engine-readiness and secure-field checks still apply. Pasting still refuses secure fields and changed destinations. `stop` and `cancel` only act on a hands-free recording, same as the menu. While you're holding the dictation key, `start` and `toggle` do nothing, and two starts fired together begin one recording, and the second shows "Already starting" in the pill and is logged.

Anything else is ignored and logged: unknown verbs, unknown pages, extra path segments, other schemes. Parameters other than `page` are dropped. URLs can't return a value, so there's no `status` yet.

While you hold the dictation key, command notices are suppressed so the recording pill stays visible. A hands-free recording can show a notice briefly and then return to its recording controls. Check the automation setting before starting a held-key recording if a command appears to do nothing.

## Command line

The app doesn't install a `mouthtype` command, and neither does Homebrew. It's the script `scripts/mouthtype` in a checkout or the [source archive](https://mouthtype.app/source). The app can also run `transcribe`, `mcp` and `serve` itself, for example `/Applications/Mouthtype.app/Contents/MacOS/Mouthtype transcribe recording.wav`.

For app controls, the script is a shell wrapper around `open -g mouthtype://...`. `open` launches the app if it isn't running.

```sh
ln -s "$PWD/scripts/mouthtype" /usr/local/bin/mouthtype
mouthtype toggle
mouthtype paste-last
mouthtype open appearance
```

| Case | Result |
| --- | --- |
| `mouthtype --help` | Prints the usage and exits 0 |
| Bad verb, bad page or extra argument | Prints the usage to stderr and exits 64 without opening anything |

URL commands run in order:

- Commands run in the order they arrive, so `start` followed by `stop` stops the recording the start is still bringing up.
- A command waits at most 10 seconds for the one before it, so a start that never returns can't hold up a later `stop` or `cancel` forever.
- A `stop` or `cancel` that stops waiting this way is remembered by the start and applied the moment the recording comes up: `stop` ends and transcribes it, `cancel` discards it, and it is never left locked on.
- A recording started this way stops with the dictation key and cancels with Esc, like one started from the keyboard.

## Transcribe a file

Use the script and app from the same build. The script looks for `/Applications/Mouthtype.app`. Set `MOUTHTYPE_APP` to the full path of the app bundle if you keep it elsewhere. File transcription works without the automation switch and has no URL equivalent.

```sh
mouthtype transcribe "Interview clip.m4a" --format vtt --speakers > captions.vtt
mouthtype transcribe recording.wav --format json > transcript.json
```

Text is the default. Choose `txt`, `srt`, `vtt` or `json` with `--format`. JSON includes the transcription with word timings when available, duration in seconds, speaker turns and any speaker notice. Diagnostics go to standard error. Use a different output path from the input because the shell truncates a redirected file before starting Mouthtype.

The command uses your dictation language. A first run can download speech models. Audio stays on your Mac. The same [file limits and speaker rules](FILE-TRANSCRIPTION.md) apply as in the app.

## Shortcuts

Add an "Open URLs" action and set it to `mouthtype://toggle`. Use one shortcut per verb and give each a keyboard shortcut or put it in the menu bar.

## Raycast

A script command, saved as `mouthtype-toggle.sh` in your script directory:

```sh
#!/bin/bash
# @raycast.schemaVersion 1
# @raycast.title Toggle Mouthtype Dictation
# @raycast.mode silent
# @raycast.packageName Mouthtype

open -g "mouthtype://toggle"
```

Or use Raycast's "Open URL" quicklink with `mouthtype://paste-last`.

## Run a script

Choose a script under **Settings > Advanced > Files and automation** and Mouthtype runs it when a recording starts, stops and finishes. Choosing the file is what turns this on, so it doesn't need the automation switch. No link, command or settings file can choose it.

Mouthtype runs the file itself, with no shell, as `<script> <event>`. It has to be executable (`chmod +x`) and, if it's a script, start with a `#!` line. One JSON object arrives on standard input, followed by end of file.

| Event | When |
| --- | --- |
| `started` | Recording is live. A recording that fails to start sends nothing. |
| `stopped` | The microphone stopped, for any reason. |
| `finished` | The take is over. |

Every `started` gets one `stopped` and then one `finished`, unless Mouthtype quits or [an event is dropped](#how-it-runs). **Undo** after a cancel, and **Insert** on the microphone disconnected card, run the take again, so they send a second `finished` for it. Pausing a take sends nothing. Voice edits, running a take again from Home, file transcription and the setup test take send nothing.

A quick tap, and the first tap of a double-tap, is a take too: it sends `started`, `stopped` and `finished` with `empty`. A double-tap start sends those three before its own `started`.

```json
{"app":"com.apple.Notes","event":"finished","outcome":"inserted","take":"1B4E28BA-2FA1-11D2-883F-0016D3CCA427","time":"2026-01-01T12:00:00Z","version":1}
```

| Field | Value |
| --- | --- |
| `version` | `1` |
| `event` | `started`, `stopped` or `finished` |
| `take` | An ID shared by every event of one take |
| `time` | When Mouthtype reported the event, ISO 8601 in UTC. On `started` that's slightly after the microphone opened |
| `app` | Bundle ID of the app the take started in, or `null` |
| `outcome` | On `finished`: `inserted` (Mouthtype sent the text to the app, not that it checked it landed), `kept` (the text waits on a card, or only part of it went in), `empty`, `cancelled` or `failed` |
| `text` | On `finished`, for `inserted` and `kept`, and only with **Include the text** on |

Once Mouthtype spots a password field, or can't read a field well enough to check, later events send `app` as `null` and leave out `text`. Earlier events may already have named the app: `started` only knows the field you started in, and `stopped` can go out before Mouthtype checks where the words will go.

For a take that started in, was released in or was discarded for a password field, `finished` has `outcome: empty`. The same goes for a take cancelled or cut off by a lost microphone while you were in one, and for an **Undo** or **Insert** pressed or delivered there. A take that starts or ends with the screen locked or asleep, or is run again then, sends no app and no text either. If the screen locks after you release the shortcut, an opted-in script may still receive the finished transcript. With macOS Secure Input on, Mouthtype only counts a field as checked when it can see it's ordinary text.

A terminal's `sudo` password prompt can look like ordinary text, even with Secure Input on. A dictation there can send the script the terminal as `app`, even with **Include the text** off, and the words too when it's on.

[Pause history](SETTINGS.md#advanced) doesn't change any of this. With **Include the text** on, the script gets your words while history is paused too.

### How it runs

- One script at a time, in the order the events happened. Recording and delivery never wait for it.
- A run gets 10 seconds. Then Mouthtype asks its process group to stop, and kills it 2 seconds later. A child the script moved to its own session isn't stopped.
- Up to 32 events can wait. Past that the oldest waiting one is dropped.
- Removing the script or choosing another drops the events still waiting for it. Turning **Include the text** off takes the text out of them. Choosing another script also turns it off.
- Quitting Mouthtype doesn't stop the running script or wait for it, so its 10 second limit ends too. Events still waiting are dropped.
- The environment holds only `PATH`, `HOME`, `USER`, `LANG` and `TMPDIR`. The working directory is your home folder. An app opened from Finder normally has only the system `PATH`, so use full paths for Homebrew tools.
- Output is thrown away. The log has each run's event, exit status and time, never the text, the JSON or the output.
- If the file is missing or can't be run, Mouthtype skips it and says so under the row in Settings.

macOS generally treats a script as part of the app that started it, so it may be able to use permissions you gave Mouthtype, such as Accessibility and the microphone. Only choose a script you trust.

### Example: pause music while recording

Mouthtype isn't set up to control other apps, so expect `osascript -e 'tell application "Music" to pause'` to be refused. Use Shortcuts instead. In the Shortcuts app, make a shortcut named `Pause Music` with a **Play/Pause** action set to Pause, and one named `Resume Music` set to Play. Save this as `pause-music.sh`, run `chmod +x pause-music.sh` and choose it in Settings.

```sh
#!/bin/sh
case "$1" in
  started) shortcuts run "Pause Music" ;;
  stopped) shortcuts run "Resume Music" ;;
esac
```

It resumes after every recording, whether or not music was playing before. That includes a quick tap, and a double-tap pauses, resumes and pauses again.

## Privacy

A URL carries a verb and at most a page name, never text or audio. Recordings started this way show the normal pill and play the normal cues.

Mouthtype transcribes and cleans up on your Mac. A script or MCP client you choose can receive transcripts and send them elsewhere. Programs using the optional local transcription API can receive transcripts of files they submit. That API only accepts connections from this Mac. Pause History only controls what Mouthtype saves.
