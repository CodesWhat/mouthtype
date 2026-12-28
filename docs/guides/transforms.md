# Transforms

Transforms come in two kinds. Phrases insert text you've saved when you say a trigger. Transform Selection rewrites text you've already selected. Both are listed on the **Transforms** page in the Mouthtype window.

## Phrases

A phrase is something you say plus the exact text Mouthtype types instead. For example, say "my work email" and get your email address, alone or inside a sentence.

1. Choose **New transform**.
2. Fill in **When you say** (the trigger) and **Type instead** (the text to insert).
3. Press <kbd>Command</kbd>+<kbd>Return</kbd> to save, or <kbd>Esc</kbd> to cancel.

Matching ignores capitalization, uses whole phrases, and picks the longest match. Duplicate triggers are rejected. The library starts empty and lives in `~/Library/Application Support/Mouthtype/phrases.json`.

Each row shows its trigger, a preview of up to two lines and a tag: Text, the line count (such as 3 lines), Clipboard or Date.

### Placeholders

Two buttons in the sheet add placeholders to the text.

| Button | Adds | Becomes |
| --- | --- | --- |
| + Date | `{date}` | The date when you dictate. |
| + Clipboard | `{clipboard}` | Whatever you copied before you started talking. |

So "Meeting notes for {date}" or "Re: {clipboard}" both work.

If the file is malformed, Mouthtype keeps using the last good library and you have to repair the file before editing.

## Transform Selection

Select text in an editable field that supports Accessibility, then choose **Transform Selection** in the menu bar. The items are disabled when nothing is selected or Accessibility isn't granted.

| Item | Model |
| --- | --- |
| Clean up | None. Basic cleanup with the tone for the app you're in. |
| Fix grammar | Thorough |
| Make shorter | Thorough |
| More formal | Thorough |
| More casual | Thorough |

**Edit Transforms…** opens the Transforms page.

A small panel appears over your app without taking focus. It shows your original with removed words struck through, and a result with added or changed characters highlighted. You can edit the result.

| Button | What it does |
| --- | --- |
| Accept | Asks the app to replace your selection. The app, field, selection range and text all have to still match. Password fields and secure input are excluded. |
| Copy result | Becomes the main button when the selection changed or the app refuses the write, and an amber notice says why. |
| Retry | Reruns an AI transform. |
| Cancel | Drops it. |

Nothing pastes automatically.

> [!NOTE]
> After Accept, press <kbd>Command</kbd>+<kbd>Z</kbd> in the original app to undo, or use **Copy original**. Whether the undo restores the text depends on the app.

The AI transforms run on the Thorough model on your Mac, with one fixed instruction each. Your own custom transforms (below) take a free-form instruction you write. Limits:

- Without the Thorough model downloaded, they're disabled and a note says why. Choose Thorough under Style, Cleanup tab, and download it.
- The limit is 16,000 characters.
- The text stays in memory until the panel closes and never goes into your history.

> [!WARNING]
> An accepted replacement is a request through Accessibility, not proof the text landed, so check the field.

## Edit Selection by Voice

Select text, say one instruction, and review the result before it replaces the selection. It isn't part of dictation: what you say is an instruction, never text that gets typed.

1. Select text in an editable field that supports Accessibility, up to 8,000 characters.
2. Choose **Edit Selection by Voice** in the menu bar, or press the shortcut if you've set one. The shortcut is off by default. Pick ⌃⌥E or ⌃⌥⌘E under **Edit by voice shortcut** on the Transforms page.
3. A small window says it's listening. Say what you want, like "make it shorter" or "rephrase it more formally", then click **Done**. It stops by itself after 20 seconds.
4. Mouthtype transcribes the instruction and runs it on the Thorough model. The window shows what you said and the replacement.
5. Click **Accept** to replace the selection, or **Cancel** to leave it alone. Nothing changes until you accept.

It needs the Thorough model, downloaded. Without it the window says why and nothing is recorded. The Fast model (S1-mini) can't run voice edits. The first edit can take up to a minute while the model loads, and an edit gives up after a minute.

It won't start while a dictation or file transcription is running, in a password or other protected field, or with no selection when using Edit Selection by Voice. The menu item needs Accessibility access and does nothing without it. If the model's reply isn't a usable edit (empty, chatter, an echo of your instruction, an unchanged text or one far longer than the selection), the window says so and the text stays as it was. "Make it shorter" also drops a result that isn't shorter.

Accept goes through Accessibility, the same as Transform Selection. If the selection or focus changed since you started, nothing is replaced. Press <kbd>Command</kbd>+<kbd>Z</kbd> in the app to undo. The selection, your instruction and the replacement stay in memory until the window closes and are never saved. See [known limits](../KNOWN-LIMITS.md) for what hasn't been checked on a device.

## Edit your last take or draft in an empty field

These menu commands use the same local Thorough model and Accessibility permission as Edit Selection by Voice. The optional keyboard shortcut still edits a selection.

- **Edit Last Take by Voice** works when the cursor is immediately after the exact text of your most recent take. You can also select the take yourself. Say how to change it, such as “make it shorter.” Only that text will be replaced. The original transcript in Home stays as it was.
- **Draft by Voice** starts in an empty, editable field. Say what to write, such as “ask Priya to move the meeting to Friday.” Even a space in the field counts as existing text.

Click **Done** to preview the result. **Cancel** leaves the field alone. **Accept** checks the focused app, field and cursor or selection again before writing. If you typed into the empty field, changed the target text or switched to another app, start again. If the app can’t confirm the target through Accessibility, Mouthtype leaves it alone.

## Your own transforms

On the Transforms page, **Your transforms** holds instructions you write yourself, like "Turn this into a bullet list" or "Translate to Spanish". Choose **New custom transform**, give it a name and an instruction, and save. It shows up in the Transform Selection menu below the built-ins, and as a chip in the panel. It needs the Thorough model like the other AI transforms, and you review the result before anything is replaced. If the model doesn't return a usable edit, the panel says so and nothing is offered to accept. You can save up to 20.

## Related

- [Cleanup and Style](cleanup-and-style.md) covers the Thorough model download.
- [Dictionary](dictionary.md) for saved spellings.
