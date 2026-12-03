# The keeper hop, before any PTY handoff (2026-12-03)

ADR 0001 left open handing the PTY to Side while a tab is on screen, the keeper stepping out of
the keystroke path, "measure input latency through the keeper before considering it". Measured
here with `Benchmarks/Sessions` (`SessionsBench`, section 1), release builds of HEAD 68ca866: the
Linux port's loop, the version handshake and the OSC 7577 scan are all in the path. Apple M3 Pro,
macOS 27.2, load average 3.1–4.4 (other sessions working), three runs (`run-*.txt`).

A key written to the keeper's socket until its echo comes back, against the same key written
straight to a PTY: 1,000 keys each, the kernel's own echo, nothing drawn.

| run | direct (median / p95) | through the keeper (median / p95) | added (median) |
|---|---|---|---|
| 1 | 0.013 / 0.016 ms | 0.044 / 0.067 ms | 0.031 ms |
| 2 | 0.014 / 0.016 ms | 0.034 / 0.059 ms | 0.021 ms |
| 3 | 0.014 / 0.017 ms | 0.036 / 0.059 ms | 0.022 ms |

- The hop costs about 0.02–0.03 ms a key (0.045 ms on 2026-11-03), against a keypress-to-screen
  time of 14.6 ms in Side's engine on the display clock (`../../Terminal/results/2026-11-20-latency/`,
  where the keeper measured 14.7 ms: no difference beyond run-to-run spread). A PTY handoff could
  save at most about 0.2% of a keypress, which no one could see.
- Remote tabs: the hop is the same on the host, beside a network round trip of milliseconds; a
  handoff doesn't apply there at all.

Other rows, against the 2026-11-03 table in `docs/SIDE_RFC_SESSION_RESTORE.md`:
- Throughput 138–142% of direct (94–102% then): the direct side reads with a plain blocking loop,
  the keeper with its bridged reader (2026-11-20), so this says the keeper isn't a bottleneck, not
  that it's faster than a PTY.
- Reattach of 6 full sessions 22–26 ms keeper side (7–16 ms then), under the 150 ms target.
- Idle keeper 2.2 MB (target 2 MB; 2.0–2.1 then) and compressed plain scrollback 4.1 MB (target
  4 MB; 4.3 then): just over both targets, as before.
- Idle CPU 0.0 ms over 10 s.
