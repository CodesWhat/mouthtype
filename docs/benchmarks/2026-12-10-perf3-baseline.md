# PERF-3 baseline: release-to-final on long takes, 2026-12-10

Apple M4 Pro, 48 GB, macOS 27.2.1, Parakeet TDT 0.6B v3 (English hint), FluidAudio 0.18.6, release build of `mouthtype-bench long-take --mode whole`, 5 timed runs per fixture after one warm-up. Raw data: `2026-12-10-perf3-baseline.json`.

Machine load: 1-minute load average was 8.27 when the main run started (4.71 after it). The window curve and the paced check started at 4.16 and 4.39. Nothing of ours was building or testing during any of them. Run-to-run spread is under 2% (p95 within 1% of the median everywhere except the noise take, 4%).

Release-to-final here is key-up to text on the whole-take path, in the order the app runs it: `AudioFeatures.compute`, the archive WAV write, `voicedRange`, the trim copy, then one `engine.transcribe` over the trimmed take (ASR and VAD run in parallel inside it). Store writes, the transcript guard and cleanup come after and are not in these numbers. The same stages now carry os_signpost intervals in the app (subsystem `com.codeswhat.mouthtype`, category `take-stages`).

## Fixtures

Built from the pinned 409-clip corpus (`scripts/bakeoff-corpus.py --librispeech`; manifest revision `71cacbfb7e2354c4226d01e70d77d5fca3d04ba1`, 300 real clips in manifest order, then the synthetic and custom clips by name), seed 7, so every build is byte-identical (the digests are in the JSON). Clips are concatenated with seeded gaps of 0.2 to 0.6 s, plus a 1 to 2.5 s paragraph pause about every 45 s. A clip that would overshoot the target is skipped, so a take lands just under its length and never cuts speech. All three plain takes stay inside the 300 real clips.

| Fixture | Audio | Clips | Pauses | Reference words |
|---|---|---|---|---|
| plain 60 s | 60.5 s | 5 | 3 gaps, 1 paragraph | 157 |
| plain 5 min | 299.2 s | 40 | 33 gaps, 6 paragraph | 773 |
| plain 20 min | 1199.8 s | 154 | 129 gaps, 24 paragraph | 3,206 |
| no pause, 5 min | 299.7 s | 43 | 42 gaps, none over 0.6 s | 793 |
| noise stretches, 5 min | 298.9 s | 37 | 31 gaps, 5 paragraph, 2 noise stretches (8 to 20 s) | 709 |
| late loud event, 5 min | 299.2 s | 40 | as plain, plus a 0.3 s burst at 0.9 amplitude after 90% of the take | 773 |

## Release-to-final by stage

Median of 5 runs, milliseconds. ASR and VAD are timed alone in a second pass on the same trimmed audio, because inside the engine they overlap.

| Take | Features | WAV write | voicedRange | Trim | Engine call | Release-to-final (median / p95) | ASR alone | VAD alone |
|---|---|---|---|---|---|---|---|---|
| 60 s | 1 | 2 | 0 | 0 | 178 | **182** / 183 | 181 | 36 |
| 5 min | 6 | 6 | 1 | 0 | 755 | **769** / 777 | 755 | 178 |
| 20 min | 27 | 22 | 4 | 1 | 2,833 | **2,890** / 2,900 | 2,800 | 715 |
| no pause, 5 min | 7 | 6 | 1 | 0 | 863 | 877 / 888 | 868 | 178 |
| noise stretches, 5 min | 6 | 6 | 1 | 0 | 1,645 | 1,659 / 1,727 | 1,626 | 179 |
| late loud event, 5 min | 7 | 6 | 1 | 0 | 757 | 771 / 774 | 748 | 178 |

The engine call is ASR plus a small remainder (the ASR timing in the second pass lands within about 1% of it), since VAD finishes well before ASR. At 20 min the four stages around the engine total 54 ms, 2% of the wait. The rest is ASR. No fixture changed text between runs: all five runs of every fixture gave identical text (zero exact-text edits against run 1).

Other findings from the adversarial takes:

- Noise-only stretches (two of them, 8 to 20 s each) double the ASR time at 5 min, 1.63 s against 0.76 s, with no extra speech to decode. Scaled to 20 min, a noisy take would land near 6 s (an extrapolation, not a measurement). This is the case where a segment cut is least likely to be found, too.
- The loud late event did not change timing (771 against 769 ms) or text. The head-origin effect on the trim is a PR2 concern and is not visible here.
- The no-pause take costs 14% more than the plain one (877 against 769 ms) and shows what the fallback path looks like when no cut qualifies. The longest pause in it is exactly 0.6 s, so even the relaxed 0.6 s rule has nothing to cut at.

WER against the reference (corpus-level, normalized; LibriSpeech read speech): 0.64% at 60 s (1 edit in 157 words), 3.10% at 5 min (24 in 773), 2.12% at 20 min (68 in 3,206). This is the number any incremental path has to match or beat. The exact text of each take is in the JSON for the byte-for-byte parity check in PR2.

## Window curve and the engagement threshold

Whole-take engine call (ASR and VAD together), median of 5 runs, plain takes:

| Audio | 10 s | 15 s | 18 s | 30 s | 44 s | 60 s | 89 s | 118 s | 180 s | 420 s |
|---|---|---|---|---|---|---|---|---|---|---|
| Engine ms | 49 | 61 | 108 | 132 | 150 | 178 | 303 | 351 | 508 | 1,120 |

Cost is one step at the 15 s window boundary (61 to 108 ms), then roughly linear at 2.5 to 2.9 ms per audio second. Under the design's rule (smallest N where the ASR+VAD stage is over 150 ms), the crossing on this machine is 45 s. **Recommended N = 45 s** for the engagement threshold, one constant. This is the only Mac measured. The design asks for the slowest supported Mac, so the M1-class run before the default flips should re-check it: if the engine call there is 2 to 3 times slower, N drops to about 20 to 30 s, which is where the design's draft value of 30 s came from. Going lower than the measured crossing only costs background ANE time.

## Segment limits

**L_max = 28 windows, about 6 min; L_min = 3 min.** Both stand as the design wrote them, and this data does not argue for moving either.

- The 32-window cache cap at a stride of about 12.9 s covers about 6.9 min. 28 windows is 6.0 min, which leaves headroom under the cap.
- A cold decode of a segment that size costs about 0.93 s (interpolating 755 ms at 5 min and 1,120 ms at 7 min). That is the worst release cost the segmented path can hit when a segment has to be decoded from scratch, and it already beats today's 2.9 s at 20 min. With the cache warm the release pass is the last 1 to 2 windows plus merge and repair, which PR2 measures.
- At 3 min a cold decode is about 0.5 s, so cutting earlier than L_min buys little and adds seams. 3 min is also long enough that the first cut qualifies on the first paragraph pause after it, since paragraph pauses come about every 45 s.

## Vocabulary boost

Same engine call with the 28 names from `scripts/boost-eval-clips.py` set as the bias. The fixtures hold LibriSpeech speech with none of those names, so this measures the cost of the rescoring pass and the timeout, not recall. Timeouts are read from the process's own log (the 1.5 s cap in `VocabularyBooster`).

| Take | Engine call, no boost | Engine call, boost on | Added | Per audio minute | Timed out |
|---|---|---|---|---|---|
| 60 s | 178 ms | 267 ms | +89 ms | 88 ms | no, 0 of 5 |
| 5 min | 755 ms | 1,123 ms | +368 ms | 74 ms | no, 0 of 5 |
| 20 min | 2,833 ms | 4,324 ms | +1,491 ms | 1.5 s cap | **yes, 5 of 5** |

The boost does not time out at 60 s. It does at 20 min, every run: the call waits the full 1.5 s, then drops the rescoring result and keeps the plain text, so a 20 min take with names turned on pays 1.5 s extra and gets no boost. At 74 to 88 ms per audio minute the cutoff falls at roughly 17 to 20 min, so takes shorter than about 15 min are still boosted. The abandoned rescoring pass had finished before the next run each time, so runs did not skip each other. Boosted text matched unboosted text on all runs (no names in the audio), so no replacement was exercised.

## CPU, memory and capture

- Release CPU (user plus system, median over the release window): 0.39 s at 60 s, 1.87 s at 5 min, 7.74 s at 20 min. That is 2.1x, 2.4x and 2.7x the wall time, so the whole-take decode already runs on several cores at release.
- Peak footprint over the whole process (engine, boost model, the second ASR and VAD managers for the split pass): 588 MB. Footprint at the end of a release run ranged from 261 to 574 MB depending on fixture order and CoreML caches, so it is not a stable per-take figure.
- Capture-side cost on the whole-take path is the feeder only. A paced 60 s capture (real time, chunks of 160 ms) used 0.07 s of CPU, and a paced run gave the same text and a similar release-to-final (202 and 231 ms against 182 ms unpaced; that run started at load 4.4 and took 2 runs). Nothing decodes during capture today, so there is no background CPU or ANE time to report. The paced feeder is in place for PR2's `--mode incremental`.

## Verdict

Build PR2, but the case is the long tail, not the common take. At 20 min the wait is 2.9 s, not the 8 to 12 s the review estimated, and 97% of it is ASR (2.8 s). The stages the review also blamed, features, WAV, the two scans and the trim copy, add up to 54 ms at 20 min, so the cheap option-E fixes on their own (one voicedRange scan, a lazy trim copy, an incremental VAD gate) would save under 60 ms and are not worth a PR by themselves. They are still worth folding into PR2 because the VAD pass is 0.7 s at 20 min. The wait is 0.18 s at 60 s and 0.77 s at 5 min, so takes under about 3 min stay under half a second and gain nothing. What does justify PR2 is the 20 min take: it is over the 1.5 s line, it climbs to about 6 s when the take carries noise stretches, and with Names turned on it takes 4.3 s and silently loses the boost to the 1.5 s timeout. PR2's own bar (20 min release ASR+VAD under 1 s and no more than twice the 60 s figure, 356 ms) is reachable only by decoding during capture, so keep that bar. Keep the PR2 scope narrow: N = 45 s, L_min 3 min, L_max 6 min, Parakeet unboosted only, and PR4 (boost per segment) only if the timeout on long boosted takes matters to Scott.

## Not measured

- M1-class Mac: only this M4 Pro was available, so the N recommendation is from one machine.
- Incremental and background numbers: this is PR1, the whole-take path only.
- Boost recall: the fixtures have no names, so name recall under the timeout is a PR4 question.
- The controller's second `voicedRange` scan in `awaitEngine` (an extra 4 ms at 20 min) is not in the table, since it only runs while the engine is loading.
- Store writes, the transcript guard and cleanup after the engine call.

## Reproduce

```sh
python3 -I scripts/bakeoff-corpus.py --librispeech /tmp/bakeoff-409 bench-cache/corpus
swift build -c release --product mouthtype-bench
.build/out/Products/Release/mouthtype-bench long-take --corpus /tmp/bakeoff-409 --mode whole --durations 60,300,1200 --json out.json
.build/out/Products/Release/mouthtype-bench long-take --corpus /tmp/bakeoff-409 --durations 10,15,20,30,45,90,120,180,420 --no-adversarial --no-boost
```

Add `--paced` to hold each capture chunk until its audio would have been spoken (and `--speed` to play it faster than real time).
