# Streaming bench, 2026-11-29 (FU-4 first numbers, FU-5 full corpus and tiers)

`mouthtype-bench stream-bench` drives FluidAudio 0.18.4's `StreamingUnifiedAsrManager` (Nemotron Unified ASR 0.6B, English, the default 2,080 ms latency tier, int8 encoder). Each clip is fed in 160 ms chunks, each chunk held until its audio would have been spoken (`--no-paced` turns that off). After every chunk the bench calls `processBufferedAudio()` and checks `getPartialTranscript()`.

- Time to first partial: seconds from the first chunk to the first non-empty partial. It includes the wait for audio, so it can't go below the model's chunk latency.
- End of audio to final: seconds from the last chunk being handed to the manager (before its processing) to `finish()` returning.
- Final WER: same `TextMetrics` edit count the offline bake-off uses.

The first section below is the FU-4 run. The FU-5 section at the end covers the 119-clip corpus and all three latency tiers.

Run on an Apple M4 Pro, macOS 27.2.1, release build, one pass per clip after a one-second silent warm-up, on a shared machine. The corpus is the 15-clip set from `mouthtype-bench corpus` (10 LibriSpeech test-clean utterances and the 5 synthetic clips, 2 to 43 s of audio), not the full 119 or 409 clips.

| Clips | Median first partial | Median end of audio to final | p95 end to final | Final WER |
|---|---|---|---|---|
| 15 | 2,140 ms | 63 ms | 78 ms | 0.83% (4 edits / 484 words) |

First partial lands a few tens of ms past the model's 2,080 ms latency tier (2.14 s median). The model window sets a lower bound of about 2.08 s, and chunk delivery cadence can add to the observed latency (for example with large chunks in paced mode, where a chunk isn't handed over until its audio has been spoken). A live preview built on this would show nothing for the first two seconds of speech, then keep up in real time, and the final lands about 63 ms after the last chunk is delivered.

Small sample and a single run per clip, so treat these as proof the harness works and a rough size of the numbers, not a comparison. Lower-latency tiers and the 119-clip corpus are in the FU-5 section below.

Reproduce:

```
swift build -c release --product mouthtype-bench
.build/release/mouthtype-bench corpus --out /tmp/stream-corpus
.build/release/mouthtype-bench stream-bench --corpus /tmp/stream-corpus
```

## FU-5: 119 clips, three latency tiers

`stream-bench --tier` picks the attention context. The Nemotron Unified model repo publishes three streaming encoders (int8), each a separate download. `UnifiedConfig` takes `[left, chunk, right]` in 80 ms frames:

| `--tier` | Context `[L, C, R]` | Model latency |
|---|---|---|
| 2080 (default) | 70, 13, 13 | 2,080 ms |
| 1120 | 70, 7, 7 | 1,120 ms |
| 560 | 70, 2, 5 | 560 ms |

Corpus: the 119-clip set from `scripts/bakeoff-corpus.py` without `--librispeech` (10 real LibriSpeech, 9 synthetic daily-use clips, 100 `say` clips with plain and tricky-name sentences, 2,186 reference words). Same machine and build as above, paced in real time, 160 ms chunks, one pass per clip. Load average was 6.2 at the start of the first tier and 3.3 and 2.0 for the others (the first tier started right after a release build), well under 10.

| Tier | Median first partial | p95 first partial | Median end of audio to final | p95 end to final | Final WER |
|---|---|---|---|---|---|
| 2080 | 2,114 ms | 2,156 ms | 33 ms | 78 ms | 4.80% (105 / 2,186) |
| 1120 | 1,168 ms | 1,818 ms | 37 ms | 80 ms | 4.89% (107 / 2,186) |
| 560 | 1,166 ms | 1,490 ms | 51 ms | 82 ms | 4.94% (108 / 2,186) |

At 2080 one clip (`synthetic-1-slack-2s`, a 2 s clip) never produced a partial, the other tiers did. The WER is dominated by the 100 `say` clips with tricky names (about 11% on those, for every tier). On the 10 real and 9 synthetic clips it is 0.4% and 0.67% at 2080, 1.2% and 0.48% at 1120, 2.0% and 0.58% at 560, so the shorter contexts cost a little accuracy on clean read speech and nothing visible on the rest. The three WERs differ by two or three edits on the full set, which is inside the noise of one pass.

The 560 tier's median first partial is no better than 1120's even though its window is half as long. The first partial can't arrive before the first word is spoken, and these clips open with a short lead-in, so the observed floor here is closer to a second than to the model latency. I didn't dig further into why. p95 does improve (1.8 s to 1.5 s).

Takeaway: partials from the 1120 or 560 tier land about a second into speech, which is usable for a live preview, and the 2080 tier's two-second wait is not. Final cost is a rounding error at every tier (tens of ms after the last chunk).

Reproduce:

```
.build/release/mouthtype-bench corpus --out /tmp/stream-corpus
python3 -I scripts/bakeoff-corpus.py /tmp/stream-119 /tmp/stream-corpus
for t in 2080 1120 560; do .build/release/mouthtype-bench stream-bench --corpus /tmp/stream-119 --tier $t; done
```
