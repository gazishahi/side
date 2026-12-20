# Changes, rebuilt: the record of work

Status: agreed (2026-12-09: the owner took every decision below, the layout after trying the
prototype in `prototypes/changes-ledger/`; built through phase 6 by 2026-12-19; what each phase left out is said under it). Replaces the
"Changes, rebuilt as review" section of `SIDE_RFC_SESSIONS.md` and its phase 4. Decision record:
`docs/adr/0004-changes-records-work.md`.

## Why

The owner almost never opens Changes (2026-12-08). Reading the stage against how work happens
in this repository says why:

- **It waits for a ritual nobody performs.** The review queue (`ReviewQueue.swift`) holds a
  checkout's *uncommitted* hunks, grouped by author, to approve and then commit. Agents commit
  their own work. In the nine days to 2026-12-09 this repository took 71 commits, all on `main`,
  all made by agents from a shell command. When a session finishes there is nothing in the
  queue; the stage says nothing changed, or shows one flat diff against the upstream.
- **It is three designs in one view.** `ReviewWorkspaceViewController.swift` (2,082 lines) holds
  the track era (intent, checkpoint timeline, Promote, Publish, verification, sibling overlap),
  the sessions era (the queue, approvals, Ask for Changes) and the plain-folder history.
- **Its jobs moved.** An agent's edits are diff cards in Agent, with a changes pill; the agent's
  account of its work is in the conversation; what needs you is in the activity pill.
- **Its unit is the hunk.** One change here is typically 100–1,100 lines over 3–18 files. Nobody
  reads that hunk by hunk, several times a day, across sessions.
- **The field has the same panel.** T3 Code, Orca, Antigravity and Grok Build all show a diff by
  turn, uncommitted or branch, with line comments back and commit or PR
  (`SIDE_RESEARCH_AGENT_LANDSCAPE_2026-12.md`). It is table stakes, and it is the panel described
  above.

The question a person has is no longer "do I accept these lines?". It is: **what happened to my
project, and can I stand behind it?**

## Thesis

**Changes is the record of work: every change made to the project, by any session, with what was
asked, what the agent says it did, what was run to check it, and what it touched. It reads at
three depths, so attention goes where the risk is, and any change can be questioned or undone.**

It records; it doesn't gate. Nothing waits in Changes for approval.

## What the prototype's data showed

`prototypes/changes-ledger/build.py` builds the ledger for this repository from Claude Code's
transcripts and git (nine days, three sessions, 129 requests, 71 commits):

1. **A request is not a change.** Work runs "do it", "now fix this", "yes, commit" over several
   requests: one request per change gave 74 entries titled "Yes" and "Try now", with the tests in
   one entry and the commit in another. Grouped from one commit to the next there are 56, each
   with a real title (the commit's) and its evidence in one place.
2. **Edit events miss most edits.** One session made 1,608 shell calls and 86 Edit or Write
   calls. What a change touched has to come from git (its commits, or a snapshot), not from
   edit events.
3. **Commits can be tied to sessions without the agent's help.** A commit's output seldom names
   it (`-q`, scripts). All 71 commits were matched to a session by one rule: the commit was made
   while that session's `git commit` command was running.
4. **Evidence is there to read.** 50 of 56 changes ran tests after their last edit; 2 ran
   nothing; 1 was edited after its last test run.
5. **Risk flags need calibrating.** Flagging the project file and `scripts/` marked 10 of the
   latest 14 changes; a list nobody trusts. Narrowed to dependencies, entitlements, CI, release
   scripts and size, 6 of 14, still too many to be a signal.

## The model

- **Change:** one session's work in one checkout from one commit to the next. What follows its
  last commit is the change **in progress**. It has:
  - **requests:** what was asked, in order;
  - **account:** what the agent says it did: its commit message, else its last reply;
  - **evidence:** the commands run that check work (tests, builds, checks), each with whether it
    succeeded and when, and whether edits followed it;
  - **footprint:** the files it touched, by area, with lines added and removed;
  - **content:** its commits, or for work in progress the difference between two snapshots;
  - **state:** in progress, committed, pushed; and whether you have seen it, and marked it
    understood.
- **Work nobody's session explains** (a commit from another tool, your own commit) is a change
  too, with the commit's author and no requests or evidence. The ledger is complete or it is not
  a record.
- **Evidence says only what happened:** "tests ran 4 times; the last succeeded at 14:02, after
  the last edit". Never "correct" or "verified".

### Where it comes from

| Part | Source | Have it? |
|---|---|---|
| Session, requests | hooks (`UserPromptSubmit`), Side's own Agent sessions | yes (`HookInbox`, `AgentSessionStore`) |
| Commands and their outcome | hooks (`PostToolUse`, `PostToolUseFailure` on Bash) | yes (`ChangeLedgerStore`) |
| Commits of a change | `git log` + the time the session's `git commit` ran | yes (`ChangeLedger.build`) |
| Account | commit message; else the turn's last reply (`Stop`, or the transcript it names) | new; the `Stop` field is not checked yet |
| Content in progress | a snapshot at each turn's start and end | yes (`ChangeSnapshots`; a plain folder's are `ShadowHistory`'s, not joined yet) |
| Who wrote a line | `Attribution` | yes |
| Pushed | `git branch -r --contains` | trivial |

The record is kept per checkout beside the attribution (`<git dir>/side/changes.jsonl`; a plain
folder's in Application Support), never in the project's files. Side reads hooks, not
transcripts; the prototype reads transcripts only because it looks backwards.

## The stage

Three depths, the same for every change:

1. **Glance** (a line): when, the title, the evidence in two words, its size, a flag if one.
2. **Brief** (a page): asked, what it says it did, evidence, footprint. Enough to decide whether
   to read further. No diff.
3. **Read:** the diff, in the real editor (`DiffDocumentView`), flagged files first, moved and
   mechanical changes folded. Comment on lines; the comment goes to the session.

Actions on a change: **Ask** (a reply to its session, or a new session given the change as
context when that one is gone), **Undo** (revert its commits, or restore its snapshot; refused
when later work touches the same lines, saying which, as `ShadowHistory` does today),
**Mark understood**. An uncommitted change adds **Commit** with the account as the message.

Above the list, one line for the checkout: "4 changes not on origin/main · Push · Open Pull
Request".

The layout is the prototype's question. Three were built, on real data:

- **A, Ledger:** every change in time order, by day, a "seen up to here" line; a row opens its
  brief in place.
- **B, Reader:** a list beside a page; j and k move through changes.
- **C, Digest:** "since you last looked": a sentence of totals, the changes that deserve a look
  with the reason, the routine ones folded.

Chosen (2026-12-09): **A's list with C's opening sentence above it, and B's page taking the
canvas when a change opens** (one task owns the canvas; a permanent list beside the page is the
rail Side avoids). C's "worth your eyes" stays out until the flags earn trust (finding 5).

## What goes, and where

| Today | Becomes |
|---|---|
| Review queue by author, hunk approval, Commit Approved, viewed checkmarks | Removed (`ReviewQueue`, `ReviewQueueRail`, `ReviewViewedStore`, approvals). Seen and understood are per change. |
| Checkpoint timeline, range selection | Removed. A checkpoint is a commit; it shows inside its change. |
| Summary card: intent, verification line, sibling overlap | Removed. Evidence replaces verification; overlap becomes a flag on a change ("also touched by another session's change in progress"). |
| Promote (merge a track into its base), restack | Moves to Branches, where the checkout and its base are. |
| Publish (push, pull request) | The one line above the list. |
| Ask for Changes, comments on lines, `read_review` | Kept: Ask, and comments in Read. |
| `request_review` | Kept: marks the session's change in progress "asks for a look" and puts it first. |
| Plain-folder history, Mark Reviewed, Undo a Turn | The same ledger: Mark Reviewed is "seen"; Undo a Turn is Undo on a change. |
| `DiffDocumentView`, `Attribution`, `ShadowHistory`, `ReviewGit` | Unchanged foundations. |

## Phases

1. **The record.** `ChangeLedger`: a pure model built from hook events and git (requests,
   commands, the commit rule, snapshots), kept per checkout, tested without a window. Includes
   keeping the hook events it needs and snapshots in repositories. No UI.
   *Built 2026-12-09 (first slice):* `ChangeLedger.swift`: `LedgerEvent` (a request, a command
   and how it ended, an edit, a turn's end, from Claude Code's hooks), kept per checkout in
   `<git dir>/side/changes.jsonl` by `ChangeLedgerStore`, fed from `HookInbox`; `ChangeLedger.build`
   groups them into changes with the commit rule (the command's `duration_ms` gives its window;
   a failed command arrives as `PostToolUseFailure`, both checked against Claude Code 2.1.339),
   evidence and a literal verdict.
   *Built 2026-12-09 (second slice):* `ChangeSnapshots.swift`: the checkout's working tree as a
   commit in a repository of Side's own (`<git dir>/side/snapshots.git`, borrowing the real
   one's objects, so only uncommitted content is stored and the real repository gains no
   objects or refs), taken with each request and each turn's end (on this repository: 39 ms
   the first time, 25 ms after, 352 KB). A change in progress is measured between its first
   request's snapshot and its last turn's end (now, while a turn is under way); a turn that
   left the checkout as it found it isn't a change. `Footprint`: a change's files with lines
   added and removed, by top-level folder, from its commits or its snapshots
   (`ChangeLedgerStore.footprint`). Not yet: telling a change in progress apart from what
   another session or you changed in the same checkout meanwhile; snapshots in a plain folder
   (`ShadowHistory` has its own); Side's own Agent sessions and other agents as sources; the
   account (whether `Stop` carries the last reply is unchecked); trimming an old ledger or
   its snapshots.
2. **The stage.** The list and the page on the record; Read on `DiffDocumentView`. The old stage
   stays reachable behind a default until phase 4.
   *Built 2026-12-15 (first slice):* `ChangesLedgerViewController`, shown in the review stage's
   place while `changes.ledger` is set (`defaults write com.shahi.side changes.ledger -bool YES`;
   off by default until Promote and Publish have moved, phase 3): the sentence ("Since you last
   looked: 3 changes from 2 sessions. 2 were tested after their last edit; 1 ran nothing."),
   the changes by day (time, title, the evidence in words, lines), "Seen up to here" between
   what's new and what was listed when the stage was last left (`ChangesSeen`); a change opens
   as a page (asked, what it says it did, evidence, footprint by folder) with Brief and Diff, the
   diff in `DiffDocumentView`; Esc goes back. The words are `ChangeWords`, pure. Commits from
   before the record's first event are history and aren't listed. Checked on screen:
   `scripts/uitest/check-changes-ledger.sh`. Not yet: comments on the diff's lines, flagged
   files first and mechanical changes folded in Read, keyboard movement through the list, the
   push and pull request line, the account as Markdown.
3. **Acting on a change.** Ask, Undo with its refusal, Mark understood, Commit for work in
   progress, the push and pull request line. Promote moves to Branches.
   *Built 2026-12-19 (first slice):* on a change's page, **Ask…** (to its session's terminal
   tab in Side, else copied and kept for `read_review`), **Undo…** (`ChangeActions.undo`: a
   committed change's commits reverted by new commits, newest first; a change in progress taken
   out of the files between its snapshots; refused whole, saying why, when later work changed
   the same lines, when files it would rewrite hold uncommitted work, or while its agent is
   still working), **Commit…** for a change in progress (`ChangeActions.commit`: only the files
   that differ between its snapshots, as they are now; recorded in the ledger as its session's,
   so it becomes that change committed and no stray commit is listed) and **Mark Understood**
   (kept per checkout, a tick on its row). The ledger gains two events of Side's own, `commit`
   and `undone`.
   *Built 2026-12-19 (second slice):* the push line, under the sentence: what the branch has
   that its remote doesn't, as changes, how they were checked, and how many of the untested
   you never opened ("4 changes aren't on origin yet. 1 was tested after its last edit; 1 ran
   nothing. You haven't opened 1 that wasn't tested."), with **Push…**. Its sheet names those
   changes and puts **Look First** ahead of **Push Anyway**: the checkpoint sits at the step
   Side can't take back, and it informs, it doesn't forbid (ADR 0004). `ChangeActions.pushState`
   reads the remote-tracking refs (no network); the push is `Publishing.push`, never forced;
   a remote that's ahead is said, with no button. Opening a change's page is remembered per
   checkout (`ChangesSeen.opened`). A change opened while in progress counts as unopened once
   committed: what was looked at wasn't the finished thing. A commit no session made is counted
   but never called unchecked, since it may be your own.
   *Built 2026-12-19 (third slice):* landing a branch is Branches' (`TrackLanding.swift`,
   moved whole out of the review stage: Promote with its warnings, push, open or view a pull
   request, check the remote). A branch's menu there has **Promote to main…** and **Push or
   Open Pull Request…**; the old stage calls the same code until it goes. The new stage is the
   review stage in a git repository; a plain folder kept the old one until the record covered
   it (phase 4's first step). Not yet: asking a new session about a change whose session is gone; Promote's
   sheet still speaks of checkpoints' verification, not the record's evidence.
4. **Removal.** The queue, approvals, the timeline, the summary card, their tests and UI checks.
   First the record has to cover a plain folder, since that is all the old stage is still
   shown for.
   *Built 2026-12-19 (plain folders):* a folder with no repository is recorded too. The stage
   starts Side's history of it (`ShadowHistory.ensure`, outside the folder) or says why it
   can't; `ChangeSnapshots` takes its snapshots there (`ShadowHistory.ledgerSnapshot`, a ref and
   an index of their own); its ledger sits beside that history. With no commit to end at, a
   change there is a session's whole work in the folder (`Change.plain`): not called in
   progress, never committed, read and undone like any other. This is coarser than the old
   stage's undo of one turn. The new stage is now the review stage everywhere.
   *Built 2026-12-19 (the removal):* the old stage is gone: `ReviewWorkspaceViewController`,
   `ReviewQueue` (with approvals and `ReviewGit`), `ReviewQueueRail`, `ReviewFileRail` (with
   the viewed marks), `ReviewTimeline`, the diff view's hunk approvals, `ShadowHistory`'s turns,
   their tests and `check-review-queue.sh`, and the `changes.ledger` default. What other code
   used moved: a checkpoint's meta line to `CheckpointSheet`, the staleness caveat to
   `TrackLanding`, a session's terminal tab to `SessionTabs`, `fileList` and `lineComment` to
   `ChangeWords`. Kept and rewired to the new stage: Instruct… on the diff's lines, with a
   comment going to the opened change's agent (the "comments on the diff's lines" phase 2 left
   open), and the activity list's Review, which opens that session's newest change.
   `request_review`'s description no longer promises approval hunk by hunk. Not carried over:
   a review request's summary on the change's page, and Mark Reviewed for a plain folder.
5. **Trust without reading everything** (revised 2026-12-19). People working through agents
   rarely read diffs, and shouldn't have to read all of them; the answer isn't to accept
   blindly either. The unit of trust stops being "I read the diff" and becomes "I know what
   I'm trusting and why", and Side stops you where a step can't be taken back (the push line,
   phase 3), not at every change. In build order:
   1. **Claims against what happened.** The ledger knows what ran. An account that says tests
      pass when none ran after the last edit is said to. The same kind of mechanical signal:
      tests deleted, skipped or loosened in the change that touches what they cover; a new
      dependency; files outside what was asked. These feed the push line and the row.
   2. **The hunks worth reading.** A page says which few hunks carry the change and folds the
      mechanical rest (renames, formatting, generated files); Diff opens there.
   3. **Behaviour, not text.** Which tests are new or changed, before-and-after screenshots
      from a UI check, what changed in the public interface.
   4. **Decisions made on your behalf.** What the agent chose between, surfaced from its own
      words, since those are what a person would veto.
   *Built 2026-12-19 (item 1):* `ChangeSignals.swift`, three signals, each a statement of
   fact: its account says tests pass and the record shows no passing test run after its last
   edit; it removes more tests than it adds, deletes a test file whose tests couldn't be
   counted, or switches tests off where they're declared; it adds a dependency to a manifest
   (Package.swift by URL, package.json, requirements.txt, Cargo.toml, go.mod, Gemfile,
   Podfile; a version moving isn't one). On a row after the evidence ("Nothing was run · says
   tests pass · removes tests"), on the page under "Worth a look", and at the push, where a
   flagged change you haven't opened is named even when it was tested. Read with the
   footprint and kept for a committed change; a diff past 20,000 lines isn't read.
   Calibrated on this repository (`testSignalsOverARealRecord`, 366 commits since October):
   first 16 flagged, of which 9 were `XCTSkip` guards on optional tests and 2 were local path
   packages, true and not worth a look, so both rules were narrowed; then 5 of 366, all true
   (three features removed with their tests, SwiftTerm added twice). Not calibrated: the
   claim signal, since this repository has no recorded sessions and no commit that says its
   tests pass. Left out as not nearly always right: files outside what was asked.
   *Built 2026-12-19 (item 2):* `ChangeReading` (in `ChangeSignals.swift`). A change's Diff
   opens on the files worth reading; what is mechanical comes after them, folded: a file
   renamed and not edited, a lockfile, a generated file (by its name, or because it says so
   of itself), a file whose only changes are whitespace, a binary. Its page says so above the
   footprint ("3 of 12 files are worth reading. The other 9 are mechanical: 4 renamed, 3
   lockfiles, 2 whitespace only."). Nothing is folded when nothing else is left to read. By
   file, not by hunk: the diff view folds files. On this repository: 70 of 367 changes have
   something set aside, 114 of their 972 files, nearly all of it `project.pbxproj` and
   images. The same run found a false alarm in item 1 (skip markers quoted in a test's string
   literals read as skips), so tests and skips are now read only at the start of a line.
   *Built 2026-12-19 (item 4, and what of item 3 a diff can say):* `Stop` carries the agent's
   last reply (`last_assistant_message`, checked against Claude Code 2.1.353), so a change
   keeps what its agent said at the end of each turn (`Change.replies`). Its page quotes, under
   "What it chose or left undone", the sentences in which the agent says it chose between
   things, assumed something, or left something undone or unchecked (`ChangeSignals.notes`:
   from every turn and its commit, in its own words, the last six). On 40 real replies from
   this project's sessions: 54 of 756 sentences quoted, the caveats a long reply buries ("I
   haven't checked the flash in dark mode."). Of item 3, the tests a change adds are named in
   its evidence ("New tests"). Not built, because nothing reports them: before-and-after
   screenshots, and what changed in the public interface. Promote's sheet now also says what
   the record has of the branch's changes (`TrackLanding.recordNote`).
   One rule over all four: a signal ships only when it is nearly always right. The prototype's
   first flags marked 6 of 14 changes, and a list like that is ignored.
   Dropped (2026-12-20): a count of what's new "since you last looked" in the activity pill.
   The pill lists what needs you, and a finished session's Review there already opens its
   change; a standing count would keep the pill lit whenever agents work, which is most of
   the time, and a pill that is always lit says nothing. The sentence above the list in
   Changes is where that count lives.
6. **Later:** explain it back (you explain a risky change, the agent corrects you); a second
   agent's reading of a risky change, labelled as an opinion; a summary by your own agent on
   demand.
   *Built 2026-12-19:* all three, under the page's **Ask…**, which is now a menu. Decided
   with them: each runs as an agent session of the person's own, in a Terminal tab they can
   see; nothing calls a model out of sight or on another account. **Explain It Back…** sends
   your account of the change to its own agent, to correct what's wrong and say what's
   missing (`ChangeWords.explanation`; delivered as a question is). **Get a Second Reading…**
   starts a new session of an installed agent in the checkout
   (`TerminalSessionManager.startAgentSession`), by default a different agent from the one
   that wrote the change, to review it or to summarize it (`ChangeWords.secondReading`): told
   to change nothing, given the change, where to read it and what was asked for, and not
   given its author's account, which a second reader tends to agree with. Its sheet says its
   usage is yours and that what it says is an opinion. A commit no session made can have a
   second reading too. Not built: bringing the second reader's answer back onto the change's
   page (it stays in its tab), and tying Mark Understood to having explained.

## Risks

- **False comfort.** "Tested" on a change whose tests don't cover it reads as safe. The wording
  stays literal, the commands are one click away, and no green tick stands alone.
- **The commit rule.** Two sessions committing in the same second, an amend, a rebase or a
  squash break "made while its command ran". A commit that matches no command, or two, is shown
  as not attributed rather than guessed. Rewritten history needs its own handling (the reflog).
- **Sessions without hooks** give changes with no requests or evidence. The ledger says so
  ("by commit only") and offers the hooks.
- **Snapshots in large repositories** cost time and disk at every turn; `ShadowHistory`'s limits
  apply, and it should be measured on a large project before it ships.
- **Unstable sources.** Hook fields change between Claude Code versions; each field read has a
  fallback and a test with a recorded event. Codex and ACP agents need their own mapping.
- **Size.** The stage, its tests (`ReviewQueueTests`, `ReviewLayoutTests`, `ReviewBudgetTests`,
  `check-review-queue.sh`) and the callers of Promote are all touched; phases 2 and 4 are kept
  apart so the old stage works until the new one does.

## Decisions (2026-12-09)

1. **Rebuild as the record of work**, not delete the stage and leave diffs to Agent and Editor.
2. **No approval gate.** "Approve, then Commit Approved" goes; Commit is an action on a change
   in progress. Rewrites constitution article 5 (ADR 0004).
3. **Explain it back comes later** (phase 6).
4. **Layout:** the ledger with the digest's sentence above it; a change opens as a page.
5. **Promote moves to Branches.**
6. **Several commits made before the next request are one change**, related or not.
