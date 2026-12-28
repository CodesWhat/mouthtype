# Soft speech, 2026-12-28

Which gate drops a softly spoken take, and whether noise or background speech gets typed. This measures the app as it is. No results yet.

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

## Limits

- Scaled and synthetic audio is not real whispering. The `say` Whisper voice isn't a person either.
- Scaling a recording scales its own room noise with it. A real soft voice has a worse signal to noise ratio than a turned-down loud one.
- No microphone, so nothing here covers mic gain, distance or the sound of the start cue through the room.
- The trim, pipeline order and word time shift are repeated in the bench, because the pipeline lives in the app target.

## Results

Machine and build:

### Delivered takes and WER by level

| Engine | Speech | Level | Noise | SNR | Delivered | WER |
|---|---|---|---|---|---|---|

### Where each take stopped

| Engine | Case | trimmed-to-nothing | trim-missed-speech | voice-activity | silent-span-filter | engine-empty | guard | failed | delivered |
|---|---|---|---|---|---|---|---|---|---|

### Text from noise-only clips

| Engine | Clip | Text |
|---|---|---|

### Background speech that got through

| Engine | Level | Typed | Words |
|---|---|---|---|
