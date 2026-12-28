# Getting started

Install Mouthtype, set up its permissions and dictate your first sentence.

## What you need

An Apple Silicon Mac running macOS 26 or later. That's the only supported setup for the current release, 0.14.0.

## Install

1. Download the DMG from [mouthtype.app/download](https://mouthtype.app/download) and open it.
2. Drag Mouthtype.app into Applications. If an older Mouthtype is running, quit it first.
3. Open Mouthtype from Applications.

Or install it with Homebrew from the CodesWhat tap:

```sh
brew install --cask codeswhat/tap/mouthtype
```

It installs the same signed, notarized build. Mouthtype updates itself from the menu, so you don't need `brew upgrade`. `brew uninstall --zap --cask mouthtype` also removes its settings and history, but not the models it downloaded. See [removing downloaded models](privacy-and-data.md#removing-downloaded-models).

> [!NOTE]
> The app is Developer ID signed and notarized. If macOS rejects it anyway, note the exact message. Don't turn off Gatekeeper.

> [!NOTE]
> If you're on one of the alpha builds (1 through 3), you need this download once. Those builds have no updater. From here on, **Check for Updates…** in the menu does it.

## Allow Microphone and Accessibility

Mouthtype needs the Microphone. Accessibility is what lets it paste for you.

| Permission | What it's for |
| --- | --- |
| Microphone | How it hears you. |
| Accessibility | How text gets into the app you're using, and how Fn and other keys macOS can't hold for an app work. |

On the first launch with either one missing, **Set Up Mouthtype** opens and walks you through it one step at a time.

1. Allow Microphone when macOS asks.
2. Turn Mouthtype on under System Settings → Privacy & Security → Accessibility.
3. Come back to the app.

A permission step moves on once it's granted, and Mouthtype checks Accessibility about once a second, so you don't need to relaunch.

To go on without Accessibility, choose **Continue without it**. Mouthtype normally copies your dictation for you to paste with ⌘V. It can't identify password fields in this mode, so don't dictate passwords. See [secure fields](privacy-and-data.md#secure-fields). Voice editing, learned corrections and nearby-text hints stay off. Your shortcut then has to be a key with ⌘, ⌥ or ⌃, or a function key.

> [!TIP]
> If you close setup, it doesn't nag again on the next launch. Reopen it any time from **Settings → Health → Set Up Mouthtype**.

## Wait for the speech model

The speech model and a small speech detector download on first launch. Setup shows the progress. Downloads need internet access. After that, recognition runs on your Mac.

Choose **Try a test take** in Setup to see what Mouthtype hears. Speak for up to 15 seconds and press Stop when you're done. Setup then compares how fast you spoke with typing, if the take was long enough to measure and you spoke at least 10% faster than you type, or than an average typing speed. The result stays in Setup, and Mouthtype saves neither the audio nor the transcript. You can skip the test.

Basic cleanup works with no extra download. The optional Fast and Thorough cleanup models download only when you ask for them. Until the one you picked is ready, Mouthtype uses Basic. See [Cleanup and Style](cleanup-and-style.md).

| Model | Download |
| --- | --- |
| Basic | None |
| Fast | About 1.4 GB |
| Thorough | About 5.2 GB |

## Your first dictation

1. Click into a text field. A blank TextEdit document is a good first target.
2. With Accessibility and the default shortcut, hold <kbd>Fn</kbd> and say a sentence.
3. Let go. Clean text appears where your cursor is.

If you skipped Accessibility, use the shortcut you picked in Setup, then press <kbd>⌘</kbd><kbd>V</kbd>.

Dictate a second sentence without clicking or typing in between. You should get one insertion per take, with a space between them.

If Fn opens the emoji picker or nothing happens, see [Troubleshooting](../TROUBLESHOOTING.md). Keyboards without a Fn or Globe key can pick another shortcut under **Settings → General**.

## Where next

- [Dictating](dictating.md) covers hands-free mode, shortcuts and recovery.
- [Dictionary](dictionary.md) teaches Mouthtype the names it gets wrong.
- The [install notes](../READ-ME.md) cover installation and release notes.
