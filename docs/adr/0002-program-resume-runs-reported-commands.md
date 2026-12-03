# 0002. A program's own resume command (OSC 7577) runs after a restart, unasked

- **Date:** 2026-12-03
- **Status:** Accepted (the owner).

## Context

After a restart, Side brings a terminal back below its old screen and guesses what to run again
from the program that was in front (`SessionKeepers.recovery`): a short list of editors, pagers and
watchers is run, Claude and two other agents are resumed by their own flags, and anything else is
offered with a Run Again button, never run unasked, because re-running an arbitrary command could
deploy something or delete files twice.

The Program Resume Protocol (OSC 7577, revision 0.5, published with Rex; ADR 0001) lets a program
say how to resume itself: an argv and a working directory, signed with a token the terminal puts
in its first process's environment, so output from anything else (a `cat`, a remote host over
ssh) can't make a record. The spec leaves it to the terminal whether to run the command or confirm
it first.

## Decision

- The keeper is the terminal: it gives each session a fresh token (`OSC7577_TOKEN`, never one
  inherited; none when running as root), checks reports by the spec, and keeps them in the
  session's record (0600, in the private run directory).
- After a restart, a reported command comes before any guess and is **run without asking**:
  only a program running as the person, in that terminal, could have signed it, and by reporting
  it the program says the command is safe to run again.
- It runs as the shell's foreground job, after the shell's startup, through the keeper
  (`SideSessionKeeper --resume <file>`): the arguments never pass through the shell, and a bare
  name is found on the shell's PATH, never an alias or function of that name.

## Consequences

- A program that supports OSC 7577 comes back by itself after a restart, as an editor on Side's
  list does now, with its own arguments rather than whatever was on its command line.
- The trust boundary is the person's own user: anything running as them in a terminal can have a
  command run there after a restart. The same programs could already edit the person's shell
  startup files, so this adds no new reach, but it is a new way in.
- A remote tab's records stay on the host. After the host restarts, reconnecting finds the session
  gone, and the keeper there starts it again under its id (`--recover`, 2026-12-03): below its saved
  screen, with the reported command written there for its own `--resume`, which Side then types.
- Undoing this means offering reported commands instead (`Recovery.resume` → `.offer`), a
  one-line change.
