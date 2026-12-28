# Fluid Speech Pro and Ribbon 1 against Parakeet v3 and Ultra, 2026-12-27

## Verdicts

- **Fluid Speech Pro: no-ship.** It isn't clearly better than what we ship on real speech. On read LibriSpeech it has 109 edits against 120 for v3 and 111 for Ultra, and on conversational AMI it has 180 against 182 and 179. It runs at v3's speed and didn't make up words on silence or noise, but it takes 161 MB more disk than v3, about twice the memory, and can't take the app's language hint.
- **Ribbon 1: no-ship, not measured.** FluidAudio 0.18.8 can't decode it without a library change. Its blank ID is 8198 and the library forces 8192.

The app, its defaults, `MouthtypeCore` and `MouthtypeMac` are unchanged. Both new engine IDs (`fluid-speech-pro`, `parakeet-tdt-v3-raw`) are bench-only. Raw data: `2026-12-27-fluid-speech-ribbon.json`.

## Machine, versions, pins

Apple M4 Pro, 48 GB, macOS 27.3.1 (26C91), Apple Swift 6.4.4, release build, FluidAudio 0.18.8.

| Model | Pin | License | Published files |
| --- | --- | --- | --- |
| Fluid Speech Pro | [`FluidVoice-Labs/fluid-speech-pro-coreml`](https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-coreml) at `3b9d38a93d606f84011e5a0a669b7ea146375a22` | CC BY 4.0 | 652 MB (622 MiB) |
| Ribbon 1 (verbatim zip) | [`OpenWhispr/ribbon-1`](https://huggingface.co/OpenWhispr/ribbon-1) at `54e728bc1eaa755c71c825240fd751088f534d08`, zip SHA-256 `4bfb8d56…1022` | AGPL-3.0, commercial license sold separately | 556 MB zip |
| Parakeet v3 | `FluidInference/parakeet-tdt-0.6b-v3-coreml` at `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe` | CC BY 4.0 | 461 MiB on disk |
| Parakeet Ultra | `FluidInference/parakeet-ultra-coreml` at `95eaa59a39d4394f047a4dc5cce480388a60d1b6` | CC BY 4.0 | 603 MiB on disk |

The large files of Fluid Speech Pro, v3 and Ultra were checked against the SHA-256 that Hugging Face lists for those commits. Nothing from a model repository was run.

**Load.** 1-minute load average sampled during the two LibriSpeech runs: run 1 median 3.7, max 8.4, run 2 median 3.7, max 5.5. The latency table is run 2. Treat differences under about 10% as noise.

## How each model loads

**Fluid Speech Pro.** Its card points at a FluidAudio fork (`.fluidParakeetPro`). Upstream 0.18.8 loads it with `AsrModels.loadLocal(from:version: .v3)`: same window, 8,192-entry vocabulary and blank 8192. The one difference is the joint. It's named `JointDecision` and has no `top_k_ids` / `top_k_logits` outputs, so the bench copies it to `JointDecisionv3.mlmodelc` in its own folder. Without top-K outputs, FluidAudio silently skips the language hint's script filter. The app passes `en` to v3 to keep Latin script, and this build can't do that.

**Ribbon 1.** `loadLocal` accepts the folder, because it only checks that the vocabulary covers IDs below 8192. Decoding is then wrong:

- `AsrModelVersion.blankId` is fixed at 8192 for every v3-family case, and there's no custom case.
- `AsrManager.tdtDecodeWithTimings` replaces any `TdtConfig.blankId` you pass with the version's value (`AsrManager.swift`, lines 334 to 349), so configuration can't fix it.
- Ribbon's blank is 8198. The decoder takes each real blank as an ordinary piece with no vocabulary entry and feeds it to the prediction network, and it takes piece 8192 (Greek `ς`) as blank.

The card says the same: `blankId` has to be `max(version.blankId, vocabulary.count)`. That is a change to the library.

A probe on 19 clips (9 `say` clips, 10 LibriSpeech) shows it: 92 edits in 1,229 words against 12 for v3, with whole phrases missing and output ending in runs like `....`. It isn't a measurement of the model. The clean build has the same vocabulary and blank according to the card and wasn't downloaded.

## Command

```sh
export CFFIXED_USER_HOME=$PWD/bench-cache/home   # keeps every model cache out of the real Application Support
python3 -I scripts/bakeoff-corpus.py --librispeech OUT/c409 bench-cache/corpus
python3 -I scripts/bakeoff-corpus.py --ami OUT/ami
python3 -I scripts/bakeoff-corpus.py --fleurs OUT/fleurs
python3 -I scripts/bakeoff-corpus.py --silence OUT/silence
mouthtype-bench run --engines parakeet-tdt-v3,parakeet-ultra,fluid-speech-pro \
  --corpus OUT/c409 --english-hint --runs 3 --out OUT/asr409      # same for OUT/ami
mouthtype-bench run --engines parakeet-tdt-v3,parakeet-ultra,fluid-speech-pro \
  --corpus OUT/fleurs --runs 1 --out OUT/fleurs-report            # no hint
mouthtype-bench engine-worker ENGINE --mode full --corpus OUT/silence --runs 1 --english-hint --result OUT/ENGINE.json
```

The 409-clip corpus was the 12-23 copy, with all 300 LibriSpeech files matching the manifest. As on 12-23, v3 is the app's engine (Silero VAD gate, `en` hint). Ultra and Fluid Speech Pro run the model alone with no hint.

## 1. The 409 clips

| Engine | WER all (edits / 8363) | WER real | WER plain | WER names | WER short < 4 s | WER long |
| --- | --- | --- | --- | --- | --- | --- |
| Parakeet v3 (default) | 2.57% (215) | 1.87% | 1.26% | 20.00% | 6.96% | 1.62% |
| Parakeet Ultra | 2.39% (200) | 1.73% | 1.47% | 18.57% | 6.69% | 1.46% |
| Fluid Speech Pro | 2.32% (194) | 1.70% | 1.26% | 17.86% | 6.35% | 1.44% |

| Engine | p50 ms | p95 ms | p50 short | p95 short | p50 long | p95 long | 212 s clip ms | RTFx | Peak footprint MB | Model MB | Warm load s | First load s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Parakeet v3 (default) | 42.6 | 106.8 | 37.9 | 41.8 | 50.9 | 110.7 | 506 | 143.9 | 97 | 461 | 0.14 | 13.7 |
| Parakeet Ultra | 42.5 | 105.5 | 37.6 | 46.2 | 51.3 | 110.0 | 504 | 143.4 | 79 | 603 | 0.13 | 9.6 |
| Fluid Speech Pro | 41.8 | 105.0 | 37.8 | 41.4 | 48.5 | 107.8 | 526 | 147.3 | 174 | 622 | 0.13 | 8.2 |

p50 and p95 are over per-clip medians, nearest-rank p95. Short is under 4 s (177 clips), long is 4 s and up (232). Model MB is MiB of published files; the bench folder for Fluid Speech Pro also holds the 12 MiB copy of the joint. First load is one load from a new folder, so CoreML compiles. Run 1 had the same edit counts, p50 40.6, 44.9 and 42.3 ms and footprint 90, 72 and 178 MB.

The footprint gap is the model, not the load path: Ultra loaded through `loadLocal` peaked at 74 MB on the AMI clips against 69 MB the normal way, and Fluid Speech Pro at 112 MB.

Paired by clip (clips where edit counts differ):

| Fluid Speech Pro against | All: fewer / more, net | Real: fewer / more, net | Sign test p, real |
| --- | --- | --- | --- |
| Parakeet v3 | 32 / 13, 21 fewer | 20 / 10, 11 fewer | 0.10 |
| Parakeet Ultra | 10 / 5, 6 fewer | 5 / 3, 2 fewer | 0.73 |

**Real clips, where they differ.** Against v3, the 11 net edits are about 12 fewer real word errors, offset by 1 more from formatting.

| Kind | Examples (reference → output) |
| --- | --- |
| v3 wrong, Fluid right | `my pursuits` → `mursuits`; `pond` → `pawn`; `ichthyosaurus` → `ithyosaurus`; `cavern` → `cabin`; `not` → `nod`; `raoul` → `rao`; `starlit` → `starl`; inserted `and`, `that`, `but` |
| Fluid wrong, v3 right | `saline` → `sailing`; `they` → `there`; `to` → `through`; `I` → `it`; dropped `a` |
| Formatting only, counted against Fluid | `eighteen fifty five` → `1855` (3 edits); `under surface` → `undersurface`; `travelers` → `travellers`; `fleecy` → `fleecey` |
| Formatting only, counted against v3 | `skeptical` → `sceptical` against a reference of the other spelling; `disk`/`disc`; `colour`/`color`; `for ever`/`forever`; `honor`/`honour` |

About 12 words in 6,428 is 0.2 points on read audiobooks, and only 2 over Ultra. That is noise.

## 2. Conversational speech (AMI)

150 utterances of 2 to 30 s from the AMI test split, individual headset mics, CC BY 4.0, pinned in `scripts/bakeoff-ami-manifest.json` (5 from each of 30 evenly spaced pages of 100 rows). 2,324 reference words, fillers included. `--english-hint --runs 3`.

| Engine | WER (edits) | Fillers removed from both sides | Numbers and UK/US spelling levelled | WER short < 4 s | WER long | p50 ms | p95 ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Parakeet v3 (default) | 7.83% (182) | 7.67% (174) | 7.79% (181) | 8.27% | 7.69% | 40.6 | 56.0 |
| Parakeet Ultra | 7.70% (179) | 7.80% (177) | 7.44% (173) | 7.01% | 7.92% | 39.9 | 51.7 |
| Fluid Speech Pro | 7.75% (180) | 7.98% (181) | 7.31% (170) | 7.37% | 7.86% | 40.8 | 53.7 |

Short is 60 clips, long is 90. The last two columns of the edit counts each change one thing. Fluid Speech Pro against v3 is 2 net edits fewer as scored (fewer on 18 clips, more on 28) and 11 fewer once levelled (fewer on 18, more on 24, sign test p 0.44). **No difference we can stand behind.**

What differs:

- Ultra and Fluid Speech Pro write digits (`16 to 25`, `40%`, `0.01`) where the reference spells them out, and v3 mostly doesn't.
- v3 lost the end of one take (`For the snail. Yeah.` for "for the snail yeah mm-hmm we have the snail shell") and turned "'cause they use them quite frequently in watches" into `'Cause I'm not sure.` The other two got both.
- All three keep most fillers: 55, 47 and 50 of 56 (v3, Ultra, Fluid).
- All three mostly fail the same way on overlapping speech and false starts.

## 3. Custom words

The bench can only boost the app's own engines (`VocabularyBiasing`: Parakeet v2 and v3, and Whisper). `--boost-terms` does nothing for Ultra or Fluid Speech Pro, and nothing was built to change that. So **boosting on the new model is untested.** From the code, the app's boost rescores the text using token timings and audio with its own CTC model, which doesn't depend on the joint's top-K outputs, but that needs a test before anyone relies on it.

On the 50 `say` names clips and 50 plain clips, v3 only, with the 28 target names:

| v3 | Names WER | Target names spelled right | Plain WER | p50 ms |
| --- | --- | --- | --- | --- |
| Boost off | 20.00% (84) | 30 of 92 | 1.26% (6) | 38 |
| Boost on | 13.33% (56) | 51 of 92 | 1.26% (6), no transcript changed | 52 |

Without boosting, Ultra spells 37 of 92 and Fluid Speech Pro 39 of 92. Both are far below v3 with boosting.

## 4. German, French, Spanish (FLEURS)

First 30 distinct sentences in each FLEURS test archive, no language hint, one run. Edits in brackets.

| Engine | German (681 words) | French (817 words) | Spanish (760 words) | All edits |
| --- | --- | --- | --- | --- |
| Parakeet v3 | 5.14% (35) | 6.73% (55) | 3.03% (23) | 113 |
| Parakeet Ultra | 4.11% (28) | 6.49% (53) | 2.63% (20) | 101 |
| Fluid Speech Pro | 4.41% (30) | 6.00% (49) | 3.03% (23) | 102 |

Both post-trained models have about 10% fewer edits than v3 and tie each other. 30 clips a language is too few to rank them.

## 5. Silence and noise

19 generated clips: 2, 5 and 20 s of digital silence, and white noise, brown noise, 60 Hz hum and key-like clicks at -50 and -30 dBFS, 3 and 10 s each. v3 in the app, v3 without the VAD gate, Ultra and Fluid Speech Pro **all returned nothing on all 19.** These are synthetic. Recorded room noise, typing, music and background voices weren't tried.

## Limits

- Ribbon 1's accuracy, speed and clean mode are unmeasured.
- AMI is meeting speech on headset mics, not dictation. No real dictation recordings.
- Fluid Speech Pro with a language hint, script filtering, vocabulary boosting, streaming preview and takes over 212 s are untested.
- Latency was measured on a Mac with other processes running. No Neural Engine power figures.
- Only three of the 24 non-English languages, and no Cyrillic or Greek.
