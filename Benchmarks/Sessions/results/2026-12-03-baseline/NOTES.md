# Memory targets as allowances over an empty process (2026-12-03)

Release builds of HEAD 80eda44, Apple M3 Pro, macOS 27.2, three runs (`run-*.txt`).

| Measure | run 1 | run 2 | run 3 | Target |
|---|---|---|---|---|
| Empty Swift process with Foundation (`EmptyProcess`, median of 5) | 1.55 MB | 1.55 MB | 1.55 MB | — |
| Keeper, idle, empty scrollback | 2.2 MB (+0.6) | 2.2 MB (+0.6) | 2.2 MB (+0.6) | ≤ +0.8 MB |
| Keeper, full plain-text scrollback, compressed | 4.3 MB (+2.7) | 4.2 MB (+2.7) | 4.3 MB (+2.7) | ≤ +2.8 MB |

Why: builds of the keeper from 2026-11-03 to now (seven commits, five keepers each) all measure
about 2.3 MB idle on 27.2, where the 2026-11-03 build measured 2.0–2.1 MB on the macOS of then. The
keeper hadn't grown; what macOS charges every process had. Dropping Foundation would save about
0.25 MB, so fixed targets would have kept failing for reasons outside Side.

Compressed scrollback is within its allowance by 0.1 MB.
