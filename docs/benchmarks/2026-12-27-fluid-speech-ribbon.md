# Fluid Speech Pro and Ribbon 1 against Parakeet v3 and Ultra, 2026-12-27

## Verdicts

- **Fluid Speech Pro: no-ship.** It isn't clearly better than what we ship on real speech. On read LibriSpeech it has 109 edits against 120 for v3 and 111 for Ultra, and on conversational AMI it has 180 against 182 and 179. It runs at v3's speed and didn't make up words on silence or noise, but it takes 161 MB more disk than v3, about twice the memory, and can't take the app's language hint.
- **Ribbon 1, accuracy: no-ship.** Measured with a two-line patch to a local copy of FluidAudio. It isn't clearly better than what we ship on real speech. It ties Ultra on read LibriSpeech (102 edits against 101 once number and spelling differences are levelled, 137 against 111 as scored) and on AMI (181 against 179 as scored). It does beat v3 on the 50 synthetic names clips (63 against 84), which is most of its lead on the 409 clips. It made up no words on silence or noise and runs at about v3's speed, but needs more than twice the memory. The Clean build isn't better either.
- **Ribbon 1, can we ship it: not as things stand.** It's AGPL-3.0. A closed-source use needs a paid commercial license. Mouthtype is GPL-3.0, so whether AGPL weights can ship with it or be offered as a download is a licensing call, not something this test settles. It also needs a FluidAudio change upstream or a fork.

The app, its defaults, `MouthtypeCore` and `MouthtypeMac` are unchanged. The new engine IDs (`fluid-speech-pro`, `parakeet-tdt-v3-raw`, `ribbon-1`, `ribbon-1-clean`) are bench-only. Raw data: `2026-12-27-fluid-speech-ribbon.json`.

## Machine, versions, pins

Apple M4 Pro, 48 GB, macOS 27.3.1 (26C91), Apple Swift 6.4.4, release build, FluidAudio 0.18.8.

| Model | Pin | License | Published files |
| --- | --- | --- | --- |
| Fluid Speech Pro | [`FluidVoice-Labs/fluid-speech-pro-coreml`](https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-coreml) at `3b9d38a93d606f84011e5a0a669b7ea146375a22` | CC BY 4.0 | 652 MB (622 MiB) |
| Ribbon 1 (verbatim zip) | [`OpenWhispr/ribbon-1`](https://huggingface.co/OpenWhispr/ribbon-1) at `54e728bc1eaa755c71c825240fd751088f534d08`, zip SHA-256 `4bfb8d56…1022` | AGPL-3.0, commercial license sold separately | 556 MB zip |
| Ribbon 1 Clean (zip) | same repository and commit, zip SHA-256 `314ec540…7408` | AGPL-3.0, commercial license sold separately | 556 MB zip |
| Parakeet v3 | `FluidInference/parakeet-tdt-0.6b-v3-coreml` at `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe` | CC BY 4.0 | 461 MiB on disk |
| Parakeet Ultra | `FluidInference/parakeet-ultra-coreml` at `95eaa59a39d4394f047a4dc5cce480388a60d1b6` | CC BY 4.0 | 603 MiB on disk |

The large files of Fluid Speech Pro, v3 and Ultra were checked against the SHA-256 that Hugging Face lists for those commits. Both Ribbon zips are public and ungated, and the 22 files in each match the SHA-256 list in the zip's manifest. Nothing from a model repository was run. The reference check below uses the publisher's ONNX files as data with sherpa-onnx installed from PyPI.

**Load.** 1-minute load average sampled during the two LibriSpeech runs: run 1 median 3.7, max 8.4, run 2 median 3.7, max 5.5. The latency table is run 2. Treat differences under about 10% as noise.

## How each model loads

**Fluid Speech Pro.** Its card points at a FluidAudio fork (`.fluidParakeetPro`). Upstream 0.18.8 loads it with `AsrModels.loadLocal(from:version: .v3)`: same window, 8,192-entry vocabulary and blank 8192. The one difference is the joint. It's named `JointDecision` and has no `top_k_ids` / `top_k_logits` outputs, so the bench copies it to `JointDecisionv3.mlmodelc` in its own folder. Without top-K outputs, FluidAudio silently skips the language hint's script filter. The app passes `en` to v3 to keep Latin script, and this build can't do that.

**Ribbon 1.** `loadLocal` accepts the folder, because it only checks that the vocabulary covers IDs below 8192. With the unpatched library, decoding is then wrong:

- `AsrModelVersion.blankId` is fixed at 8192 for every v3-family case, and there's no custom case.
- `AsrManager.tdtDecodeWithTimings` replaces any `TdtConfig.blankId` you pass with the version's value (`AsrManager.swift`, lines 334 to 349), so configuration can't fix it.
- Ribbon's blank is 8198. The decoder takes each real blank as an ordinary piece with no vocabulary entry and feeds it to the prediction network, and it takes piece 8192 (Greek `ς`) as blank.

The card says the same: `blankId` has to be `max(version.blankId, vocabulary.count)`. With the unpatched library a probe on 19 clips (9 `say` clips, 10 LibriSpeech) gave 92 edits in 1,229 words against 12 for v3, with whole phrases missing and output ending in runs like `....`.

## The library patch

FluidAudio 0.18.8, commit `7e73ea3099706a21cf06e478c4440d1e9cdd0830`, copied outside the repo:

```diff
diff --git a/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrManager.swift b/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrManager.swift
index 574de50a..ce1c197f 100644
--- a/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrManager.swift
+++ b/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrManager.swift
@@ -333,12 +333,14 @@ public actor AsrManager {
         // Adapt config to match the loaded model version
         // Step 1: Adapt blankId if needed (e.g. default 8192 but tdtJa needs 3072)
         var workingConfig = config
-        if config.tdtConfig.blankId != models.version.blankId {
+        // A vocabulary longer than the version's blank ID moves blank past its last piece (Ribbon 1: 8198).
+        let blankId = max(models.version.blankId, vocabulary.count)
+        if config.tdtConfig.blankId != blankId {
             let adaptedTdtConfig = TdtConfig(
                 includeTokenDuration: config.tdtConfig.includeTokenDuration,
                 maxSymbolsPerStep: config.tdtConfig.maxSymbolsPerStep,
                 durationBins: config.tdtConfig.durationBins,
-                blankId: models.version.blankId,
+                blankId: blankId,
                 boundarySearchFrames: config.tdtConfig.boundarySearchFrames,
                 maxTokensPerChunk: config.tdtConfig.maxTokensPerChunk,
                 consecutiveBlankLimit: config.tdtConfig.consecutiveBlankLimit
```

That is the only change needed. The override above was the one place on the decode path that forced 8192. The decoder reads `config.tdtConfig.blankId` everywhere (start symbol, loop, blank mask). The other use of `version.blankId`, the vocabulary coverage check in `AsrModels`, passes a longer vocabulary. Chunk merging and punctuation handling look IDs up in the vocabulary and have no 8192 limit. The fixed English blocklist IDs are all below 8192, where Ribbon's vocabulary is identical to v3's.

To repeat it, save the diff as `ribbon-blank.patch` and, from the repo root, with `FLUID` and `BUILD` two new folders outside it:

```sh
git clone https://github.com/FluidInference/FluidAudio "$FLUID"
git -C "$FLUID" checkout 7e73ea3099706a21cf06e478c4440d1e9cdd0830
git -C "$FLUID" apply "$PWD/ribbon-blank.patch"
swift package --scratch-path "$BUILD" edit FluidAudio --path "$FLUID"
swift build --scratch-path "$BUILD" -c release --product mouthtype-bench
MOUTHTYPE_BENCH_PATCHED_FLUIDAUDIO=1 CFFIXED_USER_HOME="$PWD/bench-cache/home" \
  "$BUILD/release/mouthtype-bench" run --engines parakeet-tdt-v3,parakeet-ultra,ribbon-1,ribbon-1-clean \
  --corpus OUT/c409 --english-hint --runs 3 --out OUT/ribbon409
swift package --scratch-path "$BUILD" unedit FluidAudio
git checkout Package.resolved    # unedit rewrites its originHash
```

Without the environment variable the Ribbon engines refuse to load, so a normal build can't report garbage as a score. `edit` leaves a `Packages/` link in the repo until `unedit`. Neither may be committed.

### Checking the patch first

On the 19 probe clips:

- v3 in the app, v3 without the VAD gate and Ultra gave the same text, 19 of 19, with and without the patch.
- Ribbon 1 had 9 edits against 12 for v3, no `....` and no missing phrases.
- Against the publisher's verbatim int8 ONNX package (`onnx/sherpa-onnx-ribbon-1-int8.tar.bz2`, same commit, SHA-256 `fddc7856…1c39c`) run with sherpa-onnx 2.0.4 on the CPU: 17 of 19 clips had the same words, 15 the same text, 3 words differed in total. sherpa-onnx had 12 edits against the reference.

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
| Ribbon 1 | 2.46% (206) | 2.13% | 1.05% | 15.00% | 5.89% | 1.72% |
| Ribbon 1 Clean | 2.59% (217) | 2.22% | 1.68% | 15.48% | 6.29% | 1.79% |

The Ribbon rows come from a later run in the same way, with v3 and Ultra rerun beside them: 215 and 200 edits again. The latency table below is from the earlier session. Ribbon's speed and memory are in the Ribbon section.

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

| Engine | WER (edits) | Fillers removed from both sides | Numbers and spelling levelled | WER short < 4 s | WER long | p50 ms | p95 ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Parakeet v3 (default) | 7.83% (182) | 7.67% (174) | 7.64% (177) | 8.27% | 7.69% | 40.6 | 56.0 |
| Parakeet Ultra | 7.70% (179) | 7.80% (177) | 7.16% (166) | 7.01% | 7.92% | 39.9 | 51.7 |
| Fluid Speech Pro | 7.75% (180) | 7.98% (181) | 7.03% (163) | 7.37% | 7.86% | 40.8 | 53.7 |
| Ribbon 1 | 7.79% (181) | 7.54% (171) | 7.21% (167) | 7.01% | 8.04% | | |
| Ribbon 1 Clean | 12.39% (288) | 10.41% (236) | 11.22% (260) | 12.14% | 12.47% | | |

Short is 60 clips, long is 90. The last two columns of the edit counts each change one thing. Fluid Speech Pro against v3 is 2 net edits fewer as scored (fewer on 18 clips, more on 28) and 14 fewer once levelled (fewer on 18, more on 22, sign test p 0.64). **No difference we can stand behind.**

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
| Ribbon 1 | 5.58% (38) | 7.47% (61) | 4.74% (36) | 135 |
| Ribbon 1 Clean | 4.26% (29) | 6.00% (49) | 2.50% (19) | 97 |

Ribbon 1 writes numbers as words in these three languages where the references use digits. Levelled, all edits are v3 101, Ultra 91, Fluid 95, Ribbon 93, Clean 88.

Both post-trained models have about 10% fewer edits than v3 and tie each other. 30 clips a language is too few to rank them.

## 5. Silence and noise

19 generated clips: 2, 5 and 20 s of digital silence, and white noise, brown noise, 60 Hz hum and key-like clicks at -50 and -30 dBFS, 3 and 10 s each. v3 in the app, v3 without the VAD gate, Ultra, Fluid Speech Pro, Ribbon 1 and Ribbon 1 Clean **all returned nothing on all 19.** These are synthetic. Recorded room noise, typing, music and background voices weren't tried.

## 6. Ribbon 1

### Levelled scores

Ribbon 1 writes `182`, `16th` and `1855` where LibriSpeech spells the words out, and the scorer counts each as errors. So one replacement table for numbers, UK and US spelling and open or closed compounds was applied to the reference and to every engine's output alike. It was written after reading the differences, so treat it as a second view, not as the score.

| Engine | 409 all | 409 real | 409 names | AMI | FLEURS de/fr/es |
| --- | --- | --- | --- | --- | --- |
| Parakeet v3 | 207 | 112 | 84 | 177 | 101 |
| Parakeet Ultra | 190 | 101 | 78 | 166 | 91 |
| Fluid Speech Pro | 186 | 101 | 75 | 163 | 95 |
| Ribbon 1 | 171 | 102 | 63 | 167 | 93 |
| Ribbon 1 Clean | 178 | 104 | 65 | 260 | 88 |

Paired by clip, levelled:

| Ribbon 1 against | Set | Fewer / more, net | Sign test p |
| --- | --- | --- | --- |
| Parakeet v3 | 409 all | 32 / 13, 36 fewer | 0.007 |
| Parakeet v3 | LibriSpeech | 14 / 7, 10 fewer | 0.19 |
| Parakeet Ultra | 409 all | 23 / 17, 19 fewer | 0.43 |
| Parakeet Ultra | LibriSpeech | 7 / 8, 1 more | 1.0 |
| Parakeet v3 | AMI | 22 / 30, 10 fewer | 0.33 |
| Parakeet Ultra | AMI | 20 / 24, 1 more | 0.65 |

21 of the 36 net edits against v3 are the synthetic names clips. As scored, Ribbon 1 is 26 net edits worse than Ultra on LibriSpeech (fewer on 9 clips, more on 21, p 0.04), which is the number formatting.

Target names spelled right, without boosting, of 92: v3 30, Ultra 37, Fluid 39, Ribbon 41, Clean 42. v3 with boosting gets 51. Boosting on Ribbon is untested.

### The Clean build

It has the same license and is just as open, so it was measured. It removes fillers and repeats and expands some contractions (`they're` to `they are`), which verbatim references count as errors:

- AMI: 288 edits against 181 for the verbatim build. With fillers removed from reference and output, still 236 against 171. It output none of the 56 reference fillers, the verbatim build 43.
- LibriSpeech has no fillers, and there the two are close: 143 against 137.
- 409 clips: 217 against 206 (fewer on 3 clips, more on 12).

So the AMI score says it rewrites speech, not that it hears worse. It can't be compared with verbatim engines on that set.

### Speed, memory, disk

The machine was busy with other work for most of this session, so timing was repeated one engine at a time on the 409 clips, `--runs 3`, starting only with the 1-minute load under 5 and keeping a run only if it stayed under 8. v3 and Ribbon 1 got such a run. Ultra and Ribbon 1 Clean never did. The Ultra row is the earlier session's run 2 on the same machine and clips.

| Engine | p50 ms | p95 ms | p50 short | p95 short | p50 long | p95 long | 212 s clip ms | RTFx | Peak footprint MB | Model MB | Load median / max |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Parakeet v3 | 40.4 | 106.5 | 37.0 | 39.6 | 48.7 | 111.1 | 496 | 149.1 | 89 | 461 | 3.3 / 3.7 |
| Ribbon 1 | 43.2 | 105.1 | 39.0 | 43.3 | 50.2 | 108.9 | 522 | 143.8 | 202 | 606 | 3.1 / 4.3 |
| Parakeet Ultra (earlier session) | 42.5 | 105.5 | 37.6 | 46.2 | 51.3 | 110.0 | 504 | 143.4 | 79 | 603 | 3.7 / 5.5 |

Ribbon 1 runs at about v3's speed. A few ms on p50 is within what these runs vary by.

Peak footprint held up across the loaded runs as well: on the 409 clips Ribbon 1 took 216 and 220 MB, Clean 205 and 207, v3 92 and 92, Ultra 74 and 85. On AMI it was 140, 134, 74 and 73 MB. Model MB is MiB of model files, 606 for either Ribbon build.

Two full runs of all four engines under load (median 10, max 35, then median 28, max 57) gave the same edit counts both times. Their latency isn't usable: Ribbon 1's p95 read 194 ms in one and 141 ms in the other against 105 ms on the quiet run. Clean's one first load, which compiles for CoreML, took 18 s under load. First load wasn't measured on a quiet machine.

## Limits

- Ribbon 1 ran with no language hint. The hint's script filter, vocabulary boosting, streaming preview and takes over 212 s are untested on it.
- The reference check covers the verbatim build only, on 19 English clips, against ONNX int8 and not the original NeMo checkpoint. The Clean build had no reference.
- No Greek or Cyrillic audio and no spoken code, so Ribbon's new symbol pieces (`@ _ = # +`) are untested.
- AMI is meeting speech on headset mics, not dictation. No real dictation recordings.
- Fluid Speech Pro with a language hint, script filtering, vocabulary boosting, streaming preview and takes over 212 s are untested.
- Latency was measured on a Mac with other processes running. Ribbon 1 Clean has no quiet timing, and neither does Ultra in the Ribbon session. No Neural Engine power figures.
- Only three of the 24 non-English languages, and no Cyrillic or Greek.
