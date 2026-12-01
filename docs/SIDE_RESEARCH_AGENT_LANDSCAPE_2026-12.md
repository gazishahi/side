# Research: agent environments, December 2026 update

Status: reference (2026-12-01): research behind `SIDE_RFC_AGENTS_ANYWHERE.md`; it decides
nothing. Updates `SIDE_RESEARCH_AGENT_LANDSCAPE_2026-11.md` for Grok Build (formerly Cursor),
T3 Code, Orca, Herdr and Google's Antigravity CLI. One web-research pass from primary sources
(official posts, docs, repositories, `agy --help`); claims marked *[2nd]* rest on secondary
sources. Star counts and versions are as of 2026-12-01.

## Grok Build (formerly Cursor)

- SpaceX completed its acquisition of Anysphere (Cursor's maker) in August 2026; on 2026-11-30
  Cursor was renamed **Grok Build**. The IDE is now the "Grok Build desktop app", xAI's Grok
  Build TUI its terminal companion, and the web app runs cloud agents. `@Cursor` integrations
  become `@Build` from 12-07; CLI automations calling `agent` keep working.
  https://grok.com/news/cursor-is-now-grok-build (the price and dates beyond "completed in
  August" are *[2nd]*: techzine, winbuzzer).
- **Agents Window** (open beta): rebuilt outside VS Code's internals for "dozens or hundreds" of
  agents, one window across projects. Agents run locally, in a worktree per task, in a cloud VM
  with its own branch (`/in-cloud`, `/autopilot` on a PR), or on SSH hosts; a session moves
  between cloud and local. https://docs.grok.com/build/agents-window/agent/agents-window
- **Review:** a Diffs view to review, commit and manage PRs. Line comments back to the agent
  aren't described.
- **Remote and phone:** SSH agents keep running with the laptop shut; the iOS app steers TUI
  sessions (Remote Control); cloud agents are followed from phone, web, Slack, GitHub, Linear;
  voice. Cloud send needs a repository with an `origin`. https://docs.grok.com/build/whats-new
- **Protocols:** the CLI is an ACP agent (`agent acp`); team MCP servers aren't available in ACP
  mode. https://cursor.com/docs/cli/acp. An Agent SDK shipped 10-20.
- Not verified: the Agents Window outside git; hosting other companies' agents (it hosts their
  models); its Windows and Linux availability.

## T3 Code (pingdotgg/t3code, ~86k stars, MIT)

Source: https://github.com/pingdotgg/t3code and its `docs/user/*.md`.

- **No git needed:** "No project" scratch threads in `~/.t3/scratch/…` with git controls hidden;
  "Turn into project", then "Initialize Git" if wanted.
- **Sessions:** threads grouped Pinned / Active / Working / Settled / Snoozed / archived, by
  project if wanted. Best-of-N: one prompt to several models, each in its own worktree.
  Worktrees optional; threads sharing a checkout block branch switches.
- **Review:** a diff by turn, uncommitted, branch or commit; selected lines become comment chips
  sent to the agent; commit, push and PR in one action; PR checks, reviewers and merge in the
  app, on GitHub, GitLab, Gitea/Forgejo, Bitbucket, Azure DevOps.
- **Agents:** Claude Code, Codex, Cursor/Grok Build, OpenCode, Antigravity, Kiro, Pi and more, and
  any ACP agent (registry or local command; ACP v2 with v1 fallback). Imports agents' own
  sessions.
- **Agents control the host:** T3 is an MCP server (`/mcp`). Agents inside get `delegate_task`,
  `create_threads`, `t3_worktree_handoff`; outside agents (Claude Code, Codex, ChatGPT) connect by
  OAuth to list, launch and wait on threads and subscribe to events.
- **Remote:** client and server (`t3 up`); clients over LAN, Tailscale, the T3 Connect relay or
  SSH. The desktop app installs the server on an SSH host (Linux or Apple Silicon); new threads
  are balanced across machines; remote ports forwarded. Apps for macOS, Windows (WSL too), Linux,
  iOS, Android, and the web.

## Orca (stablyai/orca, orca.dev, ~149k stars, MIT)

Sources: https://github.com/stablyai/orca, https://orca.dev/docs/ways-to-run. (Other "orca"
repositories are small and unrelated.)

- **No git needed:** an "Open as Folder" confirmation for non-git folders in its source;
  worktrees need git.
- **Sessions and isolation:** parallel worktrees, or one prompt to several agents and keep the
  best; panes of agents, terminals, browsers and diffs. Per-worktree cloud VMs from an
  `orca.yaml` (Vercel Sandbox, Fly, Modal, Docker; your provider), SSH hosts, or `orca serve`, a
  server owning the agents that laptops and phones connect to.
- **Review:** notes on changed lines sent to the agent; drafted commit and PR text; failing CI
  checks and PR review comments sent back to the agent; GitHub and Linear tasks built in.
- **Agents:** 30+ CLI agents in terminals; a structured Chat UI for ~20 (an ACP layer is in the
  source; the docs don't name the protocol).
- **Agents control the host:** an Orca CLI for agents: worktrees, workers, browser and desktop
  apps, automations, computer use.
- **Beyond:** Bots taking work from Slack, Linear or GitHub and returning tested PRs, on schedules
  or triggers; mobile apps; usage tracking for agent limits; emulators beside the agent; plugins.
  macOS, Windows, Linux.

## Herdr (herdrdev/herdr, ~54k stars, Apache-2.0)

Source: https://github.com/herdrdev/herdr

- A Rust terminal multiplexer inside your terminal: workspaces, tabs, panes, a background server
  that survives detaching and dropped SSH. After a restart it restores the layout and resumes
  supported agent sessions (the processes themselves don't survive).
- State from process and screen detection, or agents report it
  (`herdr pane report-agent --state idle|working|blocked`, or a socket API:
  https://herdr.dev/docs/add-herdr-support/). Agents spawn panes, prompt and wait on each other.
  Several SSH machines in one window.
- No worktrees, diff review or PR flow documented. Any folder. Windows in beta.
- The November doc's note that Herdr reads OSC 7501 isn't confirmed by its docs.

## Antigravity CLI (`agy`) and Antigravity

- **Replaces Gemini CLI:** announced 2026-05-19; Gemini CLI stopped serving individual Pro/Ultra
  and free users on 06-18 (still available with paid API keys and enterprise licences). Skills,
  hooks, subagents and extensions (now plugins) carried over, not at full parity. Written in Go;
  shares its harness with the Antigravity 2.0 app.
  https://developers.googleblog.com/an-important-update-transitioning-gemini-cli-to-antigravity-cli/
- **How a host can drive it** (`agy --help`, version 1.5.17 installed here; `agy changelog`
  to 1.5.21):
  - **ACP:** `agy acp`, a stdio JSON-RPC server, with `--process-per-session`, `--ide-mcp-port`
    (the host IDE's own MCP tools server, which is how a host offers its tools) and `--login` (ACP
    terminal auth). `session/list`, `session/load`, `session/resume` supported; subagent
    permission prompts forwarded to the host.
  - **stream-json:** `-p --input-format stream-json --output-format stream-json`;
    `--json-schema`; `--conversation` to resume.
  - **MCP** (`agy mcp add`, stdio or http), **hooks** (`hooks.json`, PostToolUse),
    `--remote-control` (browser view with notifications, voice, terminals), `--remote-agent`
    (Google-hosted sessions that keep running while the machine sleeps),
    `agy plugin import gemini|claude`. Models include Claude as well as Gemini.
- **The app:** projects are folders; chats outside a project use a scratch folder; worktrees;
  a review panel for uncommitted, branch and agent-only edits with stage, commit, amend, push and
  line comments back to the agent; comments on artifacts (plans, recordings); SSH to 64-bit
  Linux. Phone through the browser. No third-party agents. https://antigravity.google/docs/features.md
- Not verified: whether Antigravity is open source.

## Table stakes

What most of them now have:

1. A session list with state (working, needs you, done), by project, archived or snoozed.
2. A worktree per session when wanted, several sessions in one checkout when not; best-of-N.
3. **No git required:** a scratch or plain folder (T3, Orca, Antigravity, Herdr).
4. Diffs by turn, uncommitted and branch, with **line comments sent back to the agent**; commit,
   push, PR with drafted text, checks in the app.
5. Bring your own agent, mostly through **ACP**: Grok Build, Antigravity and Codex all ship ACP
   servers.
6. **Remote:** agents on an SSH host or a self-hosted server that survive the laptop closing, and
   a **phone or web view** to approve and steer (everyone above but Herdr).
7. **Agents drive the host** through MCP or a CLI: start sessions, wait on others, make worktrees.

## Differentiators

- T3: an MCP server for outside agents, with events; machines balanced as one; PR review on the
  phone.
- Orca: bots from Slack, Linear or CI that return tested PRs; failing CI back to the agent;
  per-worktree cloud VMs on your provider; emulators and computer use.
- Grok Build: sessions moving between cloud and local; an agents window for hundreds; voice.
- Herdr: a terminal-native runtime that outlives you, with a self-report state API.
- Antigravity: comments on artifacts; agent-only diffs; Google-hosted remote agents.
- None is a native (non-Electron) editor that also supervises agents it didn't start: still
  Side's opening. But every one of them now reaches the phone and remote machines.
