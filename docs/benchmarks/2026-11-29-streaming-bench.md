# Streaming bench, first numbers, 2026-11-29 (FU-4)

`mouthtype-bench stream-bench` drives FluidAudio 0.18.4's `StreamingUnifiedAsrManager` (Nemotron Unified ASR 0.6B, English, the default 2,080 ms latency tier, int8 encoder). Each clip is fed in 160 ms chunks, each chunk held until its audio would have been spoken (`--no-paced` turns that off). After every chunk the bench calls `processBufferedAudio()` and checks `getPartialTranscript()`.

- Time to first partial: seconds from the first chunk to the first non-empty partial. It includes the wait for audio, so it can't go below the model's chunk latency.
- End of audio to final: seconds from the last chunk being handed to the manager (before its processing) to `finish()` returning.
- Final WER: same `TextMetrics` edit count the offline bake-off uses.

Run on an Apple M4 Pro, macOS 27.2.1, release build, one pass per clip after a one-second silent warm-up, on a shared machine. The corpus is the 15-clip set from `mouthtype-bench corpus` (10 LibriSpeech test-clean utterances and the 5 synthetic clips, 2 to 43 s of audio), not the full 119 or 409 clips.

| Clips | Median first partial | Median end of audio to final | p95 end to final | Final WER |
|---|---|---|---|---|
| 15 | 2,140 ms | 63 ms | 78 ms | 0.83% (4 edits / 484 words) |

First partial lands a few tens of ms past the model's 2,080 ms latency tier (2.14 s median). The model window sets a lower bound of about 2.08 s, and chunk delivery cadence can add to the observed latency (for example with large chunks in paced mode, where a chunk isn't handed over until its audio has been spoken). A live preview built on this would show nothing for the first two seconds of speech, then keep up in real time, and the final lands about 63 ms after the last chunk is delivered.

Small sample and a single run per clip, so treat these as proof the harness works and a rough size of the numbers, not a comparison. Not measured: lower-latency tiers (`UnifiedConfig` takes a different attention context), the full corpus, and the per-chunk processing cost on long clips.

Reproduce:

```
swift build -c release --product mouthtype-bench
.build/release/mouthtype-bench corpus --out /tmp/stream-corpus
.build/release/mouthtype-bench stream-bench --corpus /tmp/stream-corpus
```
