# 0004. The Agent stage's conversation column never moves

- **Date:** 2026-12-08
- **Status:** Accepted (the owner chose concept A, margins always on when there's room).
- **Supersedes:** the docking branch panel of SIDE_RFC_AGENT_PANEL.md (2026-11-04).

## Context

The branch panel docked at the stage's trailing edge and re-centred the column in what was left,
so opening or closing it moved the whole conversation 244 pt; the owner found it jarring and the
panel mostly repeated the bar. On a 1,440 pt window the 860 pt column leaves about 290 pt on each
side, unused.

## Decision

The column is centred in the whole stage and nothing beside it takes width from it. Side content
lives in the margins left over and shows only when a margin has room for it (200 pt and its
insets); narrower, it folds away rather than squeezing or pushing the column.

Considered: an inspector beside a permanently off-centre column (concept B), which needs about
520 pt and is the split view the sessions pivot dropped; keeping a panel but animating its push
better, which still moves what you're reading.

## Consequences

- Side content must fit about 200–260 pt and say what matters in that width.
- Below about 1,396 pt there is no margin; what it shows needs a folded form there (step 3: glyphs
  with a popover) or a home elsewhere (the servers stay above the composer).
- A future inspector opens over a margin or as a sheet, not by moving the column.
