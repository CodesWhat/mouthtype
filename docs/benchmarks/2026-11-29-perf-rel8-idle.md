# Perf suites and REL-8 long-take bench, 2026-11-29

Rerun of the wall-clock perf tests and the REL-8 long-take bench (FU-3 b). Debug build (`swift build --build-tests`),
Apple silicon Mac, measured on a machine that was not fully idle: the 1-minute load average fell from 14.5 to 7.5 over
the runs because a shared Mac was still draining other work. Runs 1 to 2 started above 10, runs 3 to 5 below 10, and the
numbers did not move with load. Treat them as a loaded-desk reading, not a clean-room one.

## Perf suites (5 runs, 242 tests in 14 suites, all passed)

| measure | runs | median | asserted budget (local) |
|---|---|---|---|
| 300-word paragraph through TextPipeline (avg of 50) | 15.7, 13.9, 16.1, 14.1, 13.7 ms | 14.1 ms | 50 ms |
| 10,000 words through TextPipeline | 337, 362, 407, 384, 348 ms | 362 ms | 3000 ms |
| 2,700-rule library, 15-take median | 19.5, 19.7, 20.2, 21.0, 20.6 ms | 20.2 ms | 500 ms |
| 500 counted lists | 527, 565, 541, 556, 497 ms | 541 ms | 3000 ms |

## REL-8 long take (10 runs)

`aFourHundredWordTakeCleansWithinTheDefaultBudget`: a 450-word take at basic level through `DictationPipeline`.
Deterministic cleanup took 12 or 13 ms every run (median 13 ms, rounded to whole ms by the cleanup record).
The budget for that take is 50 + 0.25 x 450 = 162 ms, so the headroom is about 12x.

## 0.25 ms/word

Measured cost is 0.03 to 0.05 ms per word in a debug build (0.028 on the 450-word take, 0.047 at 300 words, 0.036 at
10,000 words), and release builds are faster. The 0.25 figure is 5 to 9 times that. It stays: a timeout silently drops
cleanup and ships the guarded text, so a false timeout on a loaded or older Mac costs more than a late cleanup does.
The figure is not flaky-tight, and the margin is the intended one, so no code or threshold changed. The only change is
that the REL-8 test now prints the measured words and ms so the next rerun doesn't need instrumenting.
