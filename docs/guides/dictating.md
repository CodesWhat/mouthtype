# Dictating

How to start, stop and recover a take, and the settings that change how recording behaves.

## Shortcuts at a glance

| Action | Shortcut |
| --- | --- |
| Dictate (Hold to talk) | Hold <kbd>Fn</kbd>, release to finish |
| Go hands-free | Double-tap <kbd>Fn</kbd>, or press <kbd>Fn</kbd>+<kbd>Space</kbd> |
| Stop a hands-free take | Tap <kbd>Fn</kbd> |
| Cancel a take | <kbd>Esc</kbd> (five-second Undo window), or click the pill while it's processing |
| Paste Last Take | <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>V</kbd> |
| Copy Last Take | <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>C</kbd> |
| Dictate and translate (off until you set it up) | <kbd>Control</kbd>+<kbd>Option</kbd>+<kbd>T</kbd> or <kbd>Control</kbd>+<kbd>Option</kbd>+<kbd>Command</kbd>+<kbd>T</kbd> |

## Hold to talk or hands-free

By default you **hold** <kbd>Fn</kbd> while you speak and release it to finish. That's Hold to talk.

For longer takes, go hands-free. Double-tap <kbd>Fn</kbd>, or press <kbd>Fn</kbd>+<kbd>Space</kbd>, and Mouthtype keeps recording after you let go. Tap <kbd>Fn</kbd> to stop. Stop and Cancel also live on the pill and in the menu while a hands-free take is running.

Press <kbd>Esc</kbd> to cancel a take. You get a five-second Undo window. If <kbd>Esc</kbd> is your dictation shortcut, use Cancel from the pill or the menu instead.

Esc also works after you let go, while a take is still processing. So does clicking the pill, which shows "Click to cancel this take" on hover. Nothing gets pasted. Esc still reaches the app you're in, so it does whatever it normally does there.

During a take, click the round Pause button beside the pill or press <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>P</kbd> to pause. Click the green Resume button or press the shortcut again to resume. For a long break, start hands-free so you can let go of the dictation key. The keyboard shortcut works only while you're recording, and not if your dictation shortcut already uses that combination.

The microphone stays open while paused, so macOS can still show its microphone indicator. Mouthtype skips the audio during the pause. When you stop, you get one transcript. Locking your screen or putting your Mac to sleep ends the take without pasting.

> [!NOTE]
> A single recording stops after 60 minutes of active recording, or 20 if Whisper is selected (a language setting that includes a language that uses Whisper Turbo, such as Chinese or Hindi) or filling in for a model that isn't loaded when the take starts. A "One minute left" card appears a minute before. Paused time doesn’t count.

## Switch to press to toggle

If you'd rather press once to start and once to stop, open **Settings → General → Recording behavior** and choose **Press to toggle**. Releasing the shortcut doesn't stop the take in this mode. Changing the behavior cancels a recording that's in progress, unless your shortcut isn't active at the time.

## Change the shortcut

1. Open **Settings → General** and find the dictation shortcut.
2. Click Change.
3. Press the key or combination you want, then release everything.
4. Save. Cancel or <kbd>Esc</kbd> keeps the old one.
5. **Use Fn / Globe** restores the default.

Your shortcut is reserved for Mouthtype while it's running, including a bare letter. Caps Lock always works as press-to-start, press-to-stop, even in Hold mode. Some media and system keys get handled by macOS before Mouthtype sees them.

By default Mouthtype remaps Fn so the Globe key doesn't open the emoji picker. That's **Settings → Advanced → Remap Fn to hide the emoji picker**. It only applies while Mouthtype is running and only when your shortcut is Fn.

## Paste last and copy last

Two global shortcuts work on the latest saved take, even after a restart.

- **Paste Last Take**: <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>V</kbd>
- **Copy Last Take**: <kbd>Control</kbd>+<kbd>Command</kbd>+<kbd>C</kbd>

Both are in the menu too, and **Recent Takes** lists earlier ones. If your dictation shortcut uses one of those combinations, the dictation shortcut wins and the menu shows no shortcut for that action.

## Choose a microphone

**Settings → Microphone** follows System Default unless you pick a specific microphone, which only changes what Mouthtype uses, not your Mac's input. A saved microphone that's unplugged stays selected. Mouthtype won't quietly record from another one. Reconnect it or pick a different input.

There's also an opt-in **Priority list**. Order your microphones and Mouthtype picks the first connected one at the start of each take. System Default fallback is a separate switch. Built-in microphones are the tested path. Bluetooth and USB microphones haven't been verified on a device yet.

With a Bluetooth headset connected there's also **Keep Bluetooth mic ready**, off by default. Set it to 1 or 5 minutes and the microphone keeps running that long after a take, so the next one starts sooner. macOS keeps showing the mic indicator and your headphone sound quality can drop until it ends. Mouthtype doesn't read audio between takes. It hasn't been checked on a real Bluetooth headset yet.

## Live words

**Settings → General → Live words** is off by default. Turn it on and provisional words appear above the pill while you speak. They can change or drop earlier words. The finished take still goes through full transcription and is inserted once, and the preview text never goes into your history.

## Recording sounds

Click is the default sound set: a key-down thunk to start, a duller key-up thunk to stop, and matching cues for locking and errors. Turn the cues on or off under **Settings → General → Recording sounds**.

## Quiet other audio

**Quiet other audio** under **Settings → General** has three choices: Off, Lower and Mute. Mute is the default as of 0.4.0, and it stays Off if you'd turned it off before. Mouthtype quiets your Mac's current output while you record and restores it when the take ends, whether you stop, cancel, pause, or the microphone drops.

- **Lower** turns the output down to 20% of its current volume, then puts it back. If the output has no volume control, it mutes instead.
- **Mute** mutes the output and doesn't touch the volume.
- An already-muted output is left alone, and so is a silent one with Lower.
- If you change the volume or mute during a take, Mouthtype keeps your change.
- It doesn't pause media players.

If Mouthtype crashes mid-take it can't restore right then. It remembers what it changed and restores that output on the next launch, even if your default output has changed since.

Lower hasn't been checked on Bluetooth or USB outputs.

## Translate a take

Under **Style → Cleanup**, choose a language in **Translate to** and a **Translate shortcut**. Press the shortcut, speak, and press it again. Mouthtype pastes the translation. It needs a language download from Apple and runs on your Mac. If it can't translate, nothing is pasted and your words wait on a Copy card. Translation quality wasn't measured.

## Spoken commands

Say punctuation, line breaks and lists instead of typing them. That's on by default under **Settings → Advanced**, and it works through the cleanup pass, so Cleanup Off skips it. The full list is in [spoken commands](../SPOKEN-COMMANDS.md).

## Type instead of paste

Some apps ignore a paste, like some Chromium and Electron apps. Add the app under **Settings → Advanced → Type instead of paste** and Mouthtype types your dictation into it as key presses, without touching the clipboard. Line breaks are typed as Shift+Return. It never types into a password field it can spot, and if focus moves it stops and leaves the rest on the Copy card. The list starts empty. Details are in [usage](../USAGE.md#type-instead-of-paste).

## Say a phrase to send

Turn on **Settings → Advanced → Say a phrase at the end to send** and end a take with "send it" or "send message". Mouthtype cuts the phrase off, pastes the rest and uses the send shortcut. It's off by default and follows the same checks as Send after inserting. A typed take and a take held by a screen lock don't send. See [usage](../USAGE.md#say-a-phrase-at-the-end-to-send).

## When a paste doesn't land

Mouthtype keeps your text when delivery goes wrong.

| What you see | What to do |
| --- | --- |
| "Nothing to paste into" (nothing has focus) | Your text is kept. Focus a field and use Paste Last Take |
| "Paste didn't land" (the field didn't change after a paste), with the transcript offered to copy | Look at the field before pasting again. Some apps don't report a change even when text arrived |
| "Secure field, not pasted" (a secure field, like a password box, gets nothing pasted) | If the take started or ended there, the card says "Nothing was kept". If the field only got focus after you finished speaking, the card offers the text to copy |
| "Screen locked or asleep" (the screen locked or the Mac slept during or just after the take) | The text waits on the card and isn't pasted or typed. Copy it. A take Mouthtype knows was meant for a password field isn't kept at all |
| "Typing stopped" (typing was cut short, for example by a screen lock partway through a take) | Some of the text may already be in the field, and the card offers only the rest. Check the field before you copy it |
| The microphone disconnects mid-take | What was captured is saved. **Insert** or **Discard** it. Dismissing the card releases the microphone and leaves the take in Saved Recordings |
| "Recover your last dictation?" after a crash or force-quit | Accept the offer on the next launch |
| Older interrupted or failed recordings | Open **Saved Recordings** in the menu. Recovery pauses new recordings until it finishes. Audio with no history entry is listed too. A take with a history entry is recovered in the language it was recorded in; audio without one uses your current language setting. Recover and Discard stay done |
| You need an earlier take's text | On Home, click the copy icon at the right of the take. For the original text, right-click the take and choose **Copy before cleanup**. If the audio is still saved, **Recover** transcribes it again. |
| You want to try different settings | Right-click a take with saved audio on Home and choose **Run again…**. Pick a tone, cleanup level, language or model for this take. Copy either version from the comparison. |

More fixes are in [Troubleshooting](../TROUBLESHOOTING.md).
