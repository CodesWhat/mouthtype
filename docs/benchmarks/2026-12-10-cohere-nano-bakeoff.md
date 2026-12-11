# Cohere Transcribe 2.0 Nano bake-off, 2026-12-10 (MOD-5)

Apple M4 Pro, 48 GB, macOS 27.2.1, FluidAudio 0.18.6, `--english-hint`, 3 timed runs per clip after one warm-up, release build of `mouthtype-bench`. Raw per-clip data: `2026-12-10-cohere-nano-bakeoff.json`.

Machine load: 1-minute load average sampled every 30 s through the run, median 1.5, max 5.1, nothing of ours running alongside. Latency is comparable to the 11-29 idle report (v3 median 40 ms here, 52 ms there).

Cohere is bench-only. `CohereNanoEngine` lives in `Sources/mouthtype-bench/BakeoffEngines.swift`, is not in `EngineCatalog`, and the app and its default engine are untouched.

## What was run

- Cohere Transcribe 2.0 Nano (450M, Apache-2.0) through FluidAudio's `CoherePipeline.transcribeLong`: INT8 encoder plus FP16 static decoder from the `q8` folder, verbatim transcript mode, plain greedy decoding. Hugging Face repo `FluidInference/cohere-transcribe-2.0-nano-coreml` at the pinned commit `98f452ae43451bd13c66d9a9ef697f439c5e8a61` (`main` on 2026-12-10), installed through `ModelRegistry.revisionOverrides`.
- Two engine ids on the same files: `cohere-nano-en` passes `language: .english`, `cohere-nano-auto` passes `nil` so the model detects the language.
- Parakeet TDT 0.6B v3 (shipped default) and Parakeet Ultra 0.6B, same harness, same run.

## Corpus

The pinned 409-clip corpus from #657 and #658: 300 LibriSpeech test-clean utterances, 9 synthetic daily-use clips, 50 plain and 50 tricky-name sentences in two `say` voices. 2,968 s of audio, 8,363 reference words. Built with `python3 -I scripts/bakeoff-corpus.py --librispeech OUT bench-cache/corpus`, which checks every real clip against `scripts/bakeoff-librispeech-manifest.json`.

Short means under 4 s: 177 clips, 1,495 reference words. Long is 4 s and up: 232 clips, 6,868 words.

```sh
mouthtype-bench corpus bench-cache/corpus
python3 -I scripts/bakeoff-corpus.py --librispeech /tmp/bakeoff-409 bench-cache/corpus
mouthtype-bench run --engines parakeet-tdt-v3,parakeet-ultra,cohere-nano-en,cohere-nano-auto --corpus /tmp/bakeoff-409 --english-hint
```

## Results

| Engine | WER all (edits / 8363) | WER real (300) | WER plain | WER names | WER short < 4 s (edits / 1495) | WER long (edits / 6868) |
|---|---|---|---|---|---|---|
| Parakeet TDT 0.6B v3 (shipped default) | 2.56% (214) | 1.87% (120) | 1.26% (6) | 20.00% (84) | 6.96% (104) | 1.60% (110) |
| Parakeet Ultra 0.6B | 2.39% (200) | 1.73% (111) | 1.47% (7) | 18.57% (78) | 6.69% (100) | 1.46% (100) |
| Cohere Nano, `en` passed | 2.30% (192) | 1.62% (104) | 1.47% (7) | 18.57% (78) | 6.56% (98) | 1.37% (94) |
| Cohere Nano, auto language | 2.30% (192) | 1.62% (104) | 1.47% (7) | 18.57% (78) | 6.56% (98) | 1.37% (94) |

| Engine | p50 ms | p95 ms | p50 short | p95 short | p50 long | p95 long | 212 s clip ms | RTFx | Peak RSS MB | Peak footprint MB | Model MB | Warm load s |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Parakeet TDT 0.6B v3 | 40.2 | 104.2 | 36.5 | 39.2 | 48.3 | 107.5 | 493 | 149.9 | 201 | 93 | 461 | 0.14 |
| Parakeet Ultra 0.6B | 40.4 | 100.1 | 36.9 | 38.6 | 47.6 | 104.0 | 494 | 152.2 | 179 | 69 | 603 | 0.12 |
| Cohere Nano, `en` passed | 143.8 | 329.4 | 117.6 | 136.3 | 201.6 | 349.4 | 4,264 | 39.5 | 178 | 145 | 516 | 0.24 |
| Cohere Nano, auto language | 142.8 | 328.0 | 117.5 | 136.3 | 201.5 | 349.6 | 4,266 | 39.5 | 180 | 147 | 516 | 0.24 |

p50 and p95 are over per-clip median latency (the median of the 3 timed runs), for all 409 clips, then for the short and long subsets. RTFx is total audio seconds over summed per-clip median processing seconds. Peak RSS and footprint are the warm worker process after the whole corpus. Model MB is the size on disk of the folder the engine loads. Nano's first download took 10.9 s on this connection.

Paired by clip against v3 (clips where edits differ): Nano has fewer edits on 50 and more on 31; Ultra fewer on 27 and more on 14. On short clips Nano is fewer on 19 and more on 15; on long clips fewer on 31 and more on 16.

## Notes

- `en` passed and auto language produced byte-identical transcripts on all 409 clips. The known weakness (worse WER under 4 s when the language is not given) did not show: detection was right on all 177 short clips. The corpus is English only, so this says nothing about other languages or code-switching.
- Nano writes modern spelling and punctuation ("southeast", "today", "halfway"), where LibriSpeech references have "south east", "to day", "half way". Its biggest per-clip losses to v3 are those, two edits each. The real-speech gap in its favor is measured with that handicap.
- Nano is slower at every size. The cost grows with length: about +80 ms on a short clip, +150 ms on a typical long one, and 4.3 s against 0.5 s on the 212 s clip, which `transcribeLong` runs as several 35 s windows.
- Harness catch: called straight from the worker's main-thread loop, Nano's footprint grew about 13 MB per call until CoreML ran out of IOSurface memory (an `NSGenericException` after a few hundred calls). The engine now runs each call in its own `Task.detached`, which frees what CoreML autoreleases; footprint then stays flat (57 MB after 100 calls against 1.3 GB). The numbers above are from that fixed build. The Parakeet engines do not show the growth.
- Not measured: Cohere Transcribe 2.0 full (3.7 GB FP16 encoder, not a dictation-size model), the f16 Nano encoder, `clean` transcript mode, languages other than English, and conversational or microphone speech.

## Verdict

Don't offer Nano. It does beat v3 on our clips, 192 edits against 214 (2.30% against 2.56%), and fewer edits on both short and long clips, but nearly all of that is on read LibriSpeech (16 of the 22 edits), it ties Ultra within 8 edits, and on our own plain-sentence clips it is one edit worse than v3. It costs 3.5x the latency at the median (144 ms against 40 ms), about 4 s on a long dictation, plus 52 MB more footprint and 55 MB more model, for features (punctuation, language detection, clean mode) that mostly overlap the app's own cleanup stage. A 0.26 point gain doesn't pay for that. If we revisit it, it should be against a corpus of real microphone and conversational speech, and against a non-English set if multilingual dictation grows.
