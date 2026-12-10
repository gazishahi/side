# 0004. Changes records work; it doesn't gate it

- **Date:** 2026-12-09
- **Status:** Accepted (the owner, on the recommendation in `SIDE_RFC_CHANGES_LEDGER.md`). Not
  built yet.

## Context

Constitution article 5 said "Agents propose; people promote": an agent's work was a proposal, and
a person applied it. Changes was built on that twice: checkpoints promoted toward `main`, then a
review queue where uncommitted hunks are approved and committed (`SIDE_RFC_SESSIONS.md`, phase 4).

Agents don't work that way any more. In the nine days to 2026-12-09 every one of this
repository's 71 commits was made by an agent, from its own shell, after running its own tests.
The queue was empty whenever anyone looked, and the owner stopped opening the stage. A gate that
work doesn't pass through protects nothing.

## Decision

Changes is a record of what was done, not a queue of what awaits approval. Every change (a
session's work from one commit to the next) is kept with what was asked, the agent's account,
the commands run to check it and the files it touched, and can be questioned or undone.

Article 5 becomes "Agents act; people stay in command": an agent may edit and commit in its
checkout; Side records it and makes it undoable; publishing and merging stay a person's call.

Considered: keeping approval as an option beside the record. Two models of the same work in one
stage is what made the current stage unreadable; a person who wants a gate has the agent's own
permission modes and git.

## Consequences

- Hunk approval, Commit Approved and viewed checkmarks are removed; their stored state is dropped.
- Safety moves from "nothing lands unseen" to "nothing lands unrecorded, and everything can be
  undone". Undo has to be dependable, and has to refuse plainly when later work builds on a change.
- Evidence ("tests ran, the last succeeded") can read as more than it is. It is worded literally.
- To reverse this, bring the gate back as a state on a change ("held"); the record doesn't
  prevent it.
