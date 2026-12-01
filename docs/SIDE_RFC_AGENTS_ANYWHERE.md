# Agents anywhere: no git required, Side's tools for agents, more agents, remote machines

Status: draft (2026-12-01), for the owner's decisions at the end. Builds on `SIDE_RFC_SESSIONS.md`
(agreed 2026-11-12) and finishes its phase 6; research in
`SIDE_RESEARCH_AGENT_LANDSCAPE_2026-12.md`.

## Why

The owner, 2026-12-01: Agent won't start in a project that isn't itself a git repository, so a
general project window has no agent at all; tracks have made agents awkward; agents can't
manage tracks or review; and Side should reach other machines, including an idle Windows PC.

What the code does today:

- **Agent is a track's conversation.** `ThinkWorkspaceViewController` shows "Conversations happen
  on tracks, and tracks need git" in any folder that isn't a repository (line ~618), and "Agent
  works on a track" until one is chosen. A track is a branch (`TrackStore`).
- **Changes needs commits.** "Changes works from commits, and this project isn't a git
  repository yet" (`ReviewWorkspaceViewController`, ~1014).
- **Agents have no tools from Side.** `SideToolServer` (Packages/SideAgents) still exists: an
  MCP server on 127.0.0.1 with `list_tracks`, `create_subtrack`, `promote_subtrack`,
  `read_diagnostics`, `read_debug_state`. `ACPHarness` takes one, but the app never makes one
  (since Heron's retirement), so no agent sees any of it.
- **Terminal agents already work anywhere.** Claude Code in a Terminal tab needs no git; the
  session registry, hooks, activity list and resume all work in a plain folder. Only Agent and
  Changes are tied to git.
- **The session keeper is macOS-only, but barely.** ~3,900 lines; the Darwin parts are one
  kqueue loop, `sysctl`/`proc_pidinfo` for the foreground process and cwd, and posix_spawn.
  libghostty-vt is portable Zig. A Linux keeper is a port, not a rewrite.

## Where the field is

(From the 2026-12-01 research pass; sources in the research doc.)

- **Nobody requires git any more.** T3 Code has scratch threads; Antigravity chats outside a
  project in a scratch folder; Orca opens plain folders; Herdr never asked. A worktree is
  something you choose per session.
- **Review means comments back.** Lines selected in a diff go to the agent as comments (T3,
  Orca, Antigravity); Orca also sends failing CI and PR review comments back.
- **ACP is how hosts take outside agents.** Grok Build (`agent acp`), Antigravity (`agy acp`) and
  Codex ship ACP servers; T3 and Zed host any ACP agent.
- **Agents drive the host.** T3 is an MCP server for agents inside and outside it (start
  threads, wait on them, hand off worktrees); Orca has a CLI for it; `agy acp --ide-mcp-port`
  exists so a host can hand its tools to Antigravity.
- **Remote is expected, with a phone.** T3 (`t3 up`, server on an SSH host, Windows/WSL, iOS,
  Android), Orca (`orca serve`, SSH, cloud VMs, mobile), Grok Build (SSH, cloud, iOS),
  Antigravity (SSH to Linux, browser remote control). Herdr keeps sessions alive across SSH.
- **Side's opening is still real:** none is a native editor that also supervises agents it
  didn't start, with attribution. But every one reaches remote machines and the phone, and
  Side doesn't yet.

Of the seven table stakes in the research, Side has the session list (activity list, switcher)
and persistent terminals. It lacks: no-git agents, line comments back to the agent, ACP beyond
the built-in list, agents driving Side, remote machines, and phone access.

## Proposal

Five parts, each useful alone.

### A. Agent belongs to the project, not a branch

Finishes the sessions RFC's phase 6 for Agent:

- An Agent conversation is a **session in the project's folder**, keyed by project and session
  id, never by branch. Opening Agent in any folder (repository or not) starts one.
- **Isolation is an action, not a prerequisite.** "Work in a worktree" on a session (or a new
  one) makes the worktree and branch then, as Claude Code's own `--worktree` does. Only that
  needs git.
- A folder with repositories inside (the owner's case) is a project with several checkouts;
  sessions say which one they're in, from their cwd, as terminal sessions already do.
- The track picker, "New Track" and the git empty states leave Agent. Tracks stay underneath as
  checkouts (base, PR) for Changes and Branches, as the sessions RFC planned.

### B. Changes without a repository: a shadow history

So review, "who changed this" and rewind work in any folder:

- For a folder that isn't a repository, Side keeps a **shadow repository** outside it:
  `~/Library/Application Support/Side/Shadow/<project id>.git`, used with
  `git --git-dir=… --work-tree=<folder>`. Nothing is written into the folder.
- Snapshots are taken when a turn starts and when it stops (the hooks Side already installs:
  UserPromptSubmit, Stop), and on Side's own saves. Changes shows the difference since the
  snapshot you last reviewed, grouped by session and request, as it does for a repository.
- Attribution (`Attribution.swift`) keeps its record in the shadow's git dir, as it does in a
  real one today.
- Defaults leave out what never belongs (`node_modules`, `.build`, `DerivedData`, `.venv`,
  files over 5 MB), with a cap on the shadow's size; past it, Side says so and stops
  snapshotting.
- "Initialize Git…" stays available, and moves the shadow's history in if wanted.

Still needs the git binary (Command Line Tools), which Side already requires.

### C. Side's tools, for any agent (MCP)

Wire the existing `SideToolServer` into the app and offer it to agents:

- One local server per Side (127.0.0.1, a token per session), registered for Claude Code
  user-wide by the same opt-in that installs hooks (`claude mcp add --transport http`), and per
  project for anyone who prefers; passed to ACP agents in `mcpServers` as before.
- Tools, by what they let an agent do:
  - **See:** `list_sessions` (who's working where, state, checkout), `read_diagnostics`,
    `read_debug_state`, `read_review` (the open review's comments on its own changes).
  - **Show the person:** `open_file(path, line)`, `show_changes(session)`,
    `request_review(summary)`: puts its work in the review queue with its own summary.
  - **Organise:** `start_session(prompt, agent, isolated)` in a new worktree or the folder;
    every start asks the person first, as a card, never silently.
- **Never offered:** approving, committing, discarding or pushing. Review is the person's.
- Replaces the old track tools (`create_subtrack`, `promote_subtrack`) with the session ones.

### D. More agents, the same way

Per the sessions RFC's order (Claude Code fully, then Codex, then others):

- **Antigravity CLI (`agy`)**, the owner's, which replaced Gemini CLI for individual accounts:
  named and marked in the activity list and tabs (`ProgramMarks` knows only `gemini` today),
  resumable (`agy -r <id>`), state from OSC 7501 or the bell. In Agent through **`agy acp`**
  (ACP over stdio, with session list/load/resume), added to `ACPAgent`'s list beside Gemini
  CLI; Side's tools reach it through `--ide-mcp-port`.
- **Grok Build's CLI** (`agent acp`) the same way.
- Gemini CLI, OpenCode and other ACP agents through `ACPHarness`, as now; later, any agent from
  the ACP registry, as T3 does.
- Codex through its app-server.

### E. Remote machines

Three levels, in order of payoff. Linux first: it covers Linux servers, cloud VMs, and a Windows
PC through **WSL2** (Ubuntu in Windows, the recommended way to develop there).

1. **Remote terminals that survive.** A host list from `~/.ssh/config` and, when Tailscale is
   installed, `tailscale status --json` (Side uses the tailnet; it doesn't build networking). A
   Terminal tab on a host runs Side's keeper **there**, over SSH, so Claude Code or `agy` on the
   PC keeps working when the Mac sleeps or Side quits, and reattaches with its screen. Needs:
   the keeper ported to Linux (epoll for kqueue, `/proc` for `sysctl`/`proc_pidinfo`), installed
   by Side over SSH into `~/.side/bin` (as VS Code installs its server). Agent signals already
   travel in the terminal stream (OSC 7501, bell, titles), so the activity list works for remote
   sessions unchanged; hooks there write to the keeper's event frame.
2. **Remote projects.** Open a folder on the host: editor, explorer, search, git, Changes and
   language servers on its files. A headless `side-server` there (Swift on Linux) serves files,
   watching, git and LSP over the SSH connection. The big part is in Side: every file access
   goes through `FileManager` today, so the editor, explorer, search, git and LSP need a
   file-system layer underneath. This is what makes Side a replacement for VS Code Remote or
   Zed's remote projects, and it's the largest piece of this RFC.
3. **Reaching sessions from elsewhere.** A phone or another Mac sees the activity list and
   answers an agent over the tailnet. Every competitor now has this, so it's table stakes, not
   a nicety; but it's a second app (or a web view Side serves), so it comes after E1. Claude
   Code's and Antigravity's own remote control cover part of it meanwhile.

Native Windows (ConPTY, Windows paths) is not planned; WSL2 gives the same machine.

## Phases

1. **A, Agent without tracks**, with `agy`'s name and mark (D, small). Removes the git wall.
2. **C, Side's tools over MCP.** Small: the server exists; the work is wiring, the session tools
   and the opt-in.
3. **B, the shadow history.** Changes and attribution in any folder.
4. **E1, remote terminals**, Linux keeper first. Usable with the Windows PC through WSL2.
5. **E2, remote projects.** Its own RFC first, for the file-system layer.
6. **E3** and Agent's GUI for more agents, as needed.

## Risks

- **Phase 1 touches what tracks touch:** Agent's conversations are stored by track key today;
  moving them to sessions needs a migration so existing conversations stay readable.
- **The shadow repository on big folders.** Snapshots of a large tree are slow and use disk;
  the excludes and the cap matter, and should be measured on a real project before shipping.
- **MCP registration in the user's Claude settings** is another thing Side writes outside
  itself; the same rules as hooks apply (opt-in, listed, removable, credentials never touched).
- **Remote keeper versions:** a Mac and a host can run different Side versions; the keeper's
  protocol needs a version handshake before E1 ships.
- **E2's size.** It changes how Side reads every file; underestimating it would stall
  everything else. Hence its own RFC.

## Decisions for the owner

1. **Agent without git (A):** conversations in the project folder by default, worktree only on
   request. Agree?
2. **Shadow history (B):** keep Side's own history for non-git folders, outside the folder, with
   default excludes and a size cap. Or: Changes in non-git folders only after "Initialize Git…"?
3. **MCP tools (C):** the list above, and nothing that approves, commits, discards or pushes.
   Should `start_session` exist at all (an agent starting agents, with your approval each time)?
4. **Remote (E):** Linux/WSL2 first and no native Windows; E1 before E2. Agree?
5. **Order:** phases 1 → 2 → 3 → 4, E2 after its own RFC?
