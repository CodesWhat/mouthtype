# Deterministic cleanup with a large library, release build

Budget: 50 ms per take for the deterministic pipeline (`TextPipeline`).

Fixture: `LibraryMatcherCostTests` runs the full pipeline with `.all` options and
`codingTarget: true` on 2,000 dictionary words, 500 replacements and 200 snippets.
Each run is 40 timed takes after a warm-up take.

Command: `swift test -c release -Xswiftc -enable-testing --filter LibraryMatcherCostTests`

Machine: Apple Silicon Mac, shared. Load average (1 min) was 10.4 on the first
untimed run and 4.9 to 6.2 during the five recorded runs, from `uptime`.

| Run | Median ms | p95 ms |
| --- | --- | --- |
| 1 | 1.545 | 1.566 |
| 2 | 1.583 | 1.614 |
| 3 | 1.551 | 1.565 |
| 4 | 1.500 | 1.523 |
| 5 | 1.628 | 1.717 |

Median of medians 1.55 ms, worst p95 1.72 ms. That is about 3% of the budget.

Stage sums in release are about 0.4 ms (profanity 0.14, notation 0.12, the rest
under 0.04 each), so the remaining ~1.1 ms is pipeline glue, not a per-take
rebuild of the phrase lists. The 90 to 133 ms seen in debug builds is debug
overhead (no inlining or specialization of the generic scans), not a cost
that ships. No code change was needed; the existing caches hold.

The debug-build test bound (`median < 500`) stays as a regression guard against
rebuilding per take (that measured ~1050 ms in debug).
