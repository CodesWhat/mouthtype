# Takes up to 60 minutes, 2026-12-23

Apple M4 Pro, 48 GB, macOS 27.3, release build of `mouthtype-bench long-take`, 3 runs per take, network denied with `sandbox-exec`. One machine only.

The gate for raising the recording cap from 20 to 60 minutes was release-to-final of 15 s or less and peak memory of 1.5 GB or less at 60 minutes. **It passed on Parakeet, except one run with saved names on at 15.2 s, which was accepted. Parakeet takes can run 60 minutes. Whisper takes stay at 20**, because Whisper large-v3 turbo is ten times over the gate at 60.

## Corpus

The pinned 409-clip corpus was not on disk and nothing was downloaded. These takes repeat the 23 clips in `.planning/engine-bakeoff/corpus` (10 LibriSpeech, 5 `say`, 8 custom), seed 7, `--allow-partial-corpus`. The numbers don't compare directly with the PERF-3 ones, and WER on repeated clips is only a regression check.

## Release-to-final

These times stop when the engine returns its text. They leave out cleanup and pasting, so a real release takes longer.

Parakeet TDT 0.6B v3, English. Median of 3, seconds. "Names on" is the measured path with its engine call replaced by the boosted one (28 saved words, none spoken).

| Take | Audio | Names off (worst run) | Names on | Peak footprint | WER | Rescoring |
|---|---|---|---|---|---|---|
| 20 min | 1199.6 s | 3.4 (3.9) | 5.2 | 445 MB | 1.44% | finished, 3 of 3 |
| 40 min | 2399.8 s | 7.9 (11.0) | 10.2 | 679 MB | 1.30% | finished, 3 of 3 |
| 60 min | 3599.2 s | 9.5 (9.8) | 14.4 | 965 MB | 1.21% | finished, 3 of 3 |
| 60 min, 8 s rescoring cap | 3599.2 s | 9.5 (9.5) | 14.8 (15.2) | 984 MB | 1.21% | finished, 3 of 3 |

The 1-minute load average was between 8 and 20. Footprint is for the bench process through the boost pass, which also holds the fixture. Names add about 1.8 s at 20 minutes and 5.0 to 5.3 s at 60. The 8 s row is the shipped change, which holds a long take's rescoring to 8 s where a file gets 19.5 s.

Whisper large-v3 turbo, Names off:

| Take | Release-to-final | Peak footprint | Max RSS | WER |
|---|---|---|---|---|
| 20 min, 1 run | 50.3 s | 509 MB | not recorded | not scored here |
| 60 min, 3 runs | 149.8 s | 1.20 GB | 1.87 GB | 1.02% |

Whisper is what transcribes a language Parakeet can't, so a 60 minute take in one of those would wait two and a half minutes.

## Saved words late in a 20 minute take

Word times drift about 0.64 s over one 20 minute call, past the rescorer's 0.5 s margin. To see whether that loses names, 16 sentences with 14 saved words were spoken with `say` (Samantha and Daniel) from minute 1 and again from minute 15.5, between corpus clips. One file ran 1198.7 s (whole-take path) and one 1232.9 s (rescored in blocks).

| | Early, saved words right | Late, saved words right |
|---|---|---|
| Names off | 6 of 30 | 6 of 30 |
| Names on, whole take | 11 of 30 | 15 of 30 |
| Names on, blocks | 11 of 30 | 15 of 30 |

Whole and blocks missed exactly the same words, and late recall was no worse than early. The 20 minute block threshold stays. This is synthetic speech from two voices, so it rules out a large drift effect and not a small one.

## Reproduce

```sh
swift build -c release --product mouthtype-bench
.build/out/Products/Release/mouthtype-bench long-take --corpus .planning/engine-bakeoff/corpus --allow-partial-corpus --durations 3600 --runs 3 --no-adversarial --json out.json
.build/out/Products/Release/mouthtype-bench long-take --corpus .planning/engine-bakeoff/corpus --allow-partial-corpus --durations 3600 --runs 3 --no-adversarial --engine whisper-large-v3-turbo --no-boost
```

Run one duration per process to get its own peak memory.
