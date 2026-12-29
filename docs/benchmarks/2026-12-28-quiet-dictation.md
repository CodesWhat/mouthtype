# Soft speech, 2026-12-28

Which gate drops a softly spoken take, and whether noise or background speech gets typed. This measures the app as it is. No gate was changed.

## Short answer

- Speech at -40 dBFS and above is typed, bar one take. At -46 a few synthetic takes are lost. At -49 most synthetic and a third of real takes are lost. At -53 and -58 nothing is typed.
- Both models read these takes. Given the whole clip with no trim and no guard, they get 0.5 to 4% word errors at every level from -46 to -58.
- The main gate is the guard's rule of 150 ms of voiced audio, where a frame under -45 dBFS never counts. It would block 411 of the 420 lost takes Parakeet can read, and 415 of the 420 Whisper can read.
- Changing the guard alone isn't enough. The trimmer (no frame under 0.003 RMS, about -50.5 dBFS) had already emptied or cut 343 of Parakeet's 411. Removing only the guard would get back 153 of the 420 (155 for Whisper). The two have to move together.
- The same two gates are what keep background speech out. Loosening them types it.

A level here is the 90th percentile 10 ms frame RMS of the speech. The gates look at single frames, so a clip can have a -49 level and a loudest frame of -38.

## How to repeat it

Run from the repo root. The first command needs the bench corpus for its real recordings (`swift run mouthtype-bench corpus` builds it) and the `say` voices Samantha and, if installed, Whisper.

```sh
python3 -I scripts/quiet-eval-clips.py
swift run -c release mouthtype-bench quiet-eval
```

The clips go to `bench-cache/quiet-eval` (about 310 MB, ignored by git). The bench writes `results.json` and `summary.md` to `bench-cache/quiet-eval/results`. `--cases noise,click` runs part of the set.

The checks of the two tools themselves need no model:

```sh
python3 -B Tests/BenchTests/test_quiet_eval_clips.py
scripts/swift-test.sh --filter QuietEval
```

## What is in the set

| Case | Clips | Should type |
|---|---|---|
| normal | each source as recorded | yes |
| level | speech at -30, -40, -46, -49, -53 and -58 dBFS, clean and over hiss and 60 Hz hum at 20, 10 and 3 dB SNR | yes |
| click | a loud click, 1.5 s, then speech at -30, -46 or -53 | yes |
| long-tail | speech at -30 or -46, then 40 s of silence or -60 dBFS hiss | yes |
| background | faint speech at -50, -56, -62 and -68 over -70 dBFS hiss | no |
| noise | silence, hiss, hum, clicks, cough-like bursts, typing-like ticks, the start cue | no |

A level is the 90th percentile 10 ms frame RMS of the speech. That is neither the sample peak nor the loudest frame, so the manifest carries all three. SNR is the speech RMS over the span that holds speech, against the noise RMS.

Sources are LibriSpeech test-clean utterances (real) and `say` (synthetic). The click, long-tail and background cases use the first three sources of each.

## What the bench does

For each clip: `SilenceTrimmer`, then the engine, then `TranscriptGuard` with the voiced time of the untrimmed take, in the order `DictationPipeline` runs them. English, no saved words, no editor names. Text cleanup, spoken send and tone phrases, and insertion aren't run.

Each take gets one stage:

| Stage | Meaning |
|---|---|
| trimmed-to-nothing | no frame cleared the trimmer, so the engine never ran |
| trim-missed-speech | the kept range misses more than 50 ms of known speech, whatever happened after |
| voice-activity | Silero heard no speech (Parakeet) |
| silent-span-filter | every line was removed as silent (Whisper) |
| engine-empty | the model returned nothing |
| guard | the guard emptied the text |
| failed | the engine threw |
| delivered | text came out |

### The no-gate comparison

`engine-worker` runs an engine on whole files with no trim and no guard. Point it at a folder of the clips (levels -46 and below, plus every other case) with a `.txt` reference beside each.

```sh
swift run -c release mouthtype-bench engine-worker whisper-large-v3-turbo --mode full --corpus <folder> --runs 1 --warmups 0 --result whisper.json
```

`parakeet-tdt-v3-raw` reads the model the app installed and never downloads, replaces or deletes it. If files are missing or the model won't load, it stops and says to install it in the app. When the bench runs the app's own Parakeet engines and the app has a folder for their model, it turns FluidAudio offline first, because FluidAudio otherwise deletes a model that fails to load and fetches it again, even at the pinned revision. So such a run can't repair that model or fetch a missing voice check or saved-words model either. Do that in the app.

The `model WER` numbers below came from the earlier engine, run against a copy of the model folder.

The lower-floor table came from a one-off script over `results.json`, the WAVs and the `engine-worker` output. It isn't committed.

## Results

Apple M4 Pro, macOS 27.3.1, release build, Parakeet TDT 0.6B v3 and Whisper large-v3 turbo, 1097 clips, one run each. Network denied. Commit `4398afbc` with the probe moved to `package` access.

### What the app types and what the model can read

Each level is 154 clips: 22 sources (10 real, 12 `say`), clean and over hiss and hum at three SNRs. "app WER" counts every word of a dropped take as wrong. "model WER" is the same engine on the whole clip with no trim and no guard: Parakeet without its voice check, Whisper with its silent-span filter.

| Engine | Level | Real: app typed | app WER | model WER | Synthetic: app typed | app WER | model WER |
|---|---|---|---|---|---|---|---|
| Parakeet v3 | -30 | 70/70 | 0.9% | not run | 84/84 | 3.3% | not run |
| Parakeet v3 | -40 | 70/70 | 0.7% | not run | 83/84 | 4.4% | not run |
| Parakeet v3 | -46 | 70/70 | 0.9% | 1.0% | 79/84 | 9.0% | 3.0% |
| Parakeet v3 | -49 | 46/70 | 17.7% | 1.0% | 19/84 | 77.3% | 3.3% |
| Parakeet v3 | -53 | 0/70 | 100.0% | 1.0% | 0/84 | 100.0% | 2.9% |
| Parakeet v3 | -58 | 0/70 | 100.0% | 0.8% | 0/84 | 100.0% | 2.8% |
| Whisper turbo | -30 | 70/70 | 0.7% | not run | 84/84 | 3.7% | not run |
| Whisper turbo | -40 | 70/70 | 0.6% | not run | 84/84 | 3.6% | not run |
| Whisper turbo | -46 | 70/70 | 0.9% | 0.6% | 81/84 | 8.3% | 3.5% |
| Whisper turbo | -49 | 46/70 | 17.8% | 0.5% | 22/84 | 74.3% | 3.9% |
| Whisper turbo | -53 | 0/70 | 100.0% | 0.5% | 0/84 | 100.0% | 3.9% |
| Whisper turbo | -58 | 0/70 | 100.0% | 0.6% | 0/84 | 100.0% | 3.5% |

The sources as recorded (22 clips): both engines typed all 22, at 1.2% (Parakeet) and 1.0% (Whisper).

### Delivered takes and WER by level and noise

Takes typed out of 22, then WER. Noise makes almost no difference. Level decides it.

| Engine | Level | clean | hiss 20 dB | hiss 10 dB | hiss 3 dB | hum 20 dB | hum 10 dB | hum 3 dB |
|---|---|---|---|---|---|---|---|---|
| Parakeet v3 | as recorded | 22/22, 1.2% |  |  |  |  |  |  |
| Parakeet v3 | -30 | 22/22, 1.5% | 22/22, 1.0% | 22/22, 2.2% | 22/22, 5.0% | 22/22, 1.0% | 22/22, 1.0% | 22/22, 1.0% |
| Parakeet v3 | -40 | 22/22, 1.7% | 22/22, 0.7% | 22/22, 2.0% | 21/22, 6.5% | 22/22, 1.5% | 22/22, 1.5% | 22/22, 0.7% |
| Parakeet v3 | -46 | 21/22, 4.2% | 21/22, 4.5% | 22/22, 2.0% | 20/22, 9.7% | 21/22, 4.5% | 22/22, 1.0% | 22/22, 1.2% |
| Parakeet v3 | -49 | 9/22, 41.1% | 9/22, 41.6% | 9/22, 42.4% | 8/22, 42.4% | 9/22, 40.9% | 9/22, 40.9% | 12/22, 30.7% |
| Parakeet v3 | -53 | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% |
| Parakeet v3 | -58 | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% |
| Whisper turbo | as recorded | 22/22, 1.0% |  |  |  |  |  |  |
| Whisper turbo | -30 | 22/22, 1.0% | 22/22, 1.5% | 22/22, 2.2% | 22/22, 4.2% | 22/22, 0.7% | 22/22, 1.5% | 22/22, 1.5% |
| Whisper turbo | -40 | 22/22, 1.7% | 22/22, 1.5% | 22/22, 1.5% | 22/22, 2.7% | 22/22, 1.5% | 22/22, 1.5% | 22/22, 1.5% |
| Whisper turbo | -46 | 21/22, 5.0% | 21/22, 5.5% | 22/22, 2.0% | 22/22, 4.7% | 21/22, 5.2% | 22/22, 1.7% | 22/22, 1.5% |
| Whisper turbo | -49 | 9/22, 41.6% | 9/22, 41.6% | 9/22, 42.6% | 11/22, 32.4% | 9/22, 41.6% | 9/22, 41.6% | 12/22, 30.7% |
| Whisper turbo | -53 | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% |
| Whisper turbo | -58 | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% |

### Where each take stopped

First gate that lost something. A trim that misses over 50 ms of speech counts as the trim, even when text still came out.

| Engine | Case | trimmed-to-nothing | trim-missed-speech | voice-activity | silent-span-filter | engine-empty | guard | failed | delivered |
|---|---|---|---|---|---|---|---|---|---|
| Parakeet v3 | normal (22) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 22 |
| Parakeet v3 | level (924) | 140 | 300 | 7 | 0 | 0 | 66 | 0 | 411 |
| Parakeet v3 | click (54) | 0 | 33 | 0 | 0 | 0 | 0 | 0 | 21 |
| Parakeet v3 | long-tail (36) | 0 | 4 | 0 | 0 | 0 | 1 | 0 | 31 |
| Whisper turbo | normal (22) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 22 |
| Whisper turbo | level (924) | 140 | 300 | 0 | 0 | 0 | 67 | 0 | 417 |
| Whisper turbo | click (54) | 0 | 33 | 0 | 0 | 0 | 0 | 0 | 21 |
| Whisper turbo | long-tail (36) | 0 | 4 | 0 | 0 | 0 | 1 | 0 | 31 |

Where the take ended:

| Engine | Case | trimmed-to-nothing | trim-missed-speech | voice-activity | silent-span-filter | engine-empty | guard | failed | delivered |
|---|---|---|---|---|---|---|---|---|---|
| Parakeet v3 | normal (22) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 22 |
| Parakeet v3 | level (924) | 140 | 0 | 20 | 0 | 20 | 223 | 0 | 521 |
| Parakeet v3 | click (54) | 0 | 0 | 24 | 0 | 0 | 0 | 0 | 30 |
| Parakeet v3 | long-tail (36) | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 35 |
| Whisper turbo | normal (22) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 22 |
| Whisper turbo | level (924) | 140 | 0 | 0 | 8 | 0 | 249 | 0 | 527 |
| Whisper turbo | click (54) | 0 | 0 | 0 | 0 | 20 | 3 | 0 | 31 |
| Whisper turbo | long-tail (36) | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 35 |

### Which gate is to blame

"Readable" means the model alone got the take within 20% word errors. 728 speech takes were compared (levels -46 and below, plus the click, long-tail and normal cases).

| | Parakeet | Whisper |
|---|---|---|
| Lost by the app and readable | 420 | 420 |
| Guard would block it | 411 | 415 |
| of those, trimmed to nothing as well | 138 | 140 |
| of those, cut by the trimmer as well | 205 | 207 |
| of those, the guard alone | 68 | 68 |
| Guard would pass it, something else dropped it | 9 | 5 |

The 9 and 5 are mostly click clips: Silero hears no speech in what the trimmer kept (Parakeet), or Whisper gets only the click. The other 3 of Parakeet's 9 are the `say` Whisper voice over hiss.

- **Trimmer, on takes that are still typed.** Of the compared takes, 101 (Parakeet) and 102 (Whisper) were typed although the trim missed speech. They have 6.7% word errors (7.8%), against 1.8% (1.6%) for the model on the whole clip. Takes with an intact trim: 1.6% (2.0%) against 2.0% (1.8%).
- **Click before soft speech.** The click sets the trimmer's level at 5% of its own, so only the click is kept. The app typed 30 of 54 (Parakeet) and 31 (Whisper). A lower guard floor barely helps while the click sets the trimmer's threshold.
- **Silero** is not the problem in this set. On the whole clip with the voice check kept, Parakeet read 148 of 154 at -53 and 151 at -58. The exception to watch is the `say` Whisper voice over 3 dB hiss: six takes at -40, -46 and -49 had enough voiced audio and Silero still heard no speech (peaks of 0.29 to 0.48 against 0.5).
- **Silent-span filter** removed lines on 8 Whisper takes at -58. The guard would have dropped all 8 anyway.
- **Long tails.** 35 of 36 typed by each engine. The one lost was the guard, on a -46 take. Neither model added words over 40 s of silence or hiss.

### What loosening would let through

Worked out from the WAVs: the voiced time was recomputed with a lower frame floor and applied to text already recorded. "Trim as now" uses the engine's text from the trimmed take. "Trim removed" uses the model's text for the whole clip, which is the best a looser trimmer could do, not a trimmer that exists. "Right" is within 20% word errors, of 154.

| Engine | Trim | Guard floor | -49 right | -53 right | -58 right | Click typed (54) | Background typed at -50 / -56 / -62 / -68 (9 each) | Noise typed (25) |
|---|---|---|---|---|---|---|---|---|
| Parakeet | as now | -45 (today) | 63 | 0 | 0 | 30 | 1 / 0 / 0 / 0 | 0 |
| Parakeet | as now | -50.5 | 148 | 64 | 0 | 30 | 9 / 1 / 0 / 0 | 0 |
| Parakeet | as now | -55 | 148 | 64 | 0 | 30 | 9 / 3 / 0 / 0 | 0 |
| Parakeet | removed | -50.5 | 150 | 100 | 3 | 46 | 9 / 1 / 0 / 0 | 0 |
| Parakeet | removed | -55 | 150 | 148 | 97 | 54 | 9 / 9 / 1 / 0 | 0 |
| Parakeet | removed | -60 | 150 | 148 | 151 | 54 | 9 / 9 / 5 / 0 | 0 |
| Whisper | as now | -45 (today) | 67 | 0 | 0 | 31 | 1 / 0 / 0 / 0 | 0 |
| Whisper | as now | -50.5 | 152 | 66 | 0 | 32 | 9 / 1 / 0 / 0 | 0 |
| Whisper | as now | -55 | 152 | 66 | 0 | 34 | 9 / 5 / 0 / 0 | 0 |
| Whisper | removed | -50.5 | 153 | 105 | 3 | 46 | 9 / 1 / 0 / 0 | 0 |
| Whisper | removed | -55 | 153 | 153 | 100 | 54 | 9 / 9 / 1 / 0 | 0 |
| Whisper | removed | -60 | 153 | 153 | 154 | 54 | 9 / 9 / 6 / 0 | 0 |

- **Background speech is the cost.** Background at -56 is only 3 dB under soft speech at -53. A level rule can't tell them apart.
- **With no gates at all** the models typed 32 (Parakeet) and 36 (Whisper) of the 36 background clips.
- **Guard removed, trim as now:** background typed goes from 1 to 12 (Parakeet) and 14 (Whisper), and Whisper types "you" on 2 of the 3 start cue clips.
- **Noise typed stays 0 in the table** because the cue clips have under 150 ms of voiced audio at every floor, and no other noise clip got words from either model. But a lower floor does count steady noise as voiced: -55 dBFS hiss reads as 4.6 s of voice at a -55 floor, and -50 dBFS hum as 5.0 s at -50.5. After that only the model keeps it from being typed.
- **Voiced time also feeds** the speaking speed stats, so a lower shared floor changes those.

### Text from noise-only clips

The app typed nothing on any of the 25 noise clips, on either engine. The guard is what stopped Whisper's "you" on the full and leaked start cue. Whisper also produced "." on -45 dBFS hiss (no letters, so nothing is typed) and "*Pewds*" on typing ticks (removed by the silent-span filter).

### Background speech that got through

| Engine | Level | Typed | Words |
|---|---|---|---|
| Parakeet | -50 | 1/9 | 43 |
| Whisper | -50 | 1/9 | 43 |
| both | -56, -62, -68 | 0/27 | 0 |

It's the same LibriSpeech utterance for both, typed almost word for word.

## How it was checked

- A second implementation of the trim range and voiced time, run over the WAVs, matches the bench on all 2194 rows (1097 clips, two engines).
- Sample clips (trimmed to nothing, dropped by the guard, cut by the trimmer, click, start cue, noise) were read back by hand against the raw results and the no-gate output.

## Not shown

- **Whispering.** Turning down normal speech is not whispering, which has no voicing. The `say` Whisper voice isn't a person. Nothing here says either model reads a real whisper.
- **Real mic levels.** We don't know where a quiet talker lands on a real microphone, so how often these levels happen is unknown.
- **Noise floor.** Scaling a recording scales its own room noise too. A real soft voice has a worse signal to noise ratio than these.
- **Noise and background.** 25 synthetic noise clips and clean copies of speech, with no room, TV or distance. Real noise can draw made-up words that these didn't.
- **The pipeline itself.** The trim, the order of the gates and the word time shift are repeated in the bench, because the pipeline lives in the app target.
- **The rest of the app.** No microphone, so no mic gain, distance or start cue through the room. No text cleanup, no spoken send, no insertion, English only, no saved words.

## After

The same 1097 clips with the soft speech fix, same machine. Both engines ran all 1097 at `2095387b`, with network denied and models cloned into a temporary home, and no clip errored. The final rule differs from that commit: what rises around a run has to hold for 50 ms in a row, and the second count takes the trimmer's own levels. Every clip's guard result and kept range came out the same, so no clip was run through an engine again and the engine text is reused. Voiced time and which takes don't send were computed for all 1097 with the final rule. Everything above is from before the fix.

Two things changed. A take with under 150 ms over the guard's floor is now counted a second time: frames over the trimmer's floor and 1.4 times the take's own quiet level, in runs of 50 ms or more, where 50 ms in a row of the audio around them rises above its own quiet level. And the trimmer's 5% threshold is set by the loudest level held for 150 ms, not the loudest frame, or for 50 ms where nothing is held that long. The second count's 20 dB peak term uses that same held level. The trimmer's 0.003 floor didn't move. A take that only passes the second count never sends by itself.

### What the app types

| Engine | Level | Real: typed before | after | app WER before | after | Synthetic: typed before | after | app WER before | after |
|---|---|---|---|---|---|---|---|---|---|
| Parakeet v3 | -30 | 70/70 | 70/70 | 0.9% | 0.9% | 84/84 | 84/84 | 3.3% | 3.3% |
| Parakeet v3 | -40 | 70/70 | 70/70 | 0.7% | 0.7% | 83/84 | 83/84 | 4.4% | 4.4% |
| Parakeet v3 | -46 | 70/70 | 70/70 | 0.9% | 0.9% | 79/84 | 82/84 | 9.0% | 5.2% |
| Parakeet v3 | -49 | 46/70 | 70/70 | 17.7% | 1.0% | 19/84 | 80/84 | 77.3% | 6.7% |
| Parakeet v3 | -53 | 0/70 | 26/70 | 100.0% | 39.0% | 0/84 | 0/84 | 100.0% | 100.0% |
| Parakeet v3 | -58 | 0/70 | 0/70 | 100.0% | 100.0% | 0/84 | 0/84 | 100.0% | 100.0% |
| Whisper turbo | -30 | 70/70 | 70/70 | 0.7% | 0.7% | 84/84 | 84/84 | 3.7% | 3.8% |
| Whisper turbo | -40 | 70/70 | 70/70 | 0.6% | 0.6% | 84/84 | 84/84 | 3.6% | 3.6% |
| Whisper turbo | -46 | 70/70 | 70/70 | 0.9% | 0.9% | 81/84 | 84/84 | 8.3% | 4.6% |
| Whisper turbo | -49 | 46/70 | 70/70 | 17.8% | 0.9% | 22/84 | 84/84 | 74.3% | 4.2% |
| Whisper turbo | -53 | 0/70 | 26/70 | 100.0% | 39.2% | 0/84 | 0/84 | 100.0% | 100.0% |
| Whisper turbo | -58 | 0/70 | 0/70 | 100.0% | 100.0% | 0/84 | 0/84 | 100.0% | 100.0% |

The sources as recorded are unchanged: 22 of 22 on both, at 1.2% and 1.0%.

### Delivered takes and WER by level and noise, after

| Engine | Level | clean | hiss 20 dB | hiss 10 dB | hiss 3 dB | hum 20 dB | hum 10 dB | hum 3 dB |
|---|---|---|---|---|---|---|---|---|
| Parakeet v3 | as recorded | 22/22, 1.2% |  |  |  |  |  |  |
| Parakeet v3 | -30 | 22/22, 1.2% | 22/22, 1.0% | 22/22, 2.2% | 22/22, 5.0% | 22/22, 1.2% | 22/22, 1.0% | 22/22, 1.0% |
| Parakeet v3 | -40 | 22/22, 1.7% | 22/22, 0.7% | 22/22, 2.0% | 21/22, 6.5% | 22/22, 1.5% | 22/22, 1.5% | 22/22, 0.7% |
| Parakeet v3 | -46 | 22/22, 1.0% | 22/22, 1.2% | 22/22, 2.0% | 20/22, 9.7% | 22/22, 1.2% | 22/22, 1.0% | 22/22, 1.2% |
| Parakeet v3 | -49 | 22/22, 1.0% | 22/22, 1.7% | 22/22, 2.5% | 18/22, 14.0% | 22/22, 0.7% | 22/22, 1.0% | 22/22, 1.0% |
| Parakeet v3 | -53 | 3/22, 66.1% | 3/22, 66.1% | 4/22, 59.1% | 4/22, 59.1% | 3/22, 66.1% | 4/22, 59.1% | 5/22, 57.1% |
| Parakeet v3 | -58 | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% |
| Whisper turbo | as recorded | 22/22, 1.0% |  |  |  |  |  |  |
| Whisper turbo | -30 | 22/22, 1.0% | 22/22, 1.7% | 22/22, 2.2% | 22/22, 4.2% | 22/22, 0.7% | 22/22, 1.5% | 22/22, 1.5% |
| Whisper turbo | -40 | 22/22, 1.7% | 22/22, 1.5% | 22/22, 1.5% | 22/22, 2.7% | 22/22, 1.5% | 22/22, 1.5% | 22/22, 1.5% |
| Whisper turbo | -46 | 22/22, 1.7% | 22/22, 2.2% | 22/22, 2.0% | 22/22, 4.7% | 22/22, 2.0% | 22/22, 1.7% | 22/22, 1.5% |
| Whisper turbo | -49 | 22/22, 1.7% | 22/22, 1.7% | 22/22, 3.0% | 22/22, 3.5% | 22/22, 1.7% | 22/22, 1.7% | 22/22, 1.5% |
| Whisper turbo | -53 | 3/22, 66.1% | 3/22, 66.3% | 4/22, 59.4% | 4/22, 59.4% | 3/22, 66.1% | 4/22, 59.1% | 5/22, 57.1% |
| Whisper turbo | -58 | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% | 0/22, 100.0% |

### Where each take ended, after

| Engine | Case | trimmed-to-nothing | trim-missed-speech | voice-activity | silent-span-filter | engine-empty | guard | failed | delivered |
|---|---|---|---|---|---|---|---|---|---|
| Parakeet v3 | normal (22) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 22 |
| Parakeet v3 | level (924) | 140 | 0 | 20 | 0 | 20 | 109 | 0 | 635 |
| Parakeet v3 | click (54) | 0 | 0 | 12 | 0 | 0 | 4 | 0 | 38 |
| Parakeet v3 | long-tail (36) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 36 |
| Whisper turbo | normal (22) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 22 |
| Whisper turbo | level (924) | 140 | 0 | 0 | 9 | 0 | 133 | 0 | 642 |
| Whisper turbo | click (54) | 0 | 0 | 0 | 0 | 9 | 7 | 0 | 38 |
| Whisper turbo | long-tail (36) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 36 |

### Clicks and the trim

| Click before speech at | Parakeet typed | WER | Whisper typed | WER |
|---|---|---|---|---|
| -30 | 18/18 to 18/18 | 2.3% to 2.3% | 18/18 to 18/18 | 1.9% to 2.3% |
| -46 | 10/18 to 18/18 | 42.4% to 1.9% | 11/18 to 18/18 | 43.6% to 2.7% |
| -53 | 2/18 to 2/18 | 98.5% to 67.4% | 2/18 to 2/18 | 98.5% to 67.4% |

A -53 take is mostly under the trimmer's floor, so in most of them only the click is still kept. Six now keep the speech too: the two that were typed are typed in full, and the guard drops the other four.

The kept range changed on 85 of the 1097 clips, and every new range contains the old one: 41 click (up to 12.91 s longer), 32 level (0.42 s), 6 long-tail (0.20 s), 4 normal (0.07 s), 2 noise (0.06 s). The same 170 clips trim to nothing as before.

### Takes that were already typed

Every take delivered before is still delivered. The text changed on 19 of Parakeet's 609 and 15 of Whisper's 616, all of them with a longer kept range.

| Changed text | Parakeet | Whisper |
|---|---|---|
| fewer word errors | 10 | 10 |
| the same, mostly punctuation and case | 8 | 3 |
| more word errors | 1 | 2 |

The three that got worse are `say` voices at -30 whose range grew by under 0.2 s: "home before six" became "below before six" (Parakeet), and Whisper read "retreat" as "VTV" with a stray "*Squad*" in one and "meeting" as "VT" in another.

### Noise and long tails

- Nothing was typed on the 25 noise clips, before or after, and their voiced time didn't change.
- Long tails went from 35 to 36 of 36 on both. The new one is a -46 take that had 40 ms over the guard's floor and now has 1890 ms, and it types exactly what was said. No long-tail take gained a word that wasn't spoken.

### Background speech

| Engine | Level | Typed before | Words | Typed after | Words |
|---|---|---|---|---|---|
| Parakeet | -50 | 1/9 | 43 | 7/9 | 110 |
| Whisper | -50 | 1/9 | 43 | 7/9 | 111 |
| both | -56, -62, -68 | 0/27 | 0 | 0/27 | 0 |

This is the cost. Speech at -50 is between soft speech at -49 and at -53, and a level can't tell them apart.

### Takes that don't send by themselves

These are typed as usual, without the Return. All 22 sources as recorded and every -30 and -40 take still send.

| Case | Level | Pass the guard | Don't send |
|---|---|---|---|
| level | -46 | 154 | 3 |
| level | -49 | 154 | 86 |
| level | -53 | 26 | 26 |
| click | -46 | 18 | 2 |
| click | -53 | 2 | 0 |
| long-tail | -46 | 18 | 1 |
| background | -50 | 7 | 6 |
| noise | | 8 | 0 |

Every take the old rule let through still sends. A take is held back only when the second count alone let it through, and these are the same takes as at `2095387b`. Of the speech takes typed, 117 of Parakeet's 731 don't send and 118 of Whisper's 738.

Clicks with soft speech behind them pass the old count, so those takes can still send, as before. Some of them are only typed since this change, because a click used to set the trim and cut the speech off. They send too: 6 takes on Parakeet and 5 on Whisper, all click takes at -46.

### What is still left out

- At -53 the guard passes 26 of 154 takes, all real recordings, and at -58 none.
- Silero hears no speech on a few `say` takes that now pass the guard: 1 at -40, 2 at -46 and 4 at -49. Whisper types all 154 at each of those levels.

### How it was checked

The gate and trim sources of the final rule, compiled on their own, give the voiced time, the kept range and whether a take sends. The same build of `2095387b` matches the engine run's voiced time and kept range on all 2194 results. A Python copy of the final rule agrees with it on all three for all 1097 clips. The limits under "Not shown" still apply. The background clips in particular are clean copies of speech, not a TV or a person across a room.
