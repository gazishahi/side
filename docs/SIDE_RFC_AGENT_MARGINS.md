# Agent's margins: the side space beside the conversation

Status: agreed 2026-12-08; step 1 built (2026-12-08); step 2 and step 3 built (2026-12-09). Replaces SIDE_RFC_AGENT_PANEL.md.
Symbols: `AgentNowView`, `AgentOutlineView`, `AgentMarginGlyphs` (SIDE/AgentMargins.swift), `ThinkWorkspaceViewController.layoutMargins`.
Decision record: docs/adr/0004-the-conversation-column-never-moves.md.

## Why

The owner, 2026-12-08, on the branch panel: ugly, it shifts the screen content instantly when it
opens or closes, and it feels largely useless. Checked on screen: it pushed the column 244 pt aside,
stranded the conversation's scroller between the column and the card, and repeated what the bar
already shows (the branch in the track pill, the changed files in the changes pill, checkpoints in
the transcript). Only the plan was its own.

## The rule

The conversation column never moves. It is centred in the whole stage; whatever sits beside it
uses the margins left over (about 290 pt each at 1,440 pt) and never takes width from it. Showing,
hiding and changing the margins moves nothing in the column.

## What goes where (concept A, chosen 2026-12-08)

- **Right margin, now:** what the agent is doing this moment. The status (Working with the elapsed
  time and the step under way, Needs you, Stopped), the plan with a progress bar, Running (servers
  the agent left serving with Open and Stop; subagents still running), and Context (tokens used of
  the window, amber and red as it fills). Each section hides while it has nothing to say. No card:
  type, dots and thin bars on the stage.
- **Left margin, where you've been (step 2):** an outline of the conversation's turns: each
  message's first line, its time, its +/− counts (from consecutive checkpoints), compactions as
  dividers; hover offers Restore to here and Show its changes. Checkpoint lines leave the
  transcript then (the owner: they take up space).
- **Narrow windows (step 3):** the margins fold to glyphs (plan 3/5, a server dot, context %, ±
  files) that open a popover; the outline becomes the jump rail's ticks.

The owner's answers (2026-12-08): concept A, with a later inspector (concept B) as what opens when a
step is clicked; the margins are always on when there's room, no toggle. Concepts B (inspector) and
C (sidenotes) and the mockups: https://claude.ai/artifact/Nzp2ExNfUYXyBpgwo1BTeS (private).

## As built, step 1

- Shown when each margin has room for 200 pt beside the column, clear of the jump rail and the
  scroller (`marginInset`, `marginOuterInset`): about 1,396 pt and wider. Up to 260 pt wide.
- Fed from what the runner already holds: `Harness.phase`, `ACPHarness.plan` and `turnStartedAt`,
  subagent entries, `contextUsage()` (live from ACP `usage_update`), `RunningServers`. Refreshed
  once per burst of runner events; the elapsed time ticks once a second while working.
- With the margin showing, the agent's servers are under Running; without it they stay in the strip
  above the composer.
- Scrolling over the margin scrolls the conversation while the margin's content fits.
- Gone: the branch panel, its toggle, View › Show Agent Panel (⌥⌘J), its edge-panel motion.
- UI check: `scripts/uitest/check-agent-margins.sh`.

## As built, step 2

- The left margin, `AgentOutlineView`: a row per message you sent (its first line, up to two
  lines, its time, a status dot when the turn failed or waits on you), and under it each
  checkpoint its turn made, as "+12 −3 · 2 files". Compactions are dividers. Click a message to go
  to it; click a change to open its checkpoint's sheet, where it can be undone (Restore lives
  there, not on hover: one place to undo). The message on screen is drawn stronger, kept in view.
- Checkpoints have no line in the conversation (`CheckpointPlaceholder`: a block of no height, so
  entries and blocks stay in step).
- The jump rail shows only when the margins don't; the outline says what it did, and more.
  ⌥⌘↑/↓ work either way. (Settled 2026-12-09, the recommendation the owner was offered.)
- Both margins' preferred width (480) gives way to the column's (490): at equal priority, two
  margins narrowed the column 80 pt.

## As built, step 3

- Too narrow for the margins but with about 100 pt beside the column (about 1,056 to 1,396 pt),
  each margin folds to glyphs (`AgentMarginGlyphs`), clear of the jump rail: on the right a
  status dot, the plan as "2/3", running subagents, context as a percentage (amber, red as it
  fills); on the left, how many messages and how many files the turns changed.
- A click opens the whole margin in a popover beside the glyphs, toward the conversation, kept up
  to date while it's open: the now margin, or the outline (a message goes to it and closes the
  popover; a change opens its checkpoint's sheet).
- Folded, the servers stay in the strip above the composer, where they have Open and Stop.
- Narrower still, no glyphs: the session pill (context) and the server strip are what's left.
- The jump rail shows whenever the outline doesn't, so it's the outline's ticks on a narrow
  window.
- UI check: `scripts/uitest/check-agent-margins.sh` (15 checks); `snapshot-above` captures the
  window with its popover.
