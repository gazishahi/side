# Agent stage polish: good enough to leave the Claude Code TUI

Status: in progress (2026-12-04: the owner took decisions 1–4 below; steps 1 and 2 built). Research in
`SIDE_RESEARCH_AGENT_SURFACE_2026-12.md`; builds on `SIDE_RFC_SESSIONS.md` (Agent = the GUI of any
session, "it must beat the TUI").

## Why

The owner, 2026-12-04: `/new` crashed Side; Claude Code's own commands don't show in `/`; the
stage "feels archaic": replies don't stream smoothly, menus look ugly, and it doesn't hold a
candle to the products doing the same thing. The Editor is Side's strongest stage; Agent should
match it.

## What the code does today

- **Commands.** `ACPHarness.handleNotification` (`Packages/SideAgents/.../ACPHarness.swift` ~716)
  drops `available_commands_update`, so the commands Claude Code reports (built-ins, `.claude/commands`,
  skills, plugin commands, MCP prompts as `mcp:name`, and the adapter's own `/mcp`, `/plugin`,
  `/remote-control`) never reach Side. The `/` list is six hard-coded rows
  (`ThinkWorkspaceViewController.swift` ~1567) plus Library prompts, prefix-matched; three of the six
  (`/manual`, `/guarded`, `/full`) set Heron's autonomy, which ACP agents don't read.
- **Streaming.** Chunks are coalesced to one flush per 35 ms (`scheduleStreamFlush`) and appended
  to the bubble as *plain text*; the markdown render happens once, when the turn ends
  (`TextBlockView.setBody`, ~2532). So mid-stream the user reads raw `**`, backticks and fences,
  text lands in network-sized lumps, and the finished message visibly re-flows into its formatted
  form. Rich blocks (code, tables, mermaid) crossfade in at the end.
- **Menus.** `MentionCompletionPopup` draws each row as one string ("/name · blurb") in a
  26 pt table: no name/description hierarchy, icons, groups, key hints or fuzzy match.
- **Tool calls.** ACP tool calls are one caption line (`→ Title · summary · ✓ result`) inside a
  "Worked for…" group; commands are cards with live output. Thinking is a condensed label.
- **Composer.** One queued message (`queuedMessage`), not a queue; no steer; editing a sent
  message just resends for ACP agents (`editAndResend`); no model/mode shortcut keys.

## Fixed in this change

`/new` crash (0.8.6, three reports 2026-12-04, all `EXC_BREAKPOINT` in
`ACPHarness.handleNotification`'s `agent_message_chunk` case). Claude Code with Remote Control on
says "Remote Control connected" as a message when each session opens, outside any turn, so
nothing cleared `streamingIndex`. `/new` emptied `entries` but left the index; the new session's
same message indexed the empty list and trapped. `clearEntries()` now empties the entries and
every index into them; the two other places that emptied the list (opening an archived or a
listed chat) had the same hole. Test: `testANewConversationAfterAnOpeningMessageTakesTheNextOne`.

## Proposed work, in order

Sizes are rough: S ≈ a day, M ≈ 2–4 days, L ≈ a week, for one session with on-screen checks.

### 1. Provider commands in `/` (M)

- Read `available_commands_update` into a live per-session list on `ACPHarness`
  (`availableCommands: [name, description, hint]`), replaced whenever the agent resends it.
- The list arrives only once a session is open; Side already opens one ahead of the first message
  (`prepareSession`), so `/` fills within a second of the stage opening. Show "Loading Claude
  Code's commands…" until then rather than an empty or Side-only list.
- Choosing an agent command inserts `/name ` into the composer (not run on pick), with its hint as
  ghost text after it; sending sends the text as an ordinary prompt (that's all ACP asks).
- Unknown `/x` is refused before sending (since Claude Code 2.1.274 an unknown command costs a
  model turn).
- Side's own commands stay, in their own group: `/new`, `/history`, `/library`. Drop the three
  Heron autonomy commands; the agent's own modes are in the pill.

### 2. Smooth streaming (M–L)

- **Paced reveal** (Zed's rule): keep the received text as the truth and reveal a prefix on the
  display link, `pending / 200 ms` per frame on grapheme boundaries, so bursts become an even
  flow and nothing lags more than ~200 ms. Any structural event (tool call, turn end) reveals the
  rest at once.
- **Formatted while streaming**: split the reply into closed markdown blocks (blank line outside
  fences); finished blocks are rendered once and frozen, only the open tail block re-renders.
  An open code fence draws as a code block from its first line. The end-of-turn re-flow goes away.
- **One-shot fade** for each new block (opacity, ~300 ms, never replayed; off under Reduce Motion).
- Measure it: token-to-glyph latency and dropped frames on a long reply, before and after, the way
  Alloy's numbers are measured, so the claim is exact.

### 3. A command palette and menus that look designed (M)

- One menu component for `/`, `@` and the + menu: rows ~28 pt, name in medium weight, description
  secondary and one line (tooltip only when cut), group headers (Side · Claude Code · Skills · MCP),
  a symbol per row, key hints on the right, selection that follows the keyboard.
- Ranking: exact name, prefix, word boundary, fuzzy; description matches last.
- Same glass/vibrancy as the system menus (behind-window, as the popup already uses), sized to
  content. Rules first, in `DesignSystem.swift`, then the component (design coherence).

### 4. Tool calls, thinking and permissions (M)

- One line per read/search, merged runs ("Read 6 files"); edits as diff cards; commands as the
  existing cards; a permission prompt as an open card with Return = allow, Esc = deny.
- Every file in a tool line opens in Editor at the range.
- Thinking stays folded in its group, open to whoever wants it (the owner, 2026-12-04: not
  shown by default; this replaced "expands while it streams").

### 5. Composer: queue, steer, interrupt (S–M)

- A queue strip over the composer: items editable, removable, sendable now. Enter queues while
  the agent works; ⌘Enter steers (sends now). Stop pauses the queue rather than sending it.

### 6. Scroll and long transcripts (S)

- Pin the sent message near the top with room below for the reply; stop following the moment the
  user scrolls up; a "Jump to latest" pill. (Realization by screens already exists.)

### Later, worth discussing

- Provider replies as native UI: `/context` and `/usage` as gauges, not text.
- Structured command arguments from `argument-hint` (`[file]` completes files).
- Transcript density toggle (Normal / Thinking / Verbose, ⌃O as in Claude desktop).
- Edit-and-resend and rewind for ACP agents (fork the agent's session at a message).

## Decisions

Taken by the owner, 2026-12-04:

1. Order as above: commands, streaming, menus, tools, composer, scroll. Commands first.
2. A picked agent command is inserted as `/name ` for the user to finish and send, not run.
3. `/manual`, `/guarded`, `/full` (Heron's) are dropped.
4. Streaming: paced reveal and per-block rendering together.

## Built

- **Step 1 (2026-12-04).** `ACPHarness.availableCommands` from `available_commands_update`, kept
  across a new conversation until the new session lists its own. `/` lists Side's commands, then
  the agent's, then Library prompts; picking an agent command inserts `/name ` with its hint as
  ghost text; an unknown `/name` isn't sent ("Claude Code has no /name"). Not yet: the
  "loading" row before the list arrives, grouping and fuzzy ranking (step 3).
- **Step 2 (2026-12-04).** `StreamPacer` reveals a reply on a display link, `pending × frame /
  200 ms` a frame (about 200 ms behind a steady stream); a new entry after the text shows the
  rest at once, the turn's end lets it finish first. `TextBlockView` renders finished blocks
  (`MarkdownRenderer.finishedBlocksEnd`: a blank line or a closed fence) once and the open block
  each frame; the settled message is rendered the same way, so it doesn't re-flow. Each block
  fades in once (0.3 s, none under Reduce Motion). Paragraph styles are interned: separate equal
  style objects made AppKit's attribute table grow with the message. Cost, `stream.think`: 0.10
  ms a flush before, 0.45–0.52 ms after (three runs, linear in the message); the budget was
  raised from 0.25 to 1 ms (owner's call), since the open block is rendered as markdown each
  frame instead of appended as plain text. A last line that is only markup (`-`, `##`, a fence's
  backticks) waits for its text: drawn, it showed as plain text and then vanished, and the bubble
  shrank and grew back (it "shook").
- **Step 2, measured (2026-12-04).** `StreamProbe` (on under UI testing or SIDE_STREAM_PROBE=1)
  times each chunk from reaching the main thread to the display-link frame that shows it
  (`targetTimestamp`), and counts reveal frames more than 1.5 refreshes apart. Release build on
  screen, 120 Hz, machine load 7–9, stand-in agent, three runs each:
  - Pipeline alone (a chunk arriving with everything before it shown): 12–16 ms, one to two
    frames.
  - Steady stream (4 characters every 15 ms, ~270/s, 399 chunks): first glyph p50 121 ms, p95
    130–133 ms; all of it p50 137 ms, max 207–220 ms. The pacing's ~200 ms horizon is most of it.
  - Uneven bursts (3–150 characters, 20–300 ms apart): first glyph p50 59–61 ms, max 117–119 ms;
    all of it p50 221–229 ms, max 384–394 ms.
  - Dropped frames: 2–3 of ~1,010 (steady), 1–3 of ~180 (bursts). Frame work p95 2.7–2.9 ms,
    max 4.6 ms, against 8.3 ms a frame.
  Not in it: the pipe from the agent and the hop to the main thread before the probe sees a
  chunk; the display link's target time stands for "on screen".
  The probe also records the streaming bubble's place each frame. It found the reply jumping a
  line down and back with every line it gained (15 times a reply, 18 pt): the growth was laid
  out inside the follow animation, and a row grew a line while its bubble kept its old height for
  two frames at the row's foot. Laid out at once, with only the scroll animated: none, pinned or
  following. And the owner saw a flicker: each block was meant to fade in once, but the block
  still arriving started a new fade whenever its last ended (every 0.3 s) and again when it
  finished; `Streamed.faded` keeps each block's fade to one.
  Pacing then moved to 100 ms, the owner's pick after trying both (steady stream first glyph p50
  56 ms against 110 ms; bursts 15 ms against 65 ms; no jumps, frames as before).
- **Commands fold (2026-12-05).** A command shows on its own card while it runs; when the turn
  is over it goes into the "Worked for…" group with the work around it (`foldFinishedCommands`:
  a run of groups and commands becomes one group in the first one's place), and a finished one is
  a line in its group when a conversation opens. Such a group ends when what followed began, so
  its time includes the command's running. Under a second, a group states no time ("Worked ·
  2 steps", "Thought briefly"): "Worked for 0s" was the owner's complaint.
- **Step 2, rich blocks (2026-12-04).** A diagram, table or picture is drawn as soon as its block
  is finished (its closing fence, or the blank line after a table or picture), not when the turn
  ends: from its first block the reply is a `RichMessageView` streaming the text after its last
  block into a live bubble, and at the turn's end that bubble settles in place, so nothing is
  built again (a diagram drawn twice flashed). Only text finished since the last look is
  searched: a block never spans a block boundary. Each block fades in on its own; a crossfade of
  the whole message left a ghost of it offset as the transcript scrolled. A Markdown table's rows
  wait for the table to end instead of showing as pipes run together.
- **Step 3, `/`, `@` and + (2026-12-04).** `DS.Menu` holds the rules; `SuggestionItem`
  rows (symbol, name in medium, one line of description cut at its end with a tooltip only when
  cut, ↩ on the selected row) in `MentionCompletionPopup`. Nothing typed: grouped under Side,
  the agent, MCP (`mcp:` names) and Library, with "Loading Claude Code's commands…" until the
  session lists them. Typed: one ranked list, the best match selected (`SuggestionRanking`: the
  editor's `CompletionRanker` on names and on each part after `:` `-` `_` or a space, then
  description matches). `@` rows are a file's name and its folder. A worktree's `.git` file is no
  longer offered as a file. The + menu is the same component (`showMenu(items:above:)`), grouped
  Add, Conversation, Library: the row under the pointer is selected, arrows and Return work, a
  click elsewhere or Escape closes it; the popover and its row class are gone. Not yet: key hints
  for commands with shortcuts.
- **Step 4, tool lines (2026-12-04, in progress).** ACP tool calls other than commands are an
  `AgentToolPresentation` (kind, title, files with lines, status, result), kept in the session log
  (a tool record from before still reads as the old line). `ToolLines`: a symbol per kind, the
  files the title names made links that open in Editor at the line (an edit's file comes from its
  diff: Claude Code doesn't list it in `locations`), the others after it; "…" while running, a
  failure's message in orange; reads in a row are one line ("Read 4 files: A, B, C +1 · 1
  failed"), searches likewise.
- **Step 4, edits (2026-12-04).** An edit that carries its diff is an `AgentEditCard`, a block
  of its own (as a command's card is), not a line in the collapsed group: the file as a link,
  +added −removed, and the diff drawn by Review's `DiffBody`, computed off the main thread once
  per edit (`GitDiffComputer.unifiedDiffText`). Claude Code's Edit sends the snippet it
  replaces, which a diff numbers from 1: the hunks are moved to the snippet's line (the line the
  agent gave, else where its new text sits in the file now, if it's there once). Diffs up to
  64 KB are kept in the session log; a larger edit reads back as its line.
- **Step 4, permission keys (2026-12-04).** While a prompt waits (phase `awaitingApproval`) the
  composer is off, so its Return never fired; the stage now watches the window's keys then
  (`refreshPermissionKeys`, a local key monitor from phase change to phase change): Return answers
  allow once (else always), Escape reject once (else always), any modifier or other key passes.
  The card says so ("↩ Allow   esc Reject") until it's answered. Thinking stays as it was:
  folded in its group, its header saying "Thinking 3s" while it streams (the owner's call).
- **Step 5, queue and steer (2026-12-04).** The owner chose a real queue over the single
  queued message, and steering for ⌘Return. Claude Code's adapter (claude-agent-acp 0.114)
  supports steering: it advertises `_meta.steering.supported` and takes `_session/steering`
  (`idleBehavior: promptRequired`), injecting the message into the running turn; the turn ends
  once it's answered. `ACPHarness.steer`; an agent without it is stopped and the message sent
  then. `MessageQueue`: Return while the agent works adds a message; each clean turn end sends
  the next; a Stop or an error pauses it ("Paused after the turn stopped", Resume). The strip
  above the composer has Send Now (steers), Edit (back to the composer) and Remove per message,
  three shown. Moving to another conversation empties it; reattaching to the same one doesn't.
- **Step 6, scroll (2026-12-04).** `isFollowing` replaces "within 80 pt of the bottom": only the
  user's own scrolling (`NSScrollView` live-scroll notifications) stops it, reaching the bottom
  by any means resumes it, and sending a message does too. Every place that used to scroll to the
  bottom regardless (a new block, a tool line's update) now leaves a reader where they are, and
  "Jump to latest" shows while they're away. A sent message is pinned: the transcript's bottom
  inset gets room enough for it to sit at the top of the view, shrinking as the reply grows, so
  following holds it there until the reply fills the view, then follows the reply. Following
  watches the transcript's height (a diff computed late, a reply settling), and a snap to the
  end replaces a reply's follow animation still in flight (which had landed it 180 pt short).
