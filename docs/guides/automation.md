# Automation

Use `mouthtype://` links to control the Mac app. The `mouthtype` command also supports local file transcription, an opt-in MCP server over stdio and an opt-in local API. The Mouthtype app never opens a port. Only `mouthtype serve` listens on one, on 127.0.0.1, while you run it.

## Turn on the automation switch

> [!WARNING]
> Commands that record, copy or insert are off until you opt in, because any web page can open a `mouthtype://` link. Opening a page of the window works without the switch. Start, Toggle, Copy Last and Paste Last links are ignored when opened from a web browser. Apps that embed web content, like Electron apps and in-app browsers, aren't detected, so only enable automation if you trust the apps you click links in.

```sh
defaults write com.codeswhat.mouthtype automationEnabled -bool true
```

Turn it back off with `defaults delete com.codeswhat.mouthtype automationEnabled`. A refused URL does nothing and shows "Automation is off" in the pill.

## Local MCP server

An MCP client you trust can search your transcripts, add spellings and transcribe files. It needs automation on. See [local MCP server](../AUTOMATION.md#local-mcp-server) for setup and the tools.

## Local API

`mouthtype serve` is a transcription API in OpenAI's format for programs on this Mac. It listens on 127.0.0.1 only and runs until you press Ctrl-C.

Turn on the automation switch as shown above and run `mouthtype serve`. It prints the address and a key made for this run. Point an OpenAI client at `http://127.0.0.1:8787/v1` with that key. It loads its own copy of the speech model, so the first request takes longer and uses extra memory.

The [local API reference](../AUTOMATION.md#local-api) has `curl` and Python examples, the fields it takes and its limits.

## Foot pedals and macro keys

A pedal or macro key doesn't need the automation switch. Set it to send F13 to F18 or F20 in its own software, then choose that key under **Settings > General > Pedal or key**. Hold it, double-tap it or use it as a toggle. If your tool can only open a link, use `mouthtype://toggle` below, which is hands-free only.

## URLs

| URL | What it does |
| --- | --- |
| `mouthtype://start` | Starts a hands-free recording |
| `mouthtype://stop` | Stops a hands-free recording and delivers it |
| `mouthtype://toggle` | Stops a hands-free recording, or starts one when idle |
| `mouthtype://cancel` | Cancels a hands-free recording |
| `mouthtype://copy-last` | Copies the latest take, even if it didn't paste |
| `mouthtype://paste-last` | Pastes the latest take |
| `mouthtype://open?page=<page>` | Shows a page in the Mouthtype window |

Every command goes through the same code as the menu and the hotkeys, so busy, permission, model-readiness and secure-field checks still apply. Anything unrecognized is ignored. URLs can't return a value, so there's no status command.

## The mouthtype command

`scripts/mouthtype` sends app controls through `open -g mouthtype://...`. The `transcribe`, `mcp` and `serve` commands run the app executable directly. `transcribe` writes its result to standard output. The app and Homebrew don't install it, so link it somewhere on your path from a checkout or the [source archive](https://mouthtype.app/source). Or run `transcribe`, `mcp` and `serve` from the app itself, at `/Applications/Mouthtype.app/Contents/MacOS/Mouthtype`.

```sh
ln -s "$PWD/scripts/mouthtype" /usr/local/bin/mouthtype
mouthtype toggle
mouthtype paste-last
mouthtype open appearance
```

`mouthtype open` takes the page names the app uses, such as `dictionary`, `transforms`, `style` and `health`.

`mouthtype --help` prints usage. A bad verb, a bad page or an extra argument prints usage to stderr and exits 64 without opening anything.

### Transcribe a file

`mouthtype transcribe recording.wav` writes the transcript to standard output, and works without automation. The formats, `--speakers` and the other options are in the [command reference](../AUTOMATION.md#transcribe-a-file).

## Shortcuts and Raycast

### Shortcuts

1. Add an "Open URLs" action set to `mouthtype://toggle`.
2. Make one shortcut per command.
3. Give each a keyboard shortcut or put it in the menu bar.

### Raycast

Save a script command like this, or use an "Open URL" quicklink with `mouthtype://paste-last`.

```sh
#!/bin/bash
# @raycast.schemaVersion 1
# @raycast.title Toggle Mouthtype Dictation
# @raycast.mode silent
# @raycast.packageName Mouthtype

open -g "mouthtype://toggle"
```

## Privacy

A URL carries a command and at most a page name, never text or audio. A recording started this way shows the normal pill and plays the normal cues.

Mouthtype transcribes and cleans up on your Mac. A script or MCP client you choose can receive transcripts and send them elsewhere. Programs using the optional local transcription API can receive transcripts of files they submit. That API only accepts connections from this Mac. Pause History only controls what Mouthtype saves.

## Full reference

Page names, ordering rules for back-to-back commands and the edge cases are in the [URL scheme and command reference](../AUTOMATION.md).
