# Side — Landing Page (v3)

Status: reference — marketing copy and page spec for buildside.dev. Rewritten 2026-12-20 for
Side 0.9.1, replacing v2 (2026-10-01), which described the pre-release, track-centred product.
Every claim must be true of the build that ships (see *Claims ledger*).

Companion to `SIDE_PRODUCT_CONSTITUTION.md` (what Side is), `SIDE_RFC_SESSIONS.md` (the sessions
model the page is built around), `SIDE_RFC_CHANGES_LEDGER.md` (Changes), `SIDE_DESIGN.md` and
`SIDE_DESIGN_DIRECTION_03.md` (how it looks) and `SIDE_DISTRIBUTION.md` (releases).

---

## What changed since v2

v2 was written for a product that hadn't shipped, and built around the **track**: a branch, its
folder and one agent conversation. Between 0.1.0 (2026-10-22) and 0.9.1 (2026-12-20) the product
moved, and nearly every section of v2 went stale:

| v2 said | Side 0.9.1 |
|---|---|
| Pre-release; join the waitlist | Released. Signed, notarized DMGs at `gazishahi/side-releases`; Sparkle updates |
| Side is private; Heron and Alloy are open | Side itself is open source, Apache-2.0, at `gazishahi/side` (2026-11-15). Heron is retired and archived |
| Heron, the built-in agent, with Anthropic, OpenAI, Gemini, Ollama, LM Studio | Retired in 0.5.0 (`SIDE_RFC_HERON_RETIREMENT.md`). Side runs outside agents only, on the user's own account |
| Work in tracks; every track has its own worktree and agent | The unit is the **session**: Side sees every agent in the project, however it was started (0.6.0). Every branch is listed in Branches, with nothing to adopt |
| Make, Think, Review, Run, Tracks | Editor, Agent, Changes, Terminal, Branches (renamed 2026-11-04) |
| Agents propose, you promote; checkpoints to approve | Agents commit their own work; Changes is the record of it (0.9.1, `adr/0004-changes-records-work.md`) |
| Push and PR from Review | Promote, push and pull request are on a branch's menu in Branches |

**Goal:** a developer who runs several coding agents understands in one screen that Side is
where they see all of them, know which one needs them, and know what each one changed. Then
they download it.

**One state.** The page no longer switches between pre-release and launch. The waitlist form
becomes the secondary *update list* (see §11).

**Words.** Use the app's own: **session** (one agent or program at work), **change** (what a
session did, as Changes records it), **branch**, and the five stage names. Don't say "track" on
the page: the app's UI no longer does. Never "workspace" or "context".

---

## Meta

- **Title:** `Side — every coding agent in your project, in one Mac app`
- **Description:** `Side is a native, open-source Mac IDE for working with coding agents. It sees
  every agent session in your project, tells you which one needs you, and records what each one
  changed, what it ran to check it, and what it touched. Works with Claude Code, Codex and
  others on your own account.`
- **OG image:** 1200×630, light `canvas` background, wordmark and headline on the left, and on the
  right a crop of the demo window's Changes scene (a change's page), rendered from the same
  components at build time (light, glass in its CSS fallback).
- **Favicon:** the Side mark (`design/side-logo/`).

---

## Nav

```
[mark] Side      Sessions   Changes   Agents   Native   Open source      GitHub   [ Download ]
```

- Links are in-page anchors only, plus **GitHub** (`gazishahi/side`, the source).
- **Download** fetches the latest DMG from `gazishahi/side-releases`.
- Under 720px: mark + Download only; the anchors drop out, with no hamburger menu.
- Sticky, `canvas` with a blur behind it once scrolled; no bottom border (tone over lines).

---

## 1. Hero

**Status pill** (small, mono, `overlay` fill): `0.9 · macOS 15+ · Open source`

**Headline:**
> Every agent in your project. One Mac app.

**Subheadline:**
> Side sees every coding agent working in your project, however you started it. It tells you
> which one needs you, and records what each one changed, so you can read it, undo it or push it.

**CTA:** **Download for macOS**, and beside it a quieter `View on GitHub`. Microcopy:
`Free and open source (Apache-2.0). macOS 15 or later. Updates install from inside the app.`

**Demo window:** under the copy, at full content width: a live, light-mode Side window built in
the DOM, with frosted glass on its floating chrome. The tour opens on the session switcher
(three sessions, one waiting: `Needs permission: Run swift test?`), answers it in Agent, then
opens the finished change in Changes. `LANDING_PAGE_DEMO.md` specifies every pixel, and **still
specifies the v2 tour**: rewrite it against the 0.9.1 app before building (see *Build notes*).

**Agents line** (under the microcopy):

`Works with the agents you already use: [mark] Claude Code [mark] Codex [mark] Gemini CLI [mark] Pi [mark] OpenCode [mark] Antigravity`

- **Marks only, no names, in their own colours**, 20px, the same at rest and on hover (owner,
  2026-10-02). Each mark has its name as its accessible name and tooltip. The names are written
  out in §5.
- The whole list links to `#agents`, where what works with which agent is said.

Above the fold: pill, headline, subhead, CTA, the agents line, and the top of the window.
Nothing else.

The window lives **in the hero only**. It does not dock, stick or follow the reader (owner,
2026-10-01). Below the hero, each feature gets its own **slice**.

### Feature slices

Every feature section below is one row: the copy on one side, and on the other a **slice** of the
real UI that shows that feature, built from the same components as the hero window.

- **Slices are crops, not windows.** Each is the part of the window the feature lives in. A slice
  may cut through the window. It never adds UI the app doesn't have.
- **Alternate sides.** Copy left and slice right, then flipped. Below 1000px each row stacks, copy
  first.
- **Each slice has one small animation**, played when it is half in view and replayed when the
  reader comes back. Reduced motion shows its last frame.
- **Slices are interactive** wherever the app would be: rows hover, menus open, the stage capsule
  switches stages.

| Section | Side | Slice | What it does |
|---|---|---|---|
| §2 Every session | slice right | the session switcher over a window | rows arrive by state, the waiting one first; its line reads `Needs permission: Run swift test?` |
| §3 Changes | slice left | Changes: the digest sentence and the list, then a change's page | the digest counts up; a row opens as its page, *Worth a look* last |
| §4 Branches | slice right | Branches with a stacked branch and its PR | the stacked row slides in under its parent, with its PR state |
| §5 Agent | slice left | Agent at full width, with both margins | a question card arrives and is answered with its number key |
| §6 Terminal | slice right | Terminal tabs, one an agent's | the agent's tab shimmers, then says it's waiting |
| §7 Native | slice left | Editor with completion | types `query.tr`, completion narrows to `trim`, its docs show, it's accepted |
| §8 Make it yours | slice right | Editor with tabs and the bar | follows the controls beside it |

All six slices after §2 are new or changed; none of v2's slices carries over unchanged.

---

## 2. Every session, in one place  `#sessions`

**Section title:** `See every agent. Answer the one that needs you.`

> Side finds the agents working in your project: in its own terminals, in other terminals through
> Claude Code's hooks, and from each agent's own session list. ⌃⌘S lists them all, across your
> projects, the ones waiting on you first.

Three points (mono label + one line):
- `In its own words`: the activity pill says what a session is waiting for, the way it says it.
- `Started anywhere`: Side never needs to start an agent itself.
- `Survives restarts`: terminals run under Side's session keeper, so they outlive Side quitting
  or updating.

---

## 3. Changes: the record of work  `#changes`

Keep the old `#review` id as an alias on this section, so links to the v2 page still land.

**Section title:** `Know what every agent did, without reading every diff.`

> Agents commit their own work. Changes lists every change made in the project, newest first,
> under one sentence: what's new since you last looked, and how much of it was checked.
>
> A change opens as a page: what was asked, what the agent says it did, what it ran to check it,
> and what it touched.

Three points:
- `Worth a look`: said as fact. A change claims its tests pass and none ran after its last edit;
  it removes tests or switches them off; it adds a dependency.
- `Files worth reading first`: lockfiles, renames, generated files and whitespace come last,
  folded.
- `Before you push`: Side says what a push would publish, and which of it nobody tested or
  opened.

Under the slice: `Undo, commit, ask its agent, or get a second reading from another one.`

Changes records Claude Code's requests, runs and commits once its hooks are on; commits from any
agent or person are listed too. Say that in the copy's small print, not just here.

---

## 4. Branches  `#branches`

Keep `#tracks` as an alias id.

**Section title:** `Every branch, with its agents and its pull request.`

> Branches lists every local branch, with nothing to set up. Under each, what's running on it and
> its pull request: open, draft or merged.
>
> **Stack** dependent work: schema, then API, then UI. Promote each to its base, one at a time,
> from the branch's menu, and push or open a pull request from the same place.

Three points:
- `Its own folder when it needs one`: picking a branch checks it out when that's safe, and opens
  it in a folder of its own when it isn't, saying why.
- `Pull requests`: with `gh`, `glab`, or no tool at all for a public repository.
- `Git underneath`: ordinary branches, commits and pull requests.

### 4a. Every branch has a way back to main  `#paths`

The diagram band from v2 (`PathsDiagram.tsx`; owner, 2026-10-02) stays, with its rules: two
branches, four steps, one accent colour, child-first promotion. Its words change:

| Step | Caption |
|---|---|
| 01 | **Start a branch.** It can get its own folder, so nothing else is touched. |
| 02 | **Agents commit.** Side records each change: what was asked, what ran, what it touched. |
| 03 | **Stack dependent work.** A branch can build on another branch. |
| 04 | **Promote, one layer at a time.** The stacked branch lands in its parent first, then the parent lands on main. |

On-drawing labels: "checkpoint" becomes "change"; "stacked on the search track" becomes
"stacked on the search branch".

---

## 5. Use the agent you already pay for  `#agents`

**Section title:** `Your agent, a better window.`

> Side runs coding agents on your own subscription or API key, through their own CLIs. Open a
> session in Agent to see it drawn: plans, diagrams, tables and diff cards, with its questions
> answered in place.

Chips, each with its mark: `Claude Code` · `Codex` · `Gemini CLI` · `Pi` · `OpenCode` ·
`Antigravity`. Marks come from `@lobehub/icons` (MIT), inlined in `src/brandMarks.ts`; check
each against its owner's brand guidelines, and that lobehub's `pi` mark is the Pi coding agent's.

Under the chips: `Claude Code gets the most: its hooks, its own / commands, /context and /usage,
and its terminal chats opened in Agent with their history.`

A list beside the slice:
- `Ask in place`: a question is a card; answer with a click or its number key.
- `Queue and steer`: messages wait their turn; ⌘Return steers the turn that's running.
- `Margins`: an outline of the conversation on the left; status, plan, subagents and context use
  on the right.
- `Side's tools`: every agent gets Side's MCP server: the project's other branches, the editor's
  diagnostics, the debugger's state.

Don't add an agent Side doesn't support, and don't imply Side has an agent of its own.

---

## 6. Terminals that outlive the app  `#terminal`

**Section title:** `Quit Side. Your terminals keep running.`

> Terminal's tabs run under Side's session keeper, so they survive Side quitting, crashing or
> updating, and come back with their screen. Each tab says what's running in it.

Three points:
- `Ghostty inside`: Ghostty's terminal emulator (libghostty-vt), drawn by Alloy, with ligatures
  and Find over the scrollback.
- `Remote`: a tab on another machine over SSH runs Side's keeper there too, and reconnects to the
  screen as it was.
- `Agent-aware`: a tab running an agent shows its mark and says when it's waiting.

---

## 7. Actually native  `#native`

**Section title:** `A Mac app, not a web page in a window.`

A list beside the slice (icon, mono label, one line):

| Label | Line |
|---|---|
| `Alloy` | Side's own text engine, drawn with Metal. |
| `Language servers` | Completion, hover, signature help, references, rename, quick fixes and formatting. |
| `Debugger` | Breakpoints, stepping and variables over DAP. Reads launch.json. |
| `Who wrote each line` | The change bar names the session that changed a hunk, and what it was asked. |
| `Keyboard first` | Every stage, palette and list, with the keymap you already use. |

Any number on this page comes from a measurement in `SIDE_RFC_ALLOY.md` or
`SIDE_TERMINAL_BENCHMARKS_2026-11-03.md`, re-measured on the release build. Never round up or
invent one.

---

## 8. Make it yours  `#themes`

**Section title:** `Your colours, in every stage.`

> Light or dark, or follow the system. Pick an accent and an editor theme for each appearance, or
> import one from VS Code. The interface can take the theme's colours, and the window can show the
> desktop through it.

**Controls** (page UI, beside a slice of the Editor), as in v2:

1. **Appearance:** **Light | Dark**. It flips the slice's tokens, so the whole UI changes.
   Default: Light.
2. **Editor theme** for that appearance only, as Settings lists them:
   - Light: `Side`, `GitHub Light`
   - Dark: `Side`, `GitHub Dark`, `One Dark`

   Each appearance remembers its own pick. The selected chip is raised, not ringed.

No import control (the copy says it). The choice persists for the visit (`sessionStorage`, in
try/catch). **The page itself doesn't re-theme**; only the slice does.

---

## 9. Open source  `#open-source`

**Section title:** `Open source, all of it.`

> Side is Apache-2.0. Read how it works, build it yourself, or send a fix. Its text engine,
> **Alloy**, is published on its own for your apps too.

Cards: name, one line, link, license chip.
- **Side** — `The app: stages, sessions, Changes, terminals.` — `github.com/gazishahi/side`
- **Alloy** — `A GPU-accelerated text editing engine for macOS, in Swift.` — `github.com/gazishahi/alloy`

A line under them: `Terminal benchmarks are reproducible from gazishahi/side-terminal-bench.`
Heron's card is gone: it's retired and its repository is archived.

---

## 10. Status  `#status`

**Title:** `What 0.9 is.`

> Side runs on macOS 15 or later. It's before 1.0 and moving quickly: formats and behaviour may
> still change, and Side migrates your data forward when they do. Updates install from inside the
> app.

The version in the title and the hero pill come from the latest release, not hand-typed copy
(*Build notes*).

**Not in Side** (short list, from the constitution's non-goals):
- Multi-user collaboration
- Full remote development (remote terminals are in)
- An extension marketplace
- Windows or Linux

(Don't say who builds it or how many people. Owner, 2026-10-01.)

---

## 11. Closing CTA

**Header:** `Try Side.` **Download for macOS**, and `View on GitHub`.

Under it, the **update list** (the Netlify form named `waitlist`, kept so existing sign-ups stay
in one place): an email field and **Get release notes**. Microcopy: `One email per release. No
spam.`

**Success state:** `You're on the list. You'll get the notes for each release.`
**Error state:** `Something went wrong. Please try again.`

Phones get a line under the CTA: `On your phone? Side is a Mac app; leave your email and we'll
send the link.`

---

## Footer

```
[mark] Side © 2026            Privacy   License   GitHub
```

- **Privacy** links to `/privacy/`.
- **License** links to `LICENSE` in `gazishahi/side` (Apache-2.0). The old Side License
  Agreement is gone.
- **GitHub** points at `gazishahi/side`.
- No social links unless they're real and maintained.
- The tagline `A little more focus.` stays (mono, right-aligned; the owner likes it).
- A trademark line under it: `Claude Code, Codex, Gemini CLI, Pi, OpenCode and Antigravity are
  trademarks of their respective owners. Side isn't affiliated with or endorsed by them.`

---

## Visual direction

Match the app: the page should feel like Side's own design language, not a marketing template.
`SIDE_DESIGN.md` and `SIDE_DESIGN_DIRECTION_03.md` are the sources.

- **Light first** (owner, 2026-10-01). Page surfaces use Side's light tokens: `canvas #F4F4F6`
  page, `raised #FFFFFF` cards, `overlay #E8E8EC` chips. Check these against `DS` before the
  rebuild; Direction 03 may have moved them. Only the §8 slice switches to dark.
- **Glass belongs to the product.** Frosted glass appears only on the floating chrome of the
  window and its slices. The site nav may use a plain blur, never the refracting glass.
- **No enclosing borders.** Hierarchy from tone, spacing and type weight.
- **Type:** DM Sans for copy, JetBrains Mono for labels, stage names, the status pill and code.
  Headline 56/64 desktop, 36/42 mobile; body 17/26.
- **Accent:** one, for the CTA and the followed branch in the diagram. No gradients, no glow, no
  AI-sparkle imagery.
- **Motion:** sections fade and rise 8px on first view, 0.25s ease-out, once. Respect
  `prefers-reduced-motion`. Nothing loops: the hero tour plays once, each slice once per visit
  to it.
- **Nothing sticks.** No sticky or docked product imagery anywhere.
- **Entrance (the hero only, once, about 1.3s, curve `cubic-bezier(.2,.85,.25,1)`):** nav, status
  pill, headline and subhead (rising 10–12px as a 4–6px blur clears), CTA, agents line, then the
  window at 0.45s. CSS only, on the prerendered HTML. The headline and subhead never start
  transparent: they're the LCP candidates, and fading them pushed LCP from 1.6s to 2.9s.
  Reduced motion: none of it.
- **Layout:** max content width 1120px; 16px side gutter on phones; no horizontal scroll at 375px.
- **No screenshots or video.** The hero window and the slices are the product imagery.

v2's §2 stage cycle (*One stage owns the screen*) is dropped: the stage idea is no longer what
sets Side apart, and the hero tour already moves between three stages.

---

## Privacy Policy  `/privacy/`

A prerendered page of its own (`privacy/index.html`, `src/PrivacyPage.tsx`), plain-language,
covering the site and the app. **Update it with this rewrite**: its list of what leaves the Mac
still names Heron's AI providers.

- **Operator:** Gazi Shahi. **Contact:** gshahirelay@gmail.com.
- **The site collects only email sign-ups** (Netlify Forms). Netlify's own logs and spam checks
  are named. There are no analytics or cookies, and fonts and images are first-party.
- **The app sends nothing to us:** no account, analytics, telemetry or crash reporting. What
  leaves the Mac, all set up or started by the user:
  - outside agents, through their own CLIs, on the user's account (and anything those agents do,
    such as Claude Code controlling Chrome when turned on);
  - pull request status, through `gh` or `glab`, or GitHub's and GitLab's public APIs for a public
    repository;
  - remote terminals over SSH, and Side's session keeper installed on that host;
  - Sparkle's update check against GitHub (Settings › General);
  - language server and debugger downloads;
  - git remotes.
- **Rights:** access, correction and deletion within 30 days; consent as the GDPR basis; no sale
  or sharing (CCPA); not meant for under-16s.
- **Changes:** the date moves, and the list is told before the app starts sending anything new.
- **Keep it true:** if the app gains crash reporting or the site gains an email service, update
  the policy before shipping it. Not legal advice.

---

## Copy voice

Direct, specific, a little opinionated: the constitution's voice. Say what Side does in concrete
nouns (session, change, branch, diff, commit). Avoid "AI-powered", "next-generation",
"supercharge", "10x", "seamless". Short sentences. No exclamation marks.

---

## Claims ledger

Each claim's source, and the condition for it to be on the page. Check this list before every
deploy; a claim whose condition fails comes off the page.

| Claim | Source | Ship when |
|---|---|---|
| Released; download; updates in the app | `gazishahi/side-releases`, `SIDE_DISTRIBUTION.md` *Updates* | now |
| Open source, Apache-2.0 | `LICENSE`, `SIDE_DISTRIBUTION.md` (2026-11-15) | now |
| macOS 15+ | `MACOSX_DEPLOYMENT_TARGET = 15.0` | now |
| Five stages: Editor, Agent, Changes, Terminal, Branches | Constitution, stage table (`DocStatusTests`) | now |
| Session switcher (⌃⌘S); sessions outside Side; waiting reason in its own words | release notes 0.6.0, 0.7.0 | now |
| Terminals outlive Side | release notes 0.6.0 (Side Session Keeper) | now |
| Changes as the record of work; worth a look; files worth reading; push summary | release notes 0.9.1, `SIDE_RFC_CHANGES_LEDGER.md` | now; say the record of requests and runs needs Claude Code's hooks |
| Undo, Commit, Ask, explain back, second reading | release notes 0.9.1 | now |
| Branches: every branch, its sessions, its PR; stacked; promote, push, PR | release notes 0.6.0, 0.9.1 | now |
| Agent: questions in place, queue and steer, margins, subagents | release notes 0.9.0, 0.9.1 | now |
| Works with Claude Code, Codex, Gemini CLI, Pi, OpenCode, Antigravity | `SideAgents` (ACP), `AgentStarts.swift` | Claude Code now; the others after each is checked live on the release build, else tagged `experimental` |
| Side's MCP tools for agents | Constitution, *SideAgents* | now |
| libghostty-vt terminal, drawn by Alloy | release notes 0.8.0, `SIDE_RFC_TERMINAL_ENGINE.md` | now |
| Remote terminals with the keeper on the host | release notes 0.9.0 | now; say Linux hosts |
| Alloy on Metal; any speed number | `SIDE_RFC_ALLOY.md`, terminal benchmarks | re-measured on the release build |
| LSP features; DAP debugger | `SIDE_RFC_IDE_ESSENTIALS.md`, `SIDE_RFC_DEBUGGER.md` | now |
| Who wrote each line | release notes 0.7.0 | now; needs Claude Code's hooks |
| VS Code theme import; accent; translucency | `EditorThemes.swift`, release notes 0.6.0 | now |
| VoiceOver, text size, Increase Contrast | audit UX-6…UX-9 fixes | after a live VoiceOver pass on the 0.9 build |

---

## Build notes

- **Rewrite `LANDING_PAGE_DEMO.md` first.** It specifies v2's window and slices (Make, Think,
  Review, Run, Tracks; Heron in the AGENT menu; checkpoints). Rebuild it from the 0.9.1 app,
  not from memory or this document, before touching the site's components.
- Keep the stack (React + Vite on Netlify) and the Netlify form named `waitlist`; the static
  hidden form in `index.html` must stay so Netlify detects it.
- **The version comes from the release.** Read the latest tag of `gazishahi/side-releases` at
  build time for the hero pill, §10's title and the Download link, so the page doesn't go stale
  each release. Fall back to the last built value if the request fails.
- The page is prerendered (`scripts/build.mjs` renders the app to `dist/index.html`), so
  crawlers and link previews get the full text without running JavaScript.
- **The canonical host is `https://www.buildside.dev/`.** The apex 301s to www, so canonical,
  `og:url`, `og:image`, `twitter:image`, the sitemap and robots.txt all use www.
- **Head tags:** title and description; Open Graph and Twitter card tags; a `SoftwareApplication`
  JSON-LD block (name, URL, DeveloperApplication, macOS 15 or later, `offers` price 0, the
  download URL, license Apache-2.0); an apple-touch-icon; robots.txt and sitemap.xml.
- **Fonts are self-hosted:** DM Sans and JetBrains Mono as variable woff2, latin subset, in
  `public/fonts` with their OFL licences, `font-display: swap`, the headline face preloaded.
  Loading the page contacts no other company.
- **Lighthouse budgets** (v2's production build, 2026-10-02, to hold or beat): Performance
  99 mobile / 100 desktop; Accessibility, Best practices and SEO 100; FCP/LCP 1.6s, TBT 0ms,
  CLS under 0.01; JS about 70 KB gzipped, CSS about 15 KB.
- **Contrast inside the window:** small greys and accents reach 4.5:1 at the scaled size.
  Accessible names contain the visible text.
- **Phones get their own compositions** (owner, 2026-10-02: crops of desktop UI "felt cut off"):
  - **Hero:** the whole window, scaled to fit, uncropped. The tour plays, with no cursor and no
    tapping.
  - **Features:** a card of the feature's own component instead of a crop, at about 0.85–1×
    scale; content past the card's edge fades out.

    | Feature | Phone card |
    |---|---|
    | Sessions | the switcher's list |
    | Changes | the digest sentence and three rows |
    | Branches | the list, without the controls row |
    | Agent | a question card in the conversation |
    | Terminal | the tab strip and one tab's last lines |
    | Native | six lines and completion, without the docs pane |
    | Themes | the editor, with tabs and the capsule |

    Both layouts render; CSS shows one below 600px (`Media` in `App.tsx`).
  - The paths diagram uses its vertical form. Nothing scrolls sideways at 375–1440.
- **Anchor IDs** are stable: `#sessions`, `#changes`, `#branches`, `#paths`, `#agents`,
  `#terminal`, `#native`, `#themes`, `#open-source`, `#status`. v2's `#review` and `#tracks`
  stay as aliases, and `#stages` scrolls to `#sessions`, so links to the v2 page still
  land. (The app itself links to none of them: checked 2026-12-20.)
