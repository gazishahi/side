# 0001. Remote terminals run Side's keeper on the host, not tmux

- **Date:** 2026-12-02
- **Status:** Accepted (the owner). Reverses the 2026-12-01 choice of tmux in
  `SIDE_RFC_AGENTS_ANYWHERE.md`, E1.

## Context

On the Mac, each terminal already has the architecture Rex argues for: a keeper
(`SideSessionKeeper`) owns the PTY and sends the raw byte stream to Side, which runs the full
emulator (libghostty-vt, drawn by Alloy). The keeper's own headless libghostty-vt sits beside
that stream, not in it: it makes the snapshot a reattaching client starts from and reads the
programs' signals (OSC 7501, titles, bell).

Remote terminals shipped in 0.8.6 as `ssh -t host` into tmux. That is the layered design Mitchell
Hashimoto calls a dead end (December 2026): three PTY pairs, tmux's own emulator in series, and a
redrawn screen rather than the program's output. In Side it means a remote tab scrolls in
tmux's copy mode rather than natively, selects only what tmux redrew, gets agents' signals only
through tmux's passthrough, and has a prefix key that a local tab doesn't.

Rex itself is closed: no published source, license, or client/daemon protocol (checked
2026-12-02, superlogical.com/rex/docs). Only its program-side escape sequences (OSC 7501 program
status, OSC 7577 program resume) are published as generic terminal protocols. So Side can't be a
Rex client; it can adopt those two sequences, and it already reads 7501.

## Decision

A remote tab runs Side's keeper on the host, as E1 was first written:

- The keeper is ported to Linux (epoll for kqueue, `/proc` for the macOS process calls) and
  built, with libghostty-vt, as a static Linux binary.
- Side installs it over SSH into `~/.side/bin`, as VS Code installs its server, by version.
- A remote tab's connection is the keeper protocol carried over SSH, so a remote tab is the same
  kind of tab as a local one: native scrollback and selection, snapshot on reattach, signals.
- The protocol gets a version handshake first, since a Mac and a host can run different Sides.
- tmux stays as the fallback for a host the keeper can't run on.

## Consequences

- A Linux build joins the release: libghostty-vt and the keeper, for x86_64 and arm64.
- One SSH connection per tab at first. Rex prioritizes the focused terminal's traffic over one
  connection; that comes later if it's missed.
- Not decided here: handing the PTY to the app while a tab is on screen (Miguel de Icaza's
  idea). The hop it saves is a local socket copy; measure input latency through the keeper
  before considering it.
- **2026-12-03, measured and not pursued (the owner):** the keeper hop adds 0.02–0.03 ms a key
  against a 14.6 ms keypress-to-screen time (`Benchmarks/Sessions/results/2026-12-03/`). A handoff
  would save nothing anyone could see, and remote tabs couldn't use it.
