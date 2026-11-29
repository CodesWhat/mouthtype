# ASR bake-off, idle machine, 2026-11-29 (FU-3a)

Apple M4 Pro, 48 GB, macOS 27.2.1, FluidAudio 0.18.4, `--english-hint`, 3 timed runs per clip after one warm-up, release build of `mouthtype-bench`. Raw per-clip data: `2026-11-29-asr-bakeoff-idle.json`.

Machine load: 1-minute load average sat at 5 to 7 during the run (8 to 11 right after it) on a shared machine, with no builds or test runs of ours going. That is much quieter than the 11-26 run, which had parallel builds going. Latency here is about 10x lower than 11-26 (median 45 ms against 477 ms), so the old latency column was mostly contention. Models are the same Hugging Face repos the app fetches.

## Corpus

409 clips, 3.4x the 119 of the 11-26 run: 300 real LibriSpeech test-clean utterances (the first 300 rows of the Hugging Face `openslr/librispeech_asr` clean/test split, 6,428 reference words), 9 synthetic daily-use clips, 50 plain and 50 tricky-name sentences spoken by `say` in two voices (Samantha, Daniel). 2,974 s of audio, 8,363 reference words. The synthetic and custom parts come from `scripts/bakeoff-corpus.py` unchanged; the extra real clips were fetched with the same rows endpoint `mouthtype-bench corpus` uses, just with a longer page, and merged into the corpus directory.

### Reproduce

`scripts/bakeoff-corpus.py --librispeech` rebuilds this corpus. The 300 real clips come from `scripts/bakeoff-librispeech-manifest.json`, which pins the dataset revision (`71cacbfb7e2354c4226d01e70d77d5fca3d04ba1`), the row order, each clip's reference text and its SHA-256. A download that doesn't match aborts the build and removes the output directory. The run above used an unpinned throwaway fetch, so a rebuilt corpus is the same selection but not guaranteed byte-identical to it.

```sh
mouthtype-bench corpus bench-cache/corpus
python3 -I scripts/bakeoff-corpus.py --librispeech /tmp/bakeoff-409 bench-cache/corpus
mouthtype-bench run --engines parakeet-tdt-v3,parakeet-ultra,nemotron-unified --corpus /tmp/bakeoff-409 --english-hint
```

Without `--librispeech` the script builds the original 119-clip set. `python3 -I scripts/bakeoff-corpus.py --write-librispeech-manifest` re-pins the manifest from the live dataset, for deliberately changing the corpus.

## Results

| Engine | WER all (edits / 8363 words) | WER real (300 clips) | WER plain | WER names | Median ms | RTFx | Peak RSS MB | Peak footprint MB | Model MB |
|---|---|---|---|---|---|---|---|---|---|
| Parakeet TDT 0.6B v3 (shipped default) | 2.56% (214) | 1.87% (120) | 1.26% | 20.00% | 51.6 | 106.6 | 225 | 103 | 461 |
| Parakeet Ultra 0.6B | 2.39% (200) | 1.73% (111) | 1.47% | 18.57% | 47.5 | 126.3 | 187 | 84 | 612 |
| Nemotron Unified ASR 0.6B (offline, en) | 2.43% (203) | 1.60% (103) | 1.47% | 21.43% | 55.2 | 106.2 | 117 | 72 | 602 |

Median ms is the median of per-clip median latency over all clips. RTFx is total audio seconds over summed per-clip median processing seconds. Peak RSS and footprint are the warm worker process after the whole corpus. On the longest clip (212 s synthetic) v3 and Ultra both took 521 ms and Nemotron 1,520 ms.

Paired by clip against v3: Ultra has fewer edits on 27 clips and more on 14 (41 differ); Nemotron is fewer on 35 and more on 28.

## Not measured

- Fluid Speech Mini: not in FluidAudio 0.18.4. The checkout in `.build/checkouts/FluidAudio` has no Mini model id, `AsrModelVersion` case or manager (its ASR sources are Canary, Cohere, LFM3Audio, NemotronTranscribeLite, Paraformer, Parakeet and SenseVoice), so the bench has nothing to load. No loader was written.
- Nemotron streaming latency (first partial, final): `mouthtype-bench` only runs whole-clip transcription. The bench's Nemotron engine is the offline pass, and nothing in the harness feeds audio in chunks or records partial-result times, so there is no streaming number. FluidAudio's `StreamingUnifiedAsrManager` is the path a live preview would use; measuring it needs a new bench engine, which is outside this item.

## Recommendation

Don't swap. The three models are within 14 edits of each other on 8,363 words (2.39% to 2.56%), and every gap is on real LibriSpeech speech or the synthetic tricky-name set, not on the plain sentences, where v3 is the best by a single edit. Ultra beats v3 by 14 edits overall and 9 on real speech, and it is faster and lighter in memory in the warm process, but it ships a 612 MB model against 461 MB, and a 0.14 point WER gain on read audiobook speech doesn't show up in our own plain-sentence clips. Nemotron's real-speech edge (17 edits over v3) is offset by worse tricky-name results and a slower long-clip pass. If we ever swap, Ultra is the only candidate, and it should wait for a corpus of conversational or microphone speech, since LibriSpeech is read prose.
