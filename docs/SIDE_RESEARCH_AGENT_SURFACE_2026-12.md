# Research: the agent conversation surface, December 2026

Status: reference (2026-12-04): research behind `SIDE_RFC_AGENT_STAGE_POLISH.md`; it decides nothing.

Scope: how the conversation itself is rendered (streaming, commands, tool calls, composer, menus). Orchestration (sessions, worktrees, remote, review queues) was covered in the earlier report and is left out here. Zed and T3 Code were read at source: Zed `fff0cda` (2026-12-04), T3 Code `b77fb7e` (2026-12-04), claude-agent-acp `871487e` (v0.114.0, 2026-12-03). Everything else comes from official docs. Anything marked [2nd] comes from a secondary source.

**Side today (checked in this repo):** `Packages/SideAgents/Sources/SideAgents/ACPHarness.swift` (around line 716) handles `user_message_chunk`, `plan`, `agent_message_chunk`, `agent_thought_chunk`, `tool_call`, `tool_call_update` and `config_option_update`. It **drops `available_commands_update`**: no file in the repo mentions it, `slash_commands` or `supportedCommands`. That one gap is why provider slash commands are missing.

---

## ACP spec: `available_commands_update`

Source: https://agentclientprotocol.com/protocol/slash-commands
- The agent sends it as a `session/update` notification (`sessionUpdate: "available_commands_update"`, required `availableCommands[]`). The agent "MAY" send it after the session is created, and may resend it "at any time during a session" to add commands, remove them or change their descriptions. Clients must treat it as a live list that can change, not a one-off snapshot.
- `AvailableCommand` = `name` (required), `description` (required), optional `input: { hint }`. The only input type is unstructured text. `hint` is shown "when the input hasn't been provided yet".
- Invocation is **not** a separate RPC. The client sends `/name args` as ordinary text in `session/prompt`, and it may carry images and other content blocks too. The spec doesn't say what happens to unknown commands.

## Claude adapter (now `agentclientprotocol/claude-agent-acp`)

Repo: https://github.com/agentclientprotocol/claude-agent-acp (npm `@agentclientprotocol/claude-agent-acp`; the old `zed-industries/claude-code-acp` URL now lands here). The README lists custom slash commands, images, tool calls with permission requests, edit review, TODO lists, interactive and background terminals, and client MCP (including MCP-over-ACP).

How the list gets built (`src/slash-commands.ts`):
1. It starts from the commands Claude Code reports through the Agent SDK (`query.supportedCommands()` and `system/init`).
2. It **drops terminal-bound commands**, which the CLI tags on `system/init` as `terminal_slash_commands` (CLI 2.1.232+, see `src/v1/acp-agent.ts:1023`). Their UI lives in the CLI's own terminal.
3. It also drops a hard-coded `UNSUPPORTED_COMMANDS` list: `clear`, `cost`, `keybindings-help`, `login`, `logout`, `output-style:new`, `release-notes`, `todos`. The code gives no per-item reason, but they are terminal UI, auth flows the client owns, or features the adapter already maps to ACP (TODOs become `plan` updates).
4. Each command's `argumentHint` becomes ACP `input.hint`.
5. MCP prompts (`"name (MCP)"`) are renamed to `mcp:name`.
6. Skills carry `_meta` with kind `skill` and their `SKILL.md` path, but only for one particular client ("AIR").
7. The adapter adds commands it runs itself, because Claude Code refuses them in SDK mode: `/mcp` (status, reconnect, enable, disable), `/plugin` (aliases `/plugins` and `/marketplace`, not offered in remote sessions) and `/remote-control` (`src/adapter-command.ts`).
8. Names with whitespace are removed, and duplicate names are reduced to the first.

The SDK docs back this up: `system/init.slash_commands` "mixes built-in commands, bundled skills, your user-invocable skills, and `.claude/commands/` files". Commands "that need an interactive terminal, such as `/theme` and `/terminal-setup`, don't appear". An unknown `/x` is sent to the model as plain text and still costs a turn (since v2.1.274). A built-in that isn't available returns "`/theme isn't available in this environment.`" (https://code.claude.com/docs/en/agent-sdk/slash-commands).

The adapter streams with `includePartialMessages: true` (`src/v1/acp-agent.ts:10909`). It accumulates text and thinking deltas per block and drops empty ones (`src/streamed-text.ts`), so the client gets fine-grained chunks.

---

## Zed agent panel (GPUI, Rust): the closest analogue to a native AppKit app

**1. Streaming.** Zed treats smoothness as a pacing problem, not a parsing problem.
- `crates/acp_thread/src/acp_thread.rs` `push_assistant_content_block_with_indent` (around line 5914): "buffer for smooth streaming instead of appending all at once which may feel more choppy." Each chunk is stored right away as the authoritative content (`append_deferred_text`). What is *displayed* is a `StreamingTextBuffer` that a 16 ms timer drains (`TASK_UPDATE_MS = 16`).
- The drain rate adapts: `bytes_per_tick = pending_bytes / REVEAL_TARGET(200 ms) * 16`, recomputed on every new chunk (around line 6076). So **whatever is backlogged is always revealed within about 200 ms**: bursty network chunks become an even flow, and the display never falls behind.
- The reveal cuts on UTF-8 boundaries (`ceil_char_boundary`). Any structural change (a new entry, a switch from thought to message, a tool call) calls `flush_streaming_text`, which reveals everything at once, so ordering is never wrong.
- Markdown (`crates/markdown/src/markdown.rs:1027 append`, `1254 parse`) reparses the whole source on a **background thread**. While a parse is in flight, new appends only set `should_reparse`, so parses coalesce. The previous parse stays on screen until the new one lands ("keep existing content visible until new parse completes").
- Code-block syntax highlights are computed at parse time and **reused across parses for unchanged blocks** (test `test_code_block_highlights_reused_when_streaming`, line 6020), so a growing reply doesn't re-highlight finished fences.

**2. Slash commands.**
- `crates/agent_ui/src/completion_provider.rs:1010 search_slash_commands` merges ACP `available_commands`, skills and local commands, then fuzzy-matches **on the name only** (`fuzzy::match_strings`, at most 100 results, on the background executor).
- Results are grouped under headers: Commands, then "MCP Server Commands", then agent commands (`category_order`). The command's origin appears as a muted suffix that the filter ignores (`build_slash_item_label`).
- After a command is picked, its `input.hint` is drawn as an **inline ghost hint (inlay) right after `/name `** in the editor (`message_editor.rs:680-720`).
- `validate_slash_commands` (`message_editor.rs:794`) rejects unknown commands before they are sent. Same-named skills are disambiguated as `/<scope>:<name>`.
- Zed's docs name only `/compact` for its own agent and `/login` for Claude Agent (https://zed.dev/docs/ai/agent-panel, https://zed.dev/docs/ai/external-agents).

**3. Tool calls and thinking.**
- `thread_view.rs:9988 render_tool_call`: edits, terminals and anything awaiting confirmation use a *card* layout. Other tools render as a single collapsible line. Confirmation forces the card open (`is_collapsible = has_content && !needs_confirmation`).
- Diffs are live editor instances (`render_diff_editor`). Terminal output is a real embedded terminal (`render_terminal_tool_call`).
- Thinking has a setting, `thinking_display` (Auto/Preview/…). In Auto, the block that is streaming expands itself and collapses again when thinking ends, unless the user has toggled it (`entry_view_state.rs:151`).
- Permissions: Allow Once and Allow Always are actions with keybindings (`thread_view.rs:3538`). Domains and paths in sandbox prompts are scanned for homoglyphs, bidi overrides and invisible characters, and the allow button is blocked when any are found (`unicode_confusables.rs`).

**4. Composer.**
- `@` mentions cover files, directories, symbols, threads, skills, diagnostics, branch diffs and URLs. Pasting or dragging images works.
- Messages sent while the agent works are **queued**. Queued messages can be edited or removed, sent now with double-Enter, or marked "Steer" to interrupt at the next step (Zed's own agent only).
- `crates/agent_ui/src/conversation_view/message_queue.rs` is a small state machine (`AutoProcess`/`Paused`/`AbsorbingCancel`) that avoids sending twice after a cancel.
- Model picker: `cmd-alt-/`. Favorite models: cycle with `alt-tab`. `cmd-enter` in the picker applies a model to this thread only (https://zed.dev/docs/ai/agent-panel; `model_selector.rs`).

**6. Beyond a TUI.**
- Click a past user message to edit and resend it.
- A review accordion above the composer lists changed files with line counts and a per-hunk keep/reject multibuffer (`shift-ctrl-r`).
- "Follow the agent" moves the editor along with the agent's edits.
- The transcript is a virtualized `ListState` that follows the tail.
- Keyboard thread navigation jumps prompt to prompt (`ctrl-alt-pageup/down`).

## T3 Code (React/Electron, open source)

**1. Streaming.** T3 Code's answer is block splitting plus a CSS fade.
- `apps/web/src/components/chat/markdownStreamBlocks.ts splitMarkdownBlocks` cuts the reply at blank lines that close every open block. It gives up (returns `null`) on syntax that spans the whole document: footnotes, raw HTML, `$$`, reference definitions, duplicate heading slugs.
- `ChatMarkdown.tsx:2237` comment: "Streaming re-renders only the last block". Finished blocks cache their parse (`cache={!isStreaming || index < blocks.length - 1}`).
- `index.css:2325-2340` fades each **newly inserted block** with `@starting-style { opacity: 0 }` and a 600 ms ease-out, "so the chunk does not pop… Opacity only, one shot, no layout change". The fade respects `prefers-reduced-motion`, and replies already shown don't fade again on remount.
- A code fence's run button and preview stay off until the fence is closed (`isClosedCodeFence`, line 1942-1973).
- T3 Code has **no** per-character pacing. Its granularity is the block.

**2. Slash commands.**
- The Claude list comes from the Agent SDK's `init.commands`, gathered by a **probe before any session exists** (`apps/server/src/provider/ClaudeProvider.ts:383 parseClaudeInitializationCommands`, line 592), so `/` works on a fresh thread. Commands are deduplicated, and `argumentHint` maps to `input.hint`.
- Ranking (`composerSlashCommandSearch.ts`): name exact, then prefix, then word boundary (`- _ /`), then substring, then fuzzy, and only after all of those, matches on the description.
- Some commands only make sense at the start of a message (`/side`, `/btw`, `/clear`, provider commands), so they are hidden mid-sentence.
- Menu rows (`ComposerCommandMenu.tsx`): an icon, the name in `text-xs font-medium` truncated at 45%, and a one-line secondary-colored description with a tooltip **only when it is truncated**. Skills carry a source badge (App, Repo, Project, Personal, System, Provider). Listbox labels name each trigger ("Commands", "Skills", "Files and folders").

**3/4/6. Tool calls, composer and the rest.**
- Work is grouped into work-group rows with a live elapsed timer (`TimelineWorkGroupRows*`).
- The transcript is virtualized with LegendList.
- When a run starts, the **user's message is anchored near the top** and space is reserved below it for the reply (`resolveChatListAnchoredEndSpace`, `MessagesTimeline.tsx:867`). This is the ChatGPT-style pin. Live following turns off while the user reads history (`liveFollowEnabled`).
- Other pieces: a timeline minimap (`TimelineMinimap.tsx`), in-thread find (`ThreadFindBar.tsx`), editing queued messages (`queuedMessageEdit.ts`), a composer stash, prompt history, and a model+effort picker in the composer.

## Claude Code desktop (Code tab)

Source: https://code.claude.com/docs/en/desktop
- **`/` and the + menu both list commands:** "built-in commands, your custom skills, project skills… and skills from any installed plugins". A picked command sits highlighted in the input, with the task typed after it.
- **Composer.**
  - Corrections typed mid-turn are sent "without stopping the running action" and read when the current action completes. The stop button interrupts.
  - After a reply, a gray suggested prompt appears in the empty composer, and Tab accepts it.
  - `@file` mentions. Attach or drag images, PDFs and other files. Right-click a path to "Attach as context".
- **Mode, model and effort controls** sit in a row under the prompt: Manual, Accept edits, Plan, Auto, Bypass. Shortcuts: `Cmd+Shift+M` (mode), `Cmd+Shift+I` (model), `Cmd+Shift+E` (effort).
- **Transcript density** is a user choice. `Ctrl+O` cycles Normal ("Tool calls collapsed into summaries, with full text responses"), Thinking, and Verbose.
- **Diff review.** The `+12 -1` counts open a Changes pane. Hovering a line and clicking + adds an inline comment, and `Cmd+Enter` submits all comments in one batch.
- **Side chat** (`Cmd+;` or `/btw`) reads the main thread without writing to it. `Cmd+/` shows every shortcut.

## OpenAI Codex app

The docs available today are thin on the chat surface.
- Shortcuts (https://learn.chatgpt.com/docs/reference/commands):
  - Command menu `⌘K` or `⌘⇧P`. Find in chat `⌘F`, next and previous match `⌘G` / `⌘⇧G`.
  - **Approve request: Return, decline: Esc**, whenever an approval request is open.
  - Up arrow in an empty composer restores the previous prompt.
  - "Next chat needing attention" `⌘⌥A`. Review tab `⌘⇧G`.
- Slash commands include `/review`, `/status` (context and rate limits) and `/plan`. Follow-ups can be sent while a `/goal` runs (https://developers.openai.com/codex/app/commands, which redirects to the URL above).
- In the CLI, Tab queues a follow-up (https://developers.openai.com/codex/cli/features). I could not confirm that the app's queue or steer works the same way.

## Conductor (conductor.build; joining Meta per its changelog)

- Custom commands live in `.claude/commands/` and appear when you type `/` (https://www.conductor.build/docs/reference/slash-commands).
- Claude Code's default and plugin commands work too (changelog 0.25.0: https://www.conductor.build/changelog/0.25.0-workspace-storage-improvements-ai-response-metadata-and-slash-commands).
- Checkpoints: a Claude Code hook saves the branch state to a private git ref before each response. This enables turn-by-turn diffs and reverting to any turn (https://docs.conductor.build/core/checkpoints, https://blog.conductor.build/checkpointing).

## Warp (agent mode)

- The `/` menu filters as you type and mixes built-ins (`/add-mcp`, `/add-rule`, `/compact`, `/conversations`), saved prompts from Warp Drive, and skills. Commands that cost credits carry a `*` (https://docs.warp.dev/agents/capabilities/slash-commands/).
- **Queue panel:** a collapsible panel above the input where queued prompts can be reordered, sent early, edited or deleted. `⌘⇧J` toggles auto-queue. An error or stop pauses the queue and keeps it intact. "Shell commands are never queued." (https://docs.warp.dev/agents/local-agents/interacting-with-agents/prompt-queueing/)

## Orca (native chat)

Source: https://orca.dev/docs/agents/native-chat
- **Tool calls:** finished tool work collapses into a compact row, and "long runs of thoughts and tool calls collapse into one expandable row". Active Codex tool calls show live progress. Edits appear as inline diff cards plus a changed-files summary. A running turn has one activity row at the end of the transcript.
- **Commands:** `/` opens a grouped list of commands and skills. The picker inserts whatever token the agent expects (`/skill` for Claude, `$skill` for Codex). Orca runs `/clear` and `/compact` itself and passes agent-owned commands such as `/init` through.
- **Composer and turns:** Enter queues a message, and `Cmd+Enter` steers it into the running turn. "Rewind to here" goes back to an earlier message. Claude's structured questions appear as answerable cards.
- **Chat and TUI:** a live session can be switched between chat and TUI from the tab's context menu. Chat won't send while the same conversation is open in a terminal that may still be writing to it.

## Grok Build Agents Window (formerly Cursor)

Sources: https://docs.grok.com/build/agents-window/agent/overview; cursor.com docs now redirect there.
- **Queue and steer:** Enter queues, and queued messages can be reordered by dragging. `Cmd+Enter` sends immediately. A steer is delivered "at the agent's next tool call".
- **Checkpoints** are taken automatically before significant changes. Clicking one previews the files, and restoring "reverts files only".
- **Search and side chats:** `Cmd+K` searches conversations and `Cmd+F` finds text in a chat. `/btw` or `/side` opens a side chat, which can be @-mentioned back into the main thread.

---

## Patterns worth taking (ranked by impact for Side)

1. **Handle `available_commands_update` and populate `/` before the first prompt.** Side drops it today.
   - Store the list per session and update it live.
   - Show `input.hint` as ghost text after the command, as Zed does.
   - For Claude, run a probe like T3 Code's so `/` works on a fresh session. The adapter only sends the list once a session exists.
   - Merge in Side's own commands, grouped by source: Side, then Agent, then MCP (`mcp:` prefix), then Skills. Use badges the way T3 Code does.
   - Validate before sending. An unknown `/x` costs a model turn in Claude Code ≥ 2.1.274.
2. **Paced reveal decoupled from arrival (Zed's 200 ms rule).** Keep the authoritative text separate from the displayed prefix.
   - A `CADisplayLink`/`NSView.displayLink` tick reveals `pending / 200 ms` bytes per frame on grapheme boundaries. On any structural event, flush everything.
   - This is the single biggest cure for "doesn't stream smoothly", and it costs almost nothing.
3. **Only re-lay out the last block.** Split the reply into closed blocks as T3 Code does (with the same give-up rules) and keep a finished block's `NSAttributedString`/TextKit 2 layout frozen. Only the tail block re-parses and re-lays out.
   - Parse off the main thread and coalesce as Zed does, keeping the old layout until the new parse lands.
   - Reuse code-block highlights for unchanged fences.
   - Hold code-block actions (copy, run, apply) until the fence closes.
4. **One-shot opacity fade on newly inserted blocks**: a `CABasicAnimation` on the block layer, about 300–600 ms ease-out, never replayed on scroll-back, and off with Reduce Motion. No layout animation.
5. **Queue, steer and stop as first-class objects.** A queue strip above the composer where items can be edited, reordered, sent now or deleted (Warp, Zed, Grok Build). Enter queues and Cmd+Enter steers or interrupts (Orca, Grok Build). The queue pauses on error or stop rather than flushing. Zed's `AbsorbingCancel` state shows the double-send trap to avoid.
6. **Tool-call density policy.**
   - One-line rows by default, and consecutive runs of reads and searches merge into a single "N steps" row (Orca, T3 Code).
   - Edits, terminals and pending permissions render as cards that are always open (Zed).
   - Thinking auto-expands while it streams and collapses when done unless the user touched it (Zed Auto).
   - A global Normal/Thinking/Verbose toggle on `Ctrl+O` (Claude desktop).
7. **Permission prompts as keyboard-first inline cards.** Return approves and Esc declines (Codex), with explicit Allow once / Always / Deny. Flag suspicious Unicode in paths and hosts (Zed).
8. **Scroll that doesn't fight.** Pin the sent user message near the top and reserve space below for the reply (T3 Code). Stop auto-following the moment the user scrolls up, and show a "jump to latest" pill. Virtualize long transcripts (NSTableView/NSCollectionView with cached heights).
9. **Premium menus.** Visual traits seen across these products:
   - Rows about 28 pt tall; the name in medium weight, the description in secondary color on one line, truncated, with a tooltip only when cut.
   - Group headers; source badges.
   - Match on the name first and the description last.
   - A keyboard hint at the right (`⌘⇧I`).
   - Search-in-menu for the model picker, with favorites and cycling (Zed `alt-tab`).
   - Commands that only make sense at the start of a message hide elsewhere.
10. **Editing, rewind and fork.** Click a user message to edit and resend (Zed). Rewind to here (Orca). Per-turn git-ref checkpoints with a turn diff (Conductor). Side already has `Checkpoint*.swift`, so expose it per message.

## Where Side could go further

- **Native text all the way down.** Every product here except Zed renders HTML. A TextKit 2 transcript with frozen per-block layouts, a per-frame reveal and real `NSTextView` selection across blocks would beat all of them on long-transcript performance and feel. Side's Alloy work already measures frames, so publish the numbers: keystroke-to-glyph and token-to-glyph latency.
- **Commands with structured arguments.** ACP has only a free-text `hint`. Side could parse `argument-hint` (`[file] [--flag]`) into tokenized slots with completion: files for `[file]`, branches for `[branch]`. Nobody does this.
- **Provider commands rendered as UI.** Turn `/context`, `/usage` and `/status` replies into native cards (a context bar, rate-limit gauges) instead of markdown text. The claude-agent-acp adapter already reformats `/mcp` output, which shows the appetite.
- **Tool rows that jump straight to the code.** Every Read, Edit or Grep row should open the file at the exact range in Side's editor, with the agent's edit shown as an inline diff in that file (the follow-agent idea, without moving the user's cursor unasked).
- **A unified command line.** One `/` menu that mixes agent commands, Side commands (split, review, checkpoint) and recent prompts, with ⌘K reusing the same ranked list.
- **Honest streaming state.** Show "waiting for model" and "tool running 12 s" next to the reveal cursor (T3 Code's timer), so a stalled stream never looks the same as a smooth one.
