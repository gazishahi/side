import AppKit
import SideAgents
import UniformTypeIdentifiers

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// Document view for the transcript. Flipped so blocks stack from the top down — an unflipped
/// scroll-view document view pins sparse content to the bottom, the same trap the Tracks ledger
/// hit.
private final class TranscriptContainerView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
}

/// The Think stage: a *projection* of an `AgentRunner` — it owns no conversation state of its
/// own anymore. The loop, the streaming accumulator, and the approval pause all live on the
/// runner (`Heron/AgentRunner.swift`), which is owned by `ProjectContext` and outlives this view
/// across stage switches, track switches, and even this window closing while another window
/// keeps the project open. This controller's only job is: render whichever runner it's currently
/// attached to, and forward Send/Stop/Apply/Reject back to it.
final class ThinkWorkspaceViewController: NSViewController, NSPopoverDelegate {
    /// Characters of code on a line of a reply's bubble (620 wide): a longer code block is a panel
    /// of its own that scrolls sideways.
    static var codeColumns: Int { TextBlockView.codeColumns(bubbleWidth: 620) }
    private let transcriptScroll = NSScrollView()
    private let transcriptContainer = TranscriptContainerView()
    private let transcriptStack = NSStackView()
    /// The transcript's blocks, a page of stack view at a time. One stack of every block made
    /// each change (a message sent, a block built) re-sort the constraints of all of them: a
    /// turn cost more the longer the conversation, 76 ms at turn 20 and 327 ms at turn 200. A
    /// change now re-lays its own page and the list of pages.
    private var transcriptPages: [NSStackView] = []
    private static let blocksPerPage = 40
    private let composer = ComposerView()
    private var composerBottom: NSLayoutConstraint!
    private let changesGroup = NSView()
    private let sessionGroup = NSView()
    private var undockedPillConstraints: [NSLayoutConstraint] = []
    private var editingChipLeading: NSLayoutConstraint!
    private var pillsDocked = false
    /// The band at the bottom of the window something else is drawn over; the composer sits
    /// above it. Zero when nothing is.
    private var bottomObstruction: CGFloat = 0
    /// The conversation's title, shown in the window's top row (Direction 02 §3.2).
    private let conversationTitle = NSTextField(labelWithString: "")
    /// The top row: the title.
    private let header = AgentHeaderView()
    /// What the agent is doing now, in the margin beside the column (SIDE_RFC_AGENT_MARGINS.md).
    private let nowView = AgentNowView()
    /// Where the conversation has been, in the margin before the column: its messages, their
    /// changes, its compactions.
    private let outlineView = AgentOutlineView()
    private var outlineBottom: NSLayoutConstraint!
    /// On a window too narrow for the margins: each folded to glyphs, opening in a popover.
    private let nowGlyphs = AgentMarginGlyphs(label: "Shows what the agent is doing")
    private let outlineGlyphs = AgentMarginGlyphs(label: "Shows the conversation's outline")
    private var glyphsShown = false
    private var marginPopover: NSPopover?
    private weak var popoverNow: AgentNowView?
    private weak var popoverOutline: AgentOutlineView?
    /// The checkpoints the outline names, read once each (they're never rewritten in a way it
    /// shows).
    private var outlineCheckpoints: [UUID: Checkpoint] = [:]
    /// One tick per message sent, beside the column (the jump bar).
    private let jumpRail = JumpRail()
    private var jumpRailScheduled = false
    private var jumpKeyMonitor: Any?
    /// The stage: the column centres in it, and it never narrows for anything beside the
    /// column (SIDE_RFC_AGENT_MARGINS.md).
    private let stageGuide = NSLayoutGuide()
    /// The conversation's column: the composer's width, and the margins' inner edge.
    private let column = NSLayoutGuide()
    private var nowBottom: NSLayoutConstraint!
    private var nowRefreshScheduled = false
    /// The fold of a finished turn's work, waiting to be played (`playFold`): where the blocks
    /// showed, and the step each group's line replaced.
    private var pendingFold: [FoldStart]?
    private var foldReplaced: [ObjectIdentifier: NSView] = [:]
    private var nowObservers: [NSObjectProtocol] = []
    /// The margin shows when there's room for it beside the column; the column doesn't move.
    private var marginsShown = false
    /// The composer holds text while focused — the window's chrome recedes then.
    var onComposerEngagedChanged: ((Bool) -> Void)?
    /// One glass pill above the composer's trailing end — "Claude Sonnet 5 · Build · 1%" —
    /// opening a popover with the real controls. One pill instead of five chips: the composer
    /// stays a thin iMessage capsule holding only input affordances, and everything that
    /// describes the *session* (model, effort, scope, autonomy, context) lives together in one
    /// place. A popover rather than menus: roomier, anchors and flips natively (no upward-menu
    /// arithmetic), and lets three-way choices be segmented controls, which is how macOS says
    /// "pick one of three."
    private let sessionPill = ChipButton(symbolName: nil, accessibilityLabel: "Model, mode, and context for this track")
    private let sessionPillGlass = DS.makeGlass(cornerRadius: 14)
    /// Changed-files pill, bottom-left above the composer — the session pill's opposite number.
    // No symbol: the coloured +/− counts already say what this is, and a glyph beside them
    // is one more thing competing for the glance.
    private let changesPill = ChipButton(symbolName: nil, accessibilityLabel: "Files changed in this conversation")
    private let changesPillGlass = DS.makeGlass(cornerRadius: 14)
    /// The pending queued message, shown above the composer while a turn is running.
    /// Messages typed while the agent works, above the composer (step 5).
    private let queueStrip = MessageQueueStrip()
    /// Shown while the transcript isn't following the latest (step 6): takes you back down.
    private let latestPill = ChipButton(symbolName: "arrow.down", accessibilityLabel: "Jump to the latest message")
    private let latestPillGlass = DS.makeGlass(cornerRadius: 14)
    /// How far above the composer "Jump to latest" sits: `m` above whatever is on the composer
    /// (`placeLatestPill`). Anchored to the queue strip's top, it floated a whole empty row and a
    /// queue's room above the composer when neither was there (the owner, 2026-12-06).
    private lazy var latestPillBottom = latestPill.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -DS.Spacing.m)
    /// The transcript keeps the latest in view: true until the user scrolls up, again once they're
    /// back at the bottom, and on sending.
    private var isFollowing = true
    /// The message just sent, held near the top with room below it for the reply (step 6).
    private var pinnedEntry: Int?
    private static let transcriptBottomInset = DS.Spacing.xl
    private let editingChip = ChipButton(symbolName: "pencil", accessibilityLabel: "Editing a sent message. Click to cancel")
    private let editingChipGlass = DS.makeGlass(cornerRadius: 14)
    /// A soft wash rising from the pill's bottom edge in the current scope's color.
    private let pillModeTint = GradientEdgeView(cornerRadius: 14)
    private var sessionPopover: NSPopover?
    /// The + button: outside the composer on its own glass circle, exactly as Messages places
    /// it. Attach-like actions plus the rare conversation-level ones.
    private let plusButton = ChipButton(symbolName: "plus", accessibilityLabel: "Add a file reference, or manage this conversation")
    private let plusGlass = DS.makeGlass(cornerRadius: 19)
    /// The explainer lives here now — visible only while there's nothing else to look at,
    /// instead of as a permanent first line of every conversation.
    /// One sentence and the one action that fixes it (§6): open a project, initialise git, start
    /// a track — Think works on a track — or, on a track with nothing said yet, just a line.
    /// The conversation's and the composer's widest: a reading column, centred.
    static let columnWidth: CGFloat = 860
    private let emptyState: DS.EmptyState = {
        let state = DS.EmptyState()
        state.symbol = ShellViewController.Stage.think.symbol
        return state
    }()
    /// Set by the shell, which performs empty-state actions.
    var onEmptyStateAction: ((EmptyStateAction) -> Void)?
    /// Opens a track in this window (a subtrack, from the strip).
    var onOpenTrack: ((String) -> Void)?
    /// Opens the Library window for this project (`/library`, the + popover).
    var onOpenLibrary: (() -> Void)?
    /// The Terminal tab running Claude Code session `id` on this track right now, by name; nil
    /// when none is (SIDE_RFC_SHARED_CLAUDE_SESSIONS.md).
    var terminalTabRunningAgentSession: ((String) -> String?)?
    /// Runs a command in a new Terminal tab on this track and shows it: Continue in Terminal.
    var onContinueInTerminal: ((String) -> Void)?
    /// The project's coordinator (multi-agent RFC): lists a coordinator track's subtracks.
    var coordinator: TrackCoordinator? { didSet { refreshSubtracks() } }
    /// A coordinator's subtracks, one chip each (status · intent · agent · state), floating just
    /// under the top row. Absent on any track that has none.
    private let subtracksGroup = NSView()
    private let subtracksGlass = DS.makeGlass(cornerRadius: 15)
    private let subtracksStack = NSStackView()
    private var subtracksIdentity = ""
    private var managerObserverToken: UUID?
    private var trackStoreObserverToken: UUID?
    /// The active provider can take a message. Read on attach and whenever the window becomes
    /// main again (Preferences closing is the usual reason it changed); not per keystroke — it's a
    /// Keychain read.
    private var mainWindowObserver: NSObjectProtocol?

    private var runnerManager: AgentRunnerManager?
    /// Which project's usage the header reports — set alongside `runnerManager`.
    private var projectPath: String?
    /// Where a track's model choice lives. Weak isn't needed — `TrackStore` outlives this view
    /// (it's owned by `ProjectContext`), and this is reassigned on every `configure`.
    private var trackStore: TrackStore?
    /// Backs `@`-mention completion. Rebuilt when the attached track's working directory
    /// changes — a track's worktree is its own directory, so the candidate list has to follow.
    private let fileIndex = ProjectFileIndex()
    private let plusMenu = MentionCompletionPopup()
    private var usageObserverToken: UUID?
    /// Set by `ShellViewController` — Think can't reach Make directly, and shouldn't.
    var onRevealFileRequested: ((URL) -> Void)?
    /// A mention with a line range (`@path#L12-L40`) opens at its first line.
    var onRevealFileAtLineRequested: ((URL, Int) -> Void)?
    /// Set by the shell: switches the window to the Review stage, where checkpoints hold the
    /// durable record of what changed.
    var onOpenReviewRequested: (() -> Void)?
    /// Set by the shell: to the Run stage, where the command's terminal is.
    var onOpenRunRequested: (() -> Void)?
    /// Set by the shell: presents a checkpoint's files and diff as a sheet over Think (§5.1).
    var onOpenCheckpointRequested: ((UUID) -> Void)?
    /// Branch-name key, "" for "no active track" — same convention as Make/Run.
    private var attachedTrackKey: String?
    private var runner: (any Harness)?
    /// Which engine this view is attached to (nil for Heron) — the shell compares it with the
    /// track's choice to know when to reattach.
    var attachedHarnessName: String? { runner?.harnessName }
    var isAttachedToRunner: Bool { runner != nil }
    var sendReplacementForTesting: String? { composer.sendReplacementForTesting }
    var suggestionsForTesting: String { plusMenu.isVisible ? plusMenu.rowsForTesting : composer.suggestionsForTesting }
    func composerTypeForTesting(_ text: String) { composer.typeForTesting(text) }
    var composerMicTintForTesting: NSColor? { composer.micTintForTesting }
    var composerMicDictationsForTesting: Int { composer.micDictationsForTesting }
    func composerMicClickForTesting() { composer.micClickForTesting() }
    /// The waiting question's card: what it shows, and picking or typing on it.
    var questionForTesting: String { waitingQuestion?.stateForTesting ?? (runner?.entries.reversed().lazy.compactMap { entry -> String? in if case .question(let q) = entry.kind { return "settled \(q.outcomeText ?? "")" } else { return nil } }.first ?? "none") }
    func questionPickForTesting(_ title: String) { waitingQuestion?.pickForTesting(title) }
    func questionHoverForTesting(_ target: String) { waitingQuestion?.hoverForTesting(target) }
    /// Edit on the `n`th message sent (from 1), as its Edit button does.
    func editMessageForTesting(_ n: Int) {
        guard let entries = runner?.entries else { return }
        let sent = entries.indices.filter { if case .userText = entries[$0].kind { return entries[$0].sourceTurnId != nil } else { return false } }
        guard sent.indices.contains(n - 1), let turnId = entries[sent[n - 1]].sourceTurnId,
              let row = entryViews[sent[n - 1]] as? BubbleRowView else { return }
        beginEditingMessage(turnId: turnId, row: row)
    }
    func questionTypeForTesting(_ text: String) { waitingQuestion?.typeForTesting(text) }
    func composerAttachForTesting(_ path: String) { NSImage(contentsOfFile: path).map(composer.addImageAttachment) }
    func menuKeyForTesting(_ key: String) {
        guard plusMenu.isVisible else { return composer.menuKeyForTesting(key) }
        switch key {
        case "up": plusMenu.moveSelection(by: -1)
        case "down": plusMenu.moveSelection(by: 1)
        case "return": plusMenu.acceptSelection()
        default: plusMenu.hide()
        }
    }
    func showPlusMenuForTesting() { showPlusMenu() }
    /// Every "Worked for…" group opened, and the tool lines they show, one a line.
    func expandWorkGroupsForTesting() {
        let started = CACurrentMediaTime()
        for block in blocks where block.isGroup {
            if let group = block.slot.content as? WorkGroupView, !group.isExpanded { group.toggle() }
        }
        // And the subagents in them, open to their steps and reports.
        func open(_ view: NSView) {
            if let card = view as? SubagentCardView, !card.isOpenForTesting { card.toggle() }
            view.subviews.forEach(open)
        }
        open(view)
        // How long opening took, laid out (the owner found a long turn's list slow to open).
        transcriptContainer.layoutSubtreeIfNeeded()
        FileHandle.standardError.write(Data("[groups-expand] \(Int((CACurrentMediaTime() - started) * 1000)) ms\n".utf8))
    }
    var toolLinesForTesting: String {
        var seen = Set<ObjectIdentifier>()
        return entryViews.compactMap { $0 as? ToolLineView }.filter { seen.insert(ObjectIdentifier($0)).inserted }
            .map { $0.accessibilityLabel() ?? "" }.joined(separator: "\n")
    }
    var sessionPillTitleForTesting: String { sessionPill.title.trimmingCharacters(in: .whitespaces) }
    private var observerToken: UUID?
    /// Parallel to `runner.entries` — the view currently rendering each entry, so a streamed
    /// delta or a proposal resolution can update one block in place instead of rebuilding the
    /// whole transcript on every token.
    /// Nil for an entry whose block is out of range (released) or a line inside a closed group.
    private var entryViews: [NSView?] = []
    /// The transcript as blocks (SIDE_RFC_FIND_REVIEW_TRACKS.md, E1): one per top-level view (a
    /// message, a card, a "Worked…" group of tool lines). Only blocks near the viewport hold
    /// views; the rest keep their measured height in a slot, so a conversation of any length
    /// costs about a screenful of views.
    private var blocks: [TranscriptBlock] = []
    private var realizationScheduled = false
    /// The open "Worked…" group collecting consecutive tool lines; closed by any non-tool
    /// entry or by the run finishing.
    private weak var currentWorkGroup: WorkGroupView?
    /// Reasoning and tool-output updates waiting for the next flush tick. They arrive far
    /// faster than a resize animation can play; applying each one restarted the animation every
    /// few milliseconds, which *is* the jitter — nothing ever finished moving.
    private var pendingOtherUpdates: Set<Int> = []
    private var scrollToBottomScheduled = false
    private var streamFlushScheduled = false
    /// Every entry that streamed since the last phase change — settled (rich blocks drawn)
    /// when streaming ends.
    private var activeStreamIndices: Set<Int> = []
    /// A streamed reply's text revealed at an even pace, per entry (SIDE_RFC_AGENT_STAGE_POLISH.md,
    /// step 2), on `revealLink`: one frame of the display, while any is behind or fading in.
    private var pacers: [Int: StreamPacer] = [:]
    /// How far each streaming reply has been looked through for a finished rich block (UTF-8).
    private var richScanned: [Int: Int] = [:]
    private var revealLink: CADisplayLink?
    private var lastRevealFrame: CFTimeInterval?
    /// The turn ended while text was still being revealed: settled once it's all shown.
    private var settleWhenRevealed = false

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Restyles itself on a text-size change (`textScaleChanged`): not the follower's.
        TextScaleFollower.exempt(view)
        view.wantsLayer = true
        ChromeBackground.install(in: view)

        sessionPill.onPress = { [weak self] in self?.showSessionPopover() }
        sessionPill.glassBackdrop = sessionPillGlass
        sessionPill.companionOverlay = pillModeTint
        sessionPill.translatesAutoresizingMaskIntoConstraints = false
        plusButton.setSymbol("plus", pointSize: 14)
        plusButton.onPress = { [weak self] in self?.showPlusMenu() }
        plusButton.glassBackdrop = plusGlass
        plusGlass.translatesAutoresizingMaskIntoConstraints = false


        transcriptStack.orientation = .vertical
        transcriptStack.alignment = .leading
        transcriptStack.spacing = DS.Spacing.s
        transcriptStack.edgeInsets = NSEdgeInsets(top: DS.Spacing.xl, left: DS.Spacing.xxl, bottom: Self.transcriptBottomInset, right: DS.Spacing.xxl)
        transcriptStack.translatesAutoresizingMaskIntoConstraints = false
        transcriptContainer.addSubview(transcriptStack)
        transcriptContainer.translatesAutoresizingMaskIntoConstraints = false
        // Layer-backed document view: lets the clip view translate a rasterized tree rather than
        // asking every visible subview to redraw as it moves.
        transcriptContainer.wantsLayer = true
        transcriptScroll.documentView = transcriptContainer
        transcriptScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(transcriptScrolled), name: NSView.boundsDidChangeNotification, object: transcriptScroll.contentView)
        // Anything that changes the transcript's height (a diff computed late, a reply settling, a
        // diagram drawn) keeps the end in view while following; each place that grows it needn't.
        transcriptContainer.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(transcriptResized), name: NSView.frameDidChangeNotification, object: transcriptContainer)
        // Scrolling the user does (a trackpad, the wheel, the scroller): only that stops following.
        for name in [NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(userScrolledTranscript), name: name, object: transcriptScroll)
        }
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.drawsBackground = false
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcriptScroll)

        composer.placeholder = "Ask about this project…"
        composer.mentionCandidates = { [weak self] partial in
            // A stale index rescans now, in the background; this keystroke answers from what it
            // had, the next from the rescan.
            self?.refreshFileIndex()
            return self?.fileIndex.matches(for: partial) ?? []
        }
        composer.slashCandidates = { [weak self] partial in
            guard let self else { return [] }
            // Side's own, then the agent's (Claude Code's built-ins, custom commands and skills,
            // then its MCP prompts), then the Library's saved prompts; on a shared name, Side's
            // wins, then the agent's.
            let harness = self.runner as? ACPHarness
            let agentName = harness?.agent.displayName ?? "Agent"
            var items = Self.sideSlashItems
            let agent = self.agentCommands.filter { !Self.builtInSlashNames.contains($0.name) }
            let isMCP: (AgentCommand) -> Bool = { $0.name.hasPrefix("mcp:") }
            items += agent.filter { !isMCP($0) }.map {
                SuggestionItem(value: $0.name, title: "/\($0.name)", detail: $0.description, symbol: "chevron.forward.square", group: agentName)
            }
            items += agent.filter(isMCP).map {
                SuggestionItem(value: $0.name, title: "/\($0.name)", detail: $0.description, symbol: "server.rack", group: "MCP")
            }
            // Until the session is open, the agent hasn't listed its commands: say so rather than
            // show Side's alone, as if they were all there are.
            if agent.isEmpty, let harness, harness.agentSessionId == nil {
                items.append(SuggestionItem(value: "", title: "Loading \(agentName)\u{2019}s commands\u{2026}", symbol: "ellipsis", group: agentName, isPlaceholder: true))
            }
            let agentNames = Set(agent.map(\.name))
            items += PromptLibrary.all(projectRoot: self.workingRootURL)
                .filter { !Self.builtInSlashNames.contains($0.name) && !agentNames.contains($0.name) }
                .map { SuggestionItem(value: $0.name, title: "/\($0.name)", detail: $0.title, symbol: "bookmark", group: "Library") }
            return partial.isEmpty ? items : SuggestionRanking.ranked(items, query: partial)
        }
        composer.slashHint = { [weak self] name in self?.agentCommands.first { $0.name == name }?.hint }
        composer.onSlashCommand = { [weak self] name in self?.performSlashCommand(name) }
        composer.onAction = { [weak self] in self?.composerActionTapped() }
        composer.onSteer = { [weak self] in self?.steerTapped() }
        composer.onSendReplacementTapped = { [weak self] in self?.continueAfterHeron() }
        composer.onEscape = { [weak self] in self?.escapePressed() ?? false }
        composer.onEngagedChanged = { [weak self] engaged in self?.onComposerEngagedChanged?(engaged) }
        // Newest first, deduplicated: pressing Up three times to get past the same message
        // repeated is friction, not history.
        composer.messageHistory = { [weak self] in
            guard let entries = self?.runner?.entries else { return [] }
            var seen: Set<String> = []
            var result: [String] = []
            for entry in entries.reversed() {
                guard case .userText(let text) = entry.kind else { continue }
                guard seen.insert(text).inserted else { continue }
                result.append(text)
            }
            return result
        }
        view.addSubview(composer)
        // Added after the scroll view on purpose: everything down here floats over the
        // transcript, and subview order is what keeps scrolled bubbles from painting across it.
        view.addSubview(plusGlass)
        view.addSubview(plusButton)
        // Each pill travels with its glass as one group, so the window's bar can take the pair
        // into its row (see `barAccessories`) without the pill leaving its backdrop behind.
        for group in [changesGroup, sessionGroup] {
            group.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(group)
        }
        sessionGroup.addSubview(sessionPillGlass)
        sessionGroup.addSubview(pillModeTint)
        sessionGroup.addSubview(sessionPill)
        subtracksGroup.translatesAutoresizingMaskIntoConstraints = false
        subtracksGroup.isHidden = true
        subtracksGlass.translatesAutoresizingMaskIntoConstraints = false
        subtracksStack.orientation = .horizontal
        subtracksStack.spacing = DS.Spacing.xs
        subtracksStack.edgeInsets = NSEdgeInsets(top: 0, left: DS.Spacing.m, bottom: 0, right: DS.Spacing.m)
        subtracksStack.translatesAutoresizingMaskIntoConstraints = false
        subtracksGroup.addSubview(subtracksGlass)
        subtracksGroup.addSubview(subtracksStack)
        subtracksGroup.setAccessibilityElement(true)
        subtracksGroup.setAccessibilityRole(.group)
        subtracksGroup.setAccessibilityLabel("Subtracks")
        view.addSubview(subtracksGroup)
        NSLayoutConstraint.activate([
            subtracksGroup.topAnchor.constraint(equalTo: view.topAnchor, constant: ChromeHost.rowHeight + DS.Spacing.s),
            subtracksGroup.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: DS.Spacing.xxl),
            subtracksGroup.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -DS.Spacing.xxl),
            subtracksGroup.heightAnchor.constraint(equalToConstant: 30),
            subtracksGlass.topAnchor.constraint(equalTo: subtracksGroup.topAnchor),
            subtracksGlass.bottomAnchor.constraint(equalTo: subtracksGroup.bottomAnchor),
            subtracksGlass.leadingAnchor.constraint(equalTo: subtracksGroup.leadingAnchor),
            subtracksGlass.trailingAnchor.constraint(equalTo: subtracksGroup.trailingAnchor),
            subtracksStack.topAnchor.constraint(equalTo: subtracksGroup.topAnchor),
            subtracksStack.bottomAnchor.constraint(equalTo: subtracksGroup.bottomAnchor),
            subtracksStack.leadingAnchor.constraint(equalTo: subtracksGroup.leadingAnchor),
            subtracksStack.trailingAnchor.constraint(equalTo: subtracksGroup.trailingAnchor),
        ])
        changesPill.glassBackdrop = changesPillGlass
        changesPill.onPress = { [weak self] in self?.showChangedFiles() }
        changesPill.toolTip = "What this conversation changed"
        changesPill.isHidden = true
        changesPillGlass.isHidden = true
        changesGroup.addSubview(changesPillGlass)
        changesGroup.addSubview(changesPill)
        changesGroup.isHidden = true
        queueStrip.isHidden = true
        queueStrip.onSendNow = { [weak self] id in self?.sendQueuedNow(id) }
        queueStrip.onEdit = { [weak self] id in self?.editQueued(id) }
        queueStrip.onRemove = { [weak self] id in
            self?.queue.take(id)
            self?.refreshQueue()
        }
        queueStrip.onResume = { [weak self] in self?.resumeQueue() }
        queueStrip.onOpenServer = { server in
            if let url = URL(string: "http://\(server.address)") { NSWorkspace.shared.open(url) }
        }
        queueStrip.onStopServer = { server in RunningServers.shared.stop(server) }
        view.addSubview(queueStrip)
        latestPill.glassBackdrop = latestPillGlass
        // The words without `setLabel`'s padding spaces: the leading one widened the gap after the
        // arrow past the capsule's own padding, and the label read as loose.
        latestPill.title = "Jump to latest"
        latestPill.contentTintColor = .secondaryLabelColor
        latestPill.onPress = { [weak self] in self?.jumpToLatest() }
        latestPill.isHidden = true
        latestPillGlass.isHidden = true
        view.addSubview(latestPillGlass)
        view.addSubview(latestPill)
        editingChip.glassBackdrop = editingChipGlass
        editingChip.onPress = { [weak self] in
            guard let self else { return }
            if self.editingTurnId == nil { return self.cancelReply() }
            self.composer.clear()
            self.endEditingMessage()
        }
        editingChip.isHidden = true
        editingChipGlass.isHidden = true
        view.addSubview(editingChipGlass)
        view.addSubview(editingChip)

        view.addSubview(emptyState)

        composerBottom = composer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -DS.Spacing.xl)
        // Where the pills sit when the window has no bar to take them: above the composer's
        // corners, as before.
        undockedPillConstraints = [
            sessionPill.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -DS.Spacing.xs),
            sessionPill.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -DS.Spacing.s),
            changesPill.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: DS.Spacing.xs),
            changesPill.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -DS.Spacing.s),
        ]
        editingChipLeading = editingChip.leadingAnchor.constraint(equalTo: changesPill.trailingAnchor, constant: DS.Spacing.xl + DS.Spacing.s * 2)
        NSLayoutConstraint.activate(undockedPillConstraints + [editingChipLeading])
        view.addLayoutGuide(column)
        view.addLayoutGuide(stageGuide)
        installJumpRail(beside: column)
        installNowMargin(beside: column)
        installOutlineMargin(beside: column)
        installMarginGlyphs(beside: column)
        NSLayoutConstraint.activate([
            stageGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stageGuide.topAnchor.constraint(equalTo: view.topAnchor),
            stageGuide.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stageGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyState.centerXAnchor.constraint(equalTo: stageGuide.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            // Full bleed to the window's bottom: the composer *floats over* the transcript on
            // glass, no separating line — the messages refract under it as they scroll, which is
            // the whole point of the material. The scroll view gets a bottom content inset in
            // viewDidLayout so the last message can still clear the composer.
            transcriptScroll.topAnchor.constraint(equalTo: view.topAnchor),
            transcriptScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcriptScroll.trailingAnchor.constraint(equalTo: stageGuide.trailingAnchor),
            transcriptScroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            // Width pinned to the clip view so wrapping labels lay out against a known width
            // instead of growing horizontally forever.
            transcriptContainer.widthAnchor.constraint(equalTo: transcriptScroll.contentView.widthAnchor),
            transcriptStack.topAnchor.constraint(equalTo: transcriptContainer.topAnchor),
            // A readable column, centred: on an ultrawide window the conversation and its composer
            // spanned the whole width (the visual audit, 2026-11-04).
            transcriptStack.centerXAnchor.constraint(equalTo: transcriptContainer.centerXAnchor),
            transcriptStack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.columnWidth),
            {
                let fill = transcriptStack.widthAnchor.constraint(equalTo: transcriptContainer.widthAnchor)
                // Under the window's stay-put priority (500): stronger, it sized the window itself
                // down to the column.
                fill.priority = NSLayoutConstraint.Priority(490)
                return fill
            }(),
            transcriptStack.bottomAnchor.constraint(equalTo: transcriptContainer.bottomAnchor),
            // The + sits beside the capsule, its glass circle bottom-aligned with it.
            column.centerXAnchor.constraint(equalTo: stageGuide.centerXAnchor),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: Self.columnWidth),
            {
                let fill = column.widthAnchor.constraint(equalTo: stageGuide.widthAnchor, constant: -DS.Spacing.xxl * 2)
                // Under the window's stay-put priority (500): stronger, it sized the window itself
                // down to the column.
                fill.priority = NSLayoutConstraint.Priority(490)
                return fill
            }(),
            plusGlass.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            plusGlass.bottomAnchor.constraint(equalTo: composer.bottomAnchor, constant: -3),
            plusGlass.widthAnchor.constraint(equalToConstant: 38),
            plusGlass.heightAnchor.constraint(equalToConstant: 38),
            plusButton.centerXAnchor.constraint(equalTo: plusGlass.centerXAnchor),
            plusButton.centerYAnchor.constraint(equalTo: plusGlass.centerYAnchor),
            composer.leadingAnchor.constraint(equalTo: plusGlass.trailingAnchor, constant: DS.Spacing.m),
            composer.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            composerBottom,
            // The session pill floats just above the composer's trailing corner.
            sessionGroup.topAnchor.constraint(equalTo: sessionPillGlass.topAnchor),
            sessionGroup.bottomAnchor.constraint(equalTo: sessionPillGlass.bottomAnchor),
            sessionGroup.leadingAnchor.constraint(equalTo: sessionPillGlass.leadingAnchor),
            sessionGroup.trailingAnchor.constraint(equalTo: sessionPillGlass.trailingAnchor),
            sessionPillGlass.topAnchor.constraint(equalTo: sessionPill.topAnchor, constant: -2),
            sessionPillGlass.bottomAnchor.constraint(equalTo: sessionPill.bottomAnchor, constant: 2),
            sessionPillGlass.leadingAnchor.constraint(equalTo: sessionPill.leadingAnchor, constant: -DS.Spacing.s),
            sessionPillGlass.trailingAnchor.constraint(equalTo: sessionPill.trailingAnchor, constant: DS.Spacing.s),
            pillModeTint.topAnchor.constraint(equalTo: sessionPillGlass.topAnchor),
            pillModeTint.bottomAnchor.constraint(equalTo: sessionPillGlass.bottomAnchor),
            pillModeTint.leadingAnchor.constraint(equalTo: sessionPillGlass.leadingAnchor),
            pillModeTint.trailingAnchor.constraint(equalTo: sessionPillGlass.trailingAnchor),
            // Mirror of the session pill, on the composer's leading corner.
            changesGroup.topAnchor.constraint(equalTo: changesPillGlass.topAnchor),
            changesGroup.bottomAnchor.constraint(equalTo: changesPillGlass.bottomAnchor),
            changesGroup.leadingAnchor.constraint(equalTo: changesPillGlass.leadingAnchor),
            changesGroup.trailingAnchor.constraint(equalTo: changesPillGlass.trailingAnchor),
            changesPillGlass.topAnchor.constraint(equalTo: changesPill.topAnchor, constant: -2),
            changesPillGlass.bottomAnchor.constraint(equalTo: changesPill.bottomAnchor, constant: 2),
            changesPillGlass.leadingAnchor.constraint(equalTo: changesPill.leadingAnchor, constant: -DS.Spacing.s),
            changesPillGlass.trailingAnchor.constraint(equalTo: changesPill.trailingAnchor, constant: DS.Spacing.s),
            // Above the pills, so it reads as "next" rather than as part of the session chrome.
            queueStrip.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
            queueStrip.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            queueStrip.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -(DS.Spacing.s + 30)),
            // Over the transcript's foot, centred above the composer and whatever sits on it.
            latestPill.centerXAnchor.constraint(equalTo: composer.centerXAnchor),
            latestPillBottom,
            latestPillGlass.topAnchor.constraint(equalTo: latestPill.topAnchor, constant: -2),
            latestPillGlass.bottomAnchor.constraint(equalTo: latestPill.bottomAnchor, constant: 2),
            latestPillGlass.leadingAnchor.constraint(equalTo: latestPill.leadingAnchor, constant: -DS.Spacing.s),
            // `xs` on the trailing side: the title brings its own margin there, so the word ends as
            // far from the capsule's edge as the arrow begins.
            latestPillGlass.trailingAnchor.constraint(equalTo: latestPill.trailingAnchor, constant: DS.Spacing.xs),
            // Beside the changes pill rather than on a row of its own: they're both one-line
            // status capsules on the same band above the composer, and stacking them pushed the
            // transcript up by a whole row for a state that lasts a few seconds.
            // `xl` plus both glass overhangs. Each capsule's glass backdrop extends `s` past its
            // button on every side, so a bare 12pt button-to-button gap put the two glass edges
            // exactly touching — the chips read as one smeared capsule.
            editingChip.trailingAnchor.constraint(lessThanOrEqualTo: composer.trailingAnchor, constant: -DS.Spacing.xs),
            editingChip.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -(DS.Spacing.s + 2)),
            editingChipGlass.topAnchor.constraint(equalTo: editingChip.topAnchor, constant: -2),
            editingChipGlass.bottomAnchor.constraint(equalTo: editingChip.bottomAnchor, constant: 2),
            editingChipGlass.leadingAnchor.constraint(equalTo: editingChip.leadingAnchor, constant: -DS.Spacing.s),
            editingChipGlass.trailingAnchor.constraint(equalTo: editingChip.trailingAnchor, constant: DS.Spacing.s),
        ])

        // The header's token/cost figures come from a store the runner writes to directly, so
        // they need their own refresh signal — a run's usage lands after `.phaseChanged`, not
        // with it.
        usageObserverToken = UsageStore.shared.addChangeObserver { [weak self] in
            self?.refreshSessionPill()
        }
        // History deleted from Preferences tears down the runners this view is projecting, so
        // it has to re-attach — otherwise the transcript on screen outlives its own file.
        NotificationCenter.default.addObserver(
            self, selector: #selector(conversationsDeleted),
            name: HistoryViewController.conversationsDeletedNotification, object: nil
        )
        // Fonts are set when each entry view is built, so a text-size change only reaches an
        // open transcript by rebuilding it. A setting that applied to future windows only is a
        // setting people stop trusting.
        NotificationCenter.default.addObserver(
            self, selector: #selector(textScaleChanged),
            name: DS.Text.scaleDidChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(projectFilesDidChange(_:)),
            name: ProjectWatcher.didChangeNotification, object: nil
        )
        // With no track yet, the pill names the default agent: it follows Settings › Agents.
        NotificationCenter.default.addObserver(
            self, selector: #selector(defaultAgentChanged),
            name: DefaultAgent.changed, object: nil
        )

        renderFull()
    }

    deinit {
        if let usageObserverToken { UsageStore.shared.removeChangeObserver(usageObserverToken) }
    }

    /// Keeps the last message reachable above the floating composer. Recomputed on layout
    /// because the composer grows with wrapped text.
    override func viewDidLayout() {
        super.viewDidLayout()
        layoutMargins()
        transcriptScroll.automaticallyAdjustsContentInsets = false
        let overlap = composer.frame.height + (pillsDocked ? 0 : 26) /* pill row */ + composerGap + DS.Spacing.l
            + (queueStrip.isHidden ? 0 : queueStrip.frame.height + DS.Spacing.s)
        // The subtracks strip, when there is one, sits under the top row: the transcript starts
        // below it too.
        let top = ChromeHost.rowHeight + DS.Spacing.m + (subtracksGroup.isHidden ? 0 : 30 + DS.Spacing.s)
        if abs(transcriptScroll.contentInsets.bottom - overlap) > 0.5 || abs(transcriptScroll.contentInsets.top - top) > 0.5 {
            // The transcript starts below the window's top row and scrolls up underneath it.
            transcriptScroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: overlap, right: 0)
            // The track runs down the window's edge beside the composer and stops above the bar,
            // as Make's does. Ending it above the composer left the thumb ~150 pt short of the
            // bottom when the chat was scrolled all the way down (owner, 2026-09-23). The
            // contents' own inset still stands, so this moves only the track.
            transcriptScroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: bottomObstruction + DS.Spacing.s - overlap, right: 0)
        }
    }

    /// Same responder-chain lesson Make/Tracks already learned: without explicitly claiming
    /// first responder on appearance, nothing in this stage's hierarchy holds it and
    /// menu-routed actions targeting this controller silently go nowhere.
    override func viewDidAppear() {
        super.viewDidAppear()
        refreshModelReadiness()
        if let window = view.window, mainWindowObserver == nil {
            mainWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshModelReadiness() }
            }
        }
        refreshSessionPill()
        // The margin is current, whatever changed while another stage showed.
        scheduleNowRefresh()
        composer.focus()
        // Mirrors RunWorkspaceViewController.clearUnseenOutput: becoming visible is what counts
        // as "the human looked at this," clearing the doneUnread badge Tracks would otherwise
        // keep showing for a finished run nobody's actually seen yet.
        runner?.acknowledgeCompletion()
    }

    /// Detaches observation only — the runner itself is untouched and keeps running. A window
    /// closing was never a reason for an agent conversation to stop; that's the whole point of
    /// the runner living on `ProjectContext` instead of on this view.
    func prepareForClose() {
        detach()
    }

    // MARK: - Project/track wiring (ShellViewController calls these)

    func configure(runnerManager: AgentRunnerManager, trackStore: TrackStore, projectPath: String, trackKey: String?) {
        if let managerObserverToken { self.runnerManager?.removeChangeObserver(managerObserverToken) }
        if let trackStoreObserverToken { self.trackStore?.removeChangeObserver(trackStoreObserverToken) }
        // Subtracks change state without this view's own runner hearing about it.
        managerObserverToken = runnerManager.addChangeObserver { [weak self] in self?.refreshSubtracks() }
        trackStoreObserverToken = trackStore.addChangeObserver { [weak self] in self?.refreshSubtracks() }
        self.runnerManager = runnerManager
        self.trackStore = trackStore
        self.projectPath = projectPath
        attach(trackKey: trackKey)
    }

    /// Cancel-observation → get new runner → rebuild. Deliberately does **not** stop whatever
    /// runner this view was previously attached to — with the loop living on `AgentRunner`
    /// rather than on this view, a track switch no longer has any state here left to wedge.
    func reloadForTrackSwitch(trackKey: String?) {
        attach(trackKey: trackKey)
    }

    /// Composer to window bottom: its usual margin, or the covered band plus a 10 pt gap so the
    /// composer and whatever is beneath it read as one stack.
    private var composerGap: CGFloat { bottomObstruction > 0 ? bottomObstruction + 10 : DS.Spacing.xl }

    private func refreshConversationTitle() {
        let firstMessage = runner?.entries.lazy.compactMap { entry -> String? in
            if case .userText(let text) = entry.kind { return text }
            return nil
        }.first
        let title = firstMessage.map { $0.split(whereSeparator: \.isNewline).first.map(String.init) ?? $0 } ?? "New conversation"
        conversationTitle.stringValue = title
    }

    private func attach(trackKey: String?) {
        let previousRunner = runner.map { ObjectIdentifier($0 as AnyObject) }
        detach()
        attachedTrackKey = trackKey
        refreshFileIndex()
        refreshAgentServers()
        // Agent belongs to the project (SIDE_RFC_AGENTS_ANYWHERE.md, phase 1): with no track,
        // the conversation is the base's, in the project's own folder; no track or git needed.
        runner = nil
        if let runnerManager {
            let trackKey = trackKey ?? ""
            // A track still on Heron with nothing of Heron's to read moves to the default agent
            // before anything is made for it (SIDE_RFC_HERON_RETIREMENT.md, step 3).
            if let store = trackStore, store.harness(forTrackKey: trackKey) == nil, !store.hasHeronHistory(trackKey), let agent = DefaultAgent.agent {
                store.setHarness(agent.id, forTrackKey: trackKey)
            }
            let newRunner = runnerManager.runner(forTrackKey: trackKey)
            runner = newRunner
            observerToken = newRunner.addObserver { [weak self] event in self?.handle(event) }
            // An outside agent's model and mode are only known once it opens a session; open it
            // now so the pill shows them before the first message (RFC step 4).
            newRunner.prepareSession()
        } else {
            runner = nil
        }
        refreshModelReadiness()
        refreshSubtracks()
        // Messages queued for a conversation that's been left have nowhere to go; attaching again
        // to the same runner keeps them.
        if previousRunner != runner.map({ ObjectIdentifier($0 as AnyObject) }) { clearQueue() }
        // Opened on a conversation with a prompt already waiting: its keys work too.
        refreshPermissionKeys()
        if isViewLoaded {
            renderFull()
            // Its own conversation's title: only a reset or a first message set it, so a track
            // switched to kept the title of the one left (2026-12-06).
            refreshConversationTitle()
            if view.window != nil { runner?.acknowledgeCompletion() }
            layoutMargins()
            scheduleNowRefresh()
        }
    }

    /// Which empty state, if any: no project → Open Project; not a repository → Initialize Git;
    /// no track → New Track (or Choose a Track when some exist); an empty conversation → a line.
    private func refreshEmptyState() {
        guard isViewLoaded else { return }
        let hasEntries = !(runner?.entries.isEmpty ?? true)
        emptyState.isHidden = hasEntries
        composer.isEnabled = runner != nil && runner?.phase != .awaitingApproval
        guard !hasEntries else { return }
        let act: (EmptyStateAction) -> () -> Void = { action in { [weak self] in self?.onEmptyStateAction?(action) } }
        if runnerManager == nil {
            emptyState.configure("Open a project to start a conversation.", action: "Open Project…", handler: act(.openProject))
        } else if runner == nil {
            emptyState.configure("Opening the conversation\u{2026}", action: nil, handler: nil)
        } else if isRetiredHeron {
            emptyState.configure("Heron is retired. Set up an agent to start a conversation here.", action: nil, handler: nil)
        } else if let acp = sharedChatHarness, acp.isOpeningChat {
            // A chat just picked is on its way in: not the offer to pick one, as if it hadn't.
            emptyState.configure("Opening the chat\u{2026}", action: nil, handler: nil)
        } else if let acp = sharedChatHarness {
            // The first offer on an empty stage: the chats the owner already has in Terminal.
            emptyState.configure("Ask anything about this \(scopeWord), or pick up where you left off in Terminal.",
                                 action: "Continue a \(acp.agent.displayName) Chat\u{2026}") { [weak self] in
                guard let self else { return }
                self.showAgentChats(relativeTo: self.emptyState, edge: .minY)
            }
        } else {
            emptyState.configure("Ask anything about this \(scopeWord). Every change waits for your approval.", action: nil, handler: nil)
        }
    }

    /// What the conversation is about: a track's branch, or the project's own folder.
    private var scopeWord: String { (attachedTrackKey ?? "").isEmpty ? "project" : "track" }

    /// Heron is retired (SIDE_RFC_HERON_RETIREMENT.md, step 3): a track still on it shows its
    /// conversation to read, and Send gives way to carrying on with an agent.
    var isRetiredHeron: Bool { runner != nil && runner?.harnessName == nil }

    private func refreshModelReadiness() {
        guard isViewLoaded else { return }
        composer.setSendReplacement(isRetiredHeron ? (DefaultAgent.agent.map { "Continue on \($0.displayName)" } ?? "Set Up an Agent\u{2026}") : nil)
        updateSendButton()
    }

    /// The retired-Heron button: the track moves to the default agent (its Heron conversations
    /// stay, under "Heron (retired)" in the agent menu), or, with none installed, Settings › Agents.
    private func continueAfterHeron() {
        if let agent = DefaultAgent.agent { chooseAgent(agent.id) } else { onEmptyStateAction?(.setUpAgent) }
    }

    private func detach() {
        if let monitor = permissionKeys { NSEvent.removeMonitor(monitor); permissionKeys = nil }
        if let runner, let observerToken { runner.removeObserver(observerToken) }
        observerToken = nil
    }

    // MARK: - Runner events

    private func handle(_ event: AgentRunEvent) {
        scheduleNowRefresh()
        scheduleJumpRailRefresh()
        switch event {
        case .reset:
            clearQueue()
            renderFull()
            refreshConversationTitle()
        case .appended(let index):
            if case .agentCommand = runner?.entries[safe: index]?.kind { RunningServers.shared.agentRan() }
            // A message sent (or steered in): it goes near the top, the reply below it, and the
            // transcript follows again (step 6).
            if case .userText = runner?.entries[safe: index]?.kind {
                pinnedEntry = index
                isFollowing = true
            }
            // Something follows the text (a tool call, a result): what's left of it shows now.
            revealAllStreamedText()
            appendEntryView(at: index)
            announceEntry(at: index)
            if index == 0 || conversationTitle.stringValue == "New conversation" { refreshConversationTitle() }
            refreshSessionPill()
        case .updated(let index):
            if case .assistantText(let text) = runner?.entries[safe: index]?.kind {
                activeStreamIndices.insert(index)
                let onScreen = (entryViews[safe: index] as? RichMessageView)?.streamedText ?? (entryViews[safe: index] as? BubbleRowView)?.bubble.plainText ?? ""
                pacers[index, default: StreamPacer(showing: onScreen)].receive(text)
                StreamProbe.shared.arrived(bytes: text.utf8.count)
                startRevealing()
            } else {
                // Reasoning and tool output stream too: one update per flush tick, not per chunk.
                pendingOtherUpdates.insert(index)
                scheduleStreamFlush()
            }
        case .phaseChanged:
            announcePhase()
            refreshEditAffordances()
            refreshPermissionKeys()
            if runner?.phase.isBusy != true {
                // What the turn left running (a server it started in the background).
                RunningServers.shared.agentRan()
                currentWorkGroup?.finish()
                currentWorkGroup = nil
                if let open = blocks.last, open.isGroup { open.finished = true }
                foldFinishedCommands()
            }
            if runner?.phase.isBusy != true, revealLink != nil {
                // The last words arrived with the turn's end: they finish their reveal (and
                // their fade) first.
                settleWhenRevealed = true
            } else {
                finalizeStreamedBubbles()
            }
            updateSendButton()
            refreshSessionPill()
            (sessionPopover?.contentViewController as? AgentSessionSettingsViewController)?.refresh()
            // A blocked/finished phase change can happen while this stage is the one on screen
            // (a stall firing, a round-trip cap hitting) — same acknowledgement as viewDidAppear,
            // just triggered by the runner instead of by becoming visible. `view.window != nil`
            // is the cheap proxy for "currently on screen": `show(_:)` removes a hidden stage's
            // view from the hierarchy entirely, which clears it.
            if isViewLoaded, view.window != nil { runner?.acknowledgeCompletion() }
            playFold()
        }
    }

    // MARK: - Spoken (2026-09-30 audit, UX-7)

    /// A failure or a compaction, said as it lands: VoiceOver's focus is in the composer, so a
    /// new line in the transcript went unheard.
    private func announceEntry(at index: Int) {
        guard isViewLoaded, view.window != nil, let entry = runner?.entries[safe: index] else { return }
        switch entry.kind {
        case .failure(let text): Spoken.announce("Failed: " + Self.spokenPrefix(text), priority: .high)
        case .compaction(let text): Spoken.announce(Self.spokenPrefix(text))
        default: break
        }
    }

    private var lastSpokenPhaseWasBusy = false

    /// A turn's end, with how the reply begins, and a wait for approval.
    private func announcePhase() {
        guard isViewLoaded, view.window != nil, let runner else { return }
        let busy = runner.phase.isBusy
        defer { lastSpokenPhaseWasBusy = busy }
        if runner.phase == .awaitingApproval { return Spoken.announce("Waiting for your approval", priority: .high) }
        guard lastSpokenPhaseWasBusy, !busy else { return }
        let reply = runner.entries.last { if case .assistantText = $0.kind { return true } else { return false } }
        if case .assistantText(let text)? = reply?.kind {
            Spoken.announce("Reply finished: " + Self.spokenPrefix(text))
        } else {
            Spoken.announce("Turn finished")
        }
    }

    /// The first sentence or so, enough to know what it is without reading it all aloud.
    static func spokenPrefix(_ text: String, limit: Int = 140) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit)) + "\u{2026}"
    }

    // MARK: - Sending

    /// Sends text as if the user had typed it (a template's first message), through the same
    /// consent and readiness checks: if it can't go yet, it waits in the composer.
    func sendAsTyped(_ text: String) {
        composer.clear()
        composer.insertText(text)
        composerActionTapped()
    }

    private func composerActionTapped() {
        guard let runner else { return }
        // One of Side's own commands, typed whole with the menu closed: run, not sent to the agent.
        let typed = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.hasPrefix("/"), Self.builtInSlashNames.contains(String(typed.dropFirst())), !agentCommands.contains(where: { $0.name == String(typed.dropFirst()) }) {
            composer.clear()
            return performSlashCommand(String(typed.dropFirst()))
        }
        if let name = unknownCommand(in: composer.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            composer.showNotice("\(runner.harnessName ?? "The agent") has no /\(name)")
            return
        }
        // While the agent is working the button means Stop — but pressing Return with text in
        // the composer means "send this next", which is what every other harness does and what
        // typing during a long turn obviously intends. Without this the keystroke was simply
        // swallowed and the thought was lost.
        if runner.phase == .streaming || runner.phase == .runningTools {
            let pending = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if pending.isEmpty {
                runner.stop()
            } else {
                enqueue(takingReplyQuote(pending), attachments: composer.attachmentPayloads())
                composer.clear()
            }
            return
        }
        guard runner.phase != .awaitingApproval else { return }
        let text = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = composer.attachmentPayloads()
        guard !text.isEmpty || !attachments.isEmpty else { return }
        // Nothing goes to a retired Heron; the message stays where it is.
        guard !isRetiredHeron else { return }
        // Continued in Terminal and still running there: two processes on one chat each miss
        // what the other says.
        let proceed = { [weak self, runner] in
            guard let self else { return }
            if let turnId = self.editingTurnId {
                // The agent changed files after that message: whether they go back too is asked
                // each time (the owner, 2026-12-06), as Claude Code's own rewind offers both.
                self.askToRestoreFiles(editing: turnId) { [weak self] in
                    guard let self else { return }
                    self.composer.clear()
                    self.endEditingMessage()
                    runner.editAndResend(turnId: turnId, text: text, attachments: attachments)
                }
                return
            }
            self.composer.clear()
            runner.send(self.takingReplyQuote(text), attachments: attachments)
        }
        if let tab = liveTerminalTab() { return confirmBothLive(tab: tab, sending: true, then: proceed) }
        proceed()
    }

    // MARK: - Claude Code chats from Terminal (SIDE_RFC_SHARED_CLAUDE_SESSIONS.md)

    /// The runner, when it's an agent whose chats Terminal shares: Claude Code first (decision 2).
    private var sharedChatHarness: ACPHarness? {
        guard let acp = runner as? ACPHarness, acp.agent.id == "claude-code" else { return nil }
        return acp
    }

    /// The Terminal tab this conversation's chat is running in, if it is.
    private func liveTerminalTab(for id: String? = nil) -> String? {
        guard let id = id ?? sharedChatHarness?.agentSessionId else { return nil }
        return terminalTabRunningAgentSession?(id)
    }

    /// Answers for the "both live" question under UI testing, where a modal alert would block.
    static var bothLiveAnswerForTesting: Bool?

    /// A sheet on the window, as Terminal's own questions are; `then` runs on yes.
    private func confirmBothLive(tab: String, sending: Bool, then proceed: @escaping () -> Void) {
        if let answer = Self.bothLiveAnswerForTesting {
            lastBothLiveWarningForTesting = tab
            if answer { proceed() }
            return
        }
        let alert = NSAlert()
        alert.messageText = "This chat is running in Terminal"
        alert.informativeText = "It\u{2019}s open in the Terminal tab \u{201C}\(tab)\u{201D}. If both go on, each misses what the other says. "
            + (sending ? "Send here as well?" : "Open it here as well?")
        alert.addButton(withTitle: sending ? "Send Here Too" : "Open Here Too")
        alert.addButton(withTitle: "Cancel")
        guard let window = view.window else {
            if alert.runModal() == .alertFirstButtonReturn { proceed() }
            return
        }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { proceed() }
        }
    }
    private(set) var lastBothLiveWarningForTesting: String?

    /// "Continue a Claude Code Chat…": this folder's chats, newest first, the ones running in
    /// Terminal marked. Asking starts the agent if it isn't running, so the list fills in.
    private func showAgentChats(relativeTo anchor: NSView, edge: NSRectEdge = .maxY) {
        guard let acp = sharedChatHarness else { return }
        let picker = ConversationHistoryViewController()
        picker.placeholder = "Search chats"
        picker.emptyText = "No other \(acp.agent.displayName) chats in this folder yet."
        picker.loadingText = "Looking for \(acp.agent.displayName) chats\u{2026}"
        picker.items = nil
        picker.onSelect = { [weak self] id in self?.openAgentChat(id) }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = picker
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
        loadAgentChats { [weak picker] items in
            // Nil is a failed ask, not an empty folder: say so.
            if items == nil { picker?.emptyText = "\(acp.agent.displayName) couldn\u{2019}t list its chats. Try again in a moment." }
            picker?.items = items ?? []
        }
    }

    /// This folder's chats as the picker lists them; nil when the agent couldn't be asked.
    private func loadAgentChats(_ completion: @escaping ([ConversationHistoryViewController.Item]?) -> Void) {
        guard let acp = sharedChatHarness else { return completion(nil) }
        acp.listSessions { [weak self, weak acp] sessions in
            guard let self, let sessions else { return completion(nil) }
            let current = acp?.agentSessionId
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            completion(sessions.filter { $0.id != current }.map { session in
                let when = session.updatedAt.map { formatter.localizedString(for: $0, relativeTo: Date()) } ?? ""
                let detail = self.liveTerminalTab(for: session.id).map { "Running in Terminal \u{00B7} \($0)" } ?? when
                return .init(id: session.id, title: session.title.isEmpty ? "Untitled chat" : session.title, detail: detail)
            })
        }
    }

    /// Opens one of the agent's chats here. One running in Terminal asks first.
    func openAgentChat(_ id: String) {
        guard let acp = sharedChatHarness else {
            appendLocalNotice("Claude Code chats open on a track whose agent is Claude Code. Choose it in the agent pill, then try again.")
            return
        }
        guard id != acp.agentSessionId else { return }
        if let tab = liveTerminalTab(for: id) {
            return confirmBothLive(tab: tab, sending: false) { [weak self] in self?.openConfirmedChat(id, acp: acp) }
        }
        openConfirmedChat(id, acp: acp)
    }

    private func openConfirmedChat(_ id: String, acp: ACPHarness) {
        guard acp.openListedSession(id: id) else {
            appendLocalNotice("Finish or stop the current turn first, then open the chat.")
            return
        }
        renderFull()
        refreshSessionPill()
    }

    /// "Continue in Terminal": a new Terminal tab resumes this chat with `claude --resume`, and
    /// Agent lets go of it.
    private func continueInTerminal() {
        guard let acp = sharedChatHarness, let id = acp.agentSessionId else { return }
        guard !acp.phase.isBusy, acp.phase != .awaitingApproval else {
            appendLocalNotice("Finish or stop the current turn first, then continue in Terminal.")
            return
        }
        if let tab = liveTerminalTab(for: id) {
            appendLocalNotice("This chat is already running in the Terminal tab \u{201C}\(tab)\u{201D}.")
            return
        }
        acp.handOffSession()
        onContinueInTerminal?("claude --resume \(id)")
    }

    func agentChatsForTesting(_ completion: @escaping ([String]?) -> Void) {
        loadAgentChats { items in completion(items?.map { "\($0.id)\t\($0.title)\t\($0.detail)" }) }
    }
    func continueInTerminalForTesting() { continueInTerminal() }
    func showAgentChatsForTesting() { showAgentChats(relativeTo: plusButton) }
    var agentStateForTesting: String {
        guard let runner else { return "runner none" }
        var lines = ["session \((runner as? ACPHarness)?.agentSessionId ?? "-")", "phase \(runner.phase)",
                     "warned \(lastBothLiveWarningForTesting ?? "-")", "empty-offer \(sharedChatHarness != nil && runner.entries.isEmpty)"]
        for entry in runner.entries {
            switch entry.kind {
            case .userText(let t): lines.append("user \(t)")
            case .assistantText(let t): lines.append("assistant \(t)")
            case .meta(let t): lines.append("meta \(t)")
            default: break
            }
        }
        if let acp = runner as? ACPHarness { lines += acp.plan.map { "plan \($0.status.rawValue) \($0.content)" } }
        return lines.joined(separator: "\n")
    }

    // MARK: - Replying to a message

    /// The quote the next message opens with, as a Markdown blockquote; nil when not replying.
    private var replyQuote: String?

    /// Swiping a message, or its Reply button: the next message quotes it. Replaces an edit in
    /// progress, as a second edit replaces the first.
    private func beginReply(quoting text: String) {
        if editingTurnId != nil {
            composer.clear()
            endEditingMessage()
        }
        replyQuote = Self.replyQuote(text)
        refreshEditingBanner()
        composer.focus()
    }

    private func cancelReply() {
        replyQuote = nil
        refreshEditingBanner()
    }

    /// The text as sent: the quote, a blank line, then what was typed. Sending uses the quote up.
    private func takingReplyQuote(_ text: String) -> String {
        guard let quote = replyQuote else { return text }
        replyQuote = nil
        refreshEditingBanner()
        return quote + "\n\n" + text
    }

    /// One line of the message, enough to say which one: the agent has the whole of it already,
    /// and a quote of a long reply would bury the question under it. Code fences go, so a cut
    /// can't leave one open.
    static func replyQuote(_ text: String, limit: Int = 200) -> String {
        let lines = text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        var flat = lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if flat.count > limit {
            let cut = flat.prefix(limit)
            flat = String(cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut) + "\u{2026}"
        }
        return "> " + flat
    }

    /// The reply chip shares the editing chip's place: the composer is either replacing a
    /// message or quoting one, never both.
    private func refreshReplyChip() {
        defer { placeLatestPill() }
        guard let quote = replyQuote else {
            editingChip.isHidden = true
            editingChipGlass.isHidden = true
            return
        }
        let quoted = String(quote.dropFirst(2))
        let preview = quoted.count > 48 ? String(quoted.prefix(48)) + "\u{2026}" : quoted
        editingChip.setSymbol("arrowshape.turn.up.left")
        editingChip.setAccessibilityLabel("Replying to a message. Click to cancel")
        editingChip.setLabel("Replying to \u{201C}\(preview)\u{201D}", tint: .secondaryLabelColor)
        editingChip.toolTip = "Your next message quotes it. Escape to cancel."
        editingChip.isHidden = false
        editingChipGlass.isHidden = false
        DS.Motion.appear(editingChip)
    }

    /// The chip's words while it's saying "replying"; nil otherwise.
    var replyChipForTesting: String? {
        replyQuote == nil || editingChip.isHidden ? nil : editingChip.title.trimmingCharacters(in: .whitespaces)
    }

    /// Delivers scroll events to the newest reply's bubble, as a trackpad would.
    func swipeLatestReplyForTesting(_ events: [NSEvent]) {
        guard let index = runner?.entries.lastIndex(where: { if case .assistantText = $0.kind { return true } else { return false } }),
              entryViews.indices.contains(index), let view = entryViews[index] else { return }
        guard let row = (view as? BubbleRowView) ?? view.firstDescendant(BubbleRowView.self) else { return }
        events.forEach { row.scrollWheel(with: $0) }
    }

    func escapeForTesting() { _ = escapePressed() }

    // MARK: - Editing a sent message

    /// The turn whose text is currently loaded in the composer, if any.
    private var editingTurnId: UUID?
    private weak var editingRow: BubbleRowView?

    private func refreshEditAffordances() {
        let allowed = runner?.phase.isBusy != true
        for view in entryViews {
            (view as? BubbleRowView)?.editEnabled = allowed
        }
    }

    private func beginEditingMessage(turnId: UUID, row: BubbleRowView) {
        guard let runner, !runner.phase.isBusy else { return }
        guard let draft = runner.editableMessage(turnId: turnId) else {
            composer.showNotice("\(runner.harnessName ?? "The agent") can't go back to that message.")
            return
        }
        // A second edit replaces the first rather than stacking — same reasoning as the one-slot
        // message queue: "I've changed my mind about which one" is what a second click means.
        endEditingMessage()
        replyQuote = nil
        editingTurnId = turnId
        editingRow = row
        row.setEditing(true)
        composer.setText(draft.text)
        composer.setAttachments(draft.attachments)
        refreshEditingBanner()
        composer.focus()
    }

    /// Before an edit goes back to a message the agent changed files after: restore the files
    /// too (the checkpoints from that message on, reversed by one new commit; nothing deleted),
    /// keep them, or cancel. With no such changes, straight on.
    private func askToRestoreFiles(editing turnId: UUID, then edit: @escaping () -> Void) {
        guard let acp = runner as? ACPHarness, let root = workingRootURL, let window = view.window else { return edit() }
        let (since, all) = acp.checkpoints(fromMessage: turnId)
        guard let first = since.first else { return edit() }
        let files = Set(since.flatMap { $0.fileChanges.map(\.path) }).count
        let alert = NSAlert()
        alert.messageText = "Restore the files too?"
        alert.informativeText = "\(acp.harnessName ?? "The agent") changed \(files) file\(files == 1 ? "" : "s") after this message. Restoring reverses those changes with a new commit; nothing is deleted, and the restore can itself be undone. Keeping them leaves the files as they are now."
        alert.addButton(withTitle: "Restore Files")
        alert.addButton(withTitle: "Keep Files")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                let commits = CheckpointRestore.commitsToRevert(checkpoints: all, target: first, scope: .throughLatest)
                let message = CheckpointRestore.revertMessage(target: first, scope: .throughLatest, count: commits.count)
                switch CheckpointRestore.perform(commits: commits, message: message, worktreePath: root.path) {
                case .reverted, .nothingToDo:
                    edit()
                case .conflicted(let paths):
                    self.composer.showNotice("Couldn't restore the files: \(paths.prefix(3).joined(separator: ", ")) changed since. Nothing was changed.")
                case .stagedChanges:
                    self.composer.showNotice("You have changes staged. Commit or unstage them, then edit again; nothing was changed.")
                case .failed(let reason):
                    self.composer.showNotice("Couldn't restore the files: \(reason)")
                }
            case .alertSecondButtonReturn:
                edit()
            default:
                break
            }
        }
    }

    private func endEditingMessage() {
        editingRow?.setEditing(false)
        editingRow = nil
        editingTurnId = nil
        refreshEditingBanner()
    }

    /// Reuses the queued-message chip's slot: both say "the composer is holding something other
    /// than a fresh message," and two competing banners in one place would be worse than one that
    /// can only ever show one state at a time (the composer cannot be both, since editing is
    /// refused while a turn is running and queuing only happens while one is).
    private func refreshEditingBanner() {
        defer { placeLatestPill() }
        guard editingTurnId != nil else {
            refreshQueue()
            refreshReplyChip()
            return
        }
        editingChip.setSymbol("pencil")
        editingChip.setAccessibilityLabel("Editing a sent message. Click to cancel")
        // Says what sending does: the message and what followed are replaced, and the original
        // isn't lost (it's in History, as a branch was for Heron).
        editingChip.setLabel("Editing. Sending replaces this message and what followed", tint: .secondaryLabelColor)
        editingChip.toolTip = "Escape to cancel. The conversation as it was is kept in History."
        editingChip.isHidden = false
        editingChipGlass.isHidden = false
        queueStrip.isHidden = true
        DS.Motion.appear(editingChip)
    }

    /// Escape cancels, in the order the user most likely means: a queued message first (it
    /// hasn't been sent, so cancelling it costs nothing), then a running turn.
    private func escapePressed() -> Bool {
        // Editing first: it's the state the user is most likely looking at, and cancelling it
        // costs nothing — the message it was going to replace is still there.
        if editingTurnId != nil {
            composer.clear()
            endEditingMessage()
            return true
        }
        if replyQuote != nil {
            cancelReply()
            return true
        }
        guard let runner, runner.phase == .streaming || runner.phase == .runningTools else { return false }
        runner.stop()
        return true
    }

    /// The newest permission prompt still waiting, with the options Return and Escape choose:
    /// allow once (else always), reject once (else always).
    private var waitingPermission: (entryId: UUID, allow: PermissionPresentation.Option?, deny: PermissionPresentation.Option?)? {
        guard let entry = runner?.entries.last(where: { if case .permissionRequest(let p) = $0.kind { return p.chosenOptionName == nil } else { return false } }),
              case .permissionRequest(let presentation) = entry.kind else { return nil }
        return (entry.id, presentation.keyAllow, presentation.keyDeny)
    }

    /// While a prompt waits, Return and Escape in this window answer it (step 4). The composer
    /// is off then, so its own Return never fired, and the card's buttons wanted the mouse.
    private var permissionKeys: Any?

    /// The newest question still waiting, on its card (which reads its own answers).
    private var waitingQuestion: QuestionCardView? {
        guard let entries = runner?.entries,
              let index = entries.lastIndex(where: { if case .question(let q) = $0.kind { return q.outcome == nil } else { return false } }),
              entryViews.indices.contains(index) else { return nil }
        return entryViews[index] as? QuestionCardView
    }

    /// On each phase change: watching keys while a prompt or a question waits, not otherwise.
    private func refreshPermissionKeys() {
        let waiting = runner?.phase == .awaitingApproval && (waitingPermission != nil || waitingQuestion != nil)
        if waiting, permissionKeys == nil {
            permissionKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.view.window, self.answerPermission(withKey: event) else { return event }
                return nil
            }
        } else if !waiting, let monitor = permissionKeys {
            NSEvent.removeMonitor(monitor)
            permissionKeys = nil
        }
    }

    /// Return (allow) or Escape (reject), with no modifier: answered, and the key used up.
    private func answerPermission(withKey event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, let runner else { return false }
        // A question: Return submits what's picked (and typed), Escape skips it.
        if let card = waitingQuestion {
            if event.keyCode == 53 { card.skip(); return true }
            // Typing your own answer: the keys are the text's (its Return goes on by itself).
            guard !card.isTyping else { return false }
            if event.keyCode == 36 || event.keyCode == 76 { return card.advance() }
            if let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit) { card.choose(digit - 1); return true }
            return false
        }
        guard let waiting = waitingPermission else { return false }
        let option: PermissionPresentation.Option?
        switch event.keyCode {
        case 36, 76: option = waiting.allow
        case 53: option = waiting.deny
        default: return false
        }
        guard let option else { return false }
        runner.answerPermission(proposalId: waiting.entryId, optionId: option.id)
        return true
    }

    var permissionKeysActiveForTesting: Bool { permissionKeys != nil }
    /// A key as the window would deliver it: "return" or "escape".
    func permissionKeyForTesting(_ key: String) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                           context: nil, characters: key == "return" ? "\r" : "\u{1b}", charactersIgnoringModifiers: key == "return" ? "\r" : "\u{1b}",
                                           isARepeat: false, keyCode: key == "return" ? 36 : 53) else { return false }
        return answerPermission(withKey: event)
    }

    private func updateSendButton() {
        let phase = runner?.phase ?? .idle
        let busy = phase == .streaming || phase == .runningTools
        composer.setBusy(busy)
        let awaitingApproval = phase == .awaitingApproval
        composer.isEnabled = !awaitingApproval
        composer.placeholder = runner == nil
            ? "Start a track to begin a conversation"
            : isRetiredHeron
            ? "Heron is retired. This conversation is kept to read."
            : awaitingApproval
            ? (waitingQuestion != nil ? "Answer the question above to continue…" : "Apply or reject the proposed change above to continue…")
            : (busy ? "Working. \u{21A9} queues a message, \u{2318}\u{21A9} sends it now…" : "Ask about this project…")
        // A turn just ended: the next queued message goes, or the queue pauses.
        turnMayHaveEnded()
    }

    // MARK: - Queue (step 5)

    /// Messages typed while the agent works: one goes as each turn finishes; a Stop or an error
    /// pauses them (MessageQueue).
    private var queue = MessageQueue()
    /// A message to send once the turn stops: steered at an agent that can't take it mid-turn.
    private var sendAfterStop: MessageQueue.Item?
    /// The phase last looked at, so a turn's end is acted on once.
    private var queuePhase: AgentRunPhase = .idle

    private func clearQueue() {
        queue = MessageQueue()
        sendAfterStop = nil
        queuePhase = runner?.phase ?? .idle
        if isViewLoaded { refreshQueue() }
    }

    private func enqueue(_ text: String, attachments: [AgentImageAttachment]) {
        queue.add(text, attachments: attachments)
        refreshQueue()
    }

    /// On every phase change: a turn that just ended sends what was waiting for it.
    private func turnMayHaveEnded() {
        guard let runner else { return }
        let phase = runner.phase
        let wasRunning = queuePhase.isBusy || queuePhase == .awaitingApproval
        queuePhase = phase
        guard wasRunning, !phase.isBusy, phase != .awaitingApproval else { return }
        if let pending = sendAfterStop {
            sendAfterStop = nil
            runner.send(pending.text, attachments: pending.attachments)
        } else if let next = queue.next(afterTurnEndedIn: phase) {
            runner.send(next.text, attachments: next.attachments)
        }
        refreshQueue()
    }

    /// ⌘Return: into the running turn, when the agent takes that (Claude Code does); else the
    /// turn stops and it's sent then. Idle, it's an ordinary send.
    private func steerTapped() {
        guard let runner else { return }
        let text = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard runner.phase.isBusy || runner.phase == .awaitingApproval else { return composerActionTapped() }
        guard !text.isEmpty else { return }
        composer.clear()
        steer(MessageQueue.Item(text: takingReplyQuote(text), attachments: composer.attachmentPayloads()))
    }

    private func steer(_ item: MessageQueue.Item) {
        guard let runner else { return }
        if let acp = runner as? ACPHarness, acp.canSteer, item.attachments.isEmpty {
            acp.steer(item.text)
        } else {
            sendAfterStop = item
            runner.stop()
        }
    }

    private func sendQueuedNow(_ id: UUID) {
        guard let runner, let item = queue.take(id) else { return }
        if runner.phase.isBusy || runner.phase == .awaitingApproval { steer(item) } else { runner.send(item.text, attachments: item.attachments) }
        refreshQueue()
    }

    /// Back in the composer, out of the queue.
    private func editQueued(_ id: UUID) {
        guard let item = queue.take(id) else { return }
        refreshQueue()
        composer.focus()
        composer.insertText(item.text)
    }

    private func resumeQueue() {
        guard let runner else { return }
        if runner.phase.isBusy || runner.phase == .awaitingApproval {
            // Another turn is running: the queue goes on when it finishes.
            queue.unpause()
        } else if let next = queue.resume() {
            runner.send(next.text, attachments: next.attachments)
        }
        refreshQueue()
    }

    /// The servers this conversation's agent started, above the composer with Open and Stop.
    private func refreshAgentServers() {
        guard isViewLoaded, let projectPath else { return }
        let servers = RunningServers.shared.agentServers(inProject: URL(fileURLWithPath: projectPath), trackKey: attachedTrackKey ?? "")
        // With the margin showing, they're under Running there; without it, above the composer.
        scheduleNowRefresh()
        let wasHidden = queueStrip.isHidden
        queueStrip.show(servers: marginsShown ? [] : servers)
        if wasHidden, !queueStrip.isHidden { DS.Motion.appear(queueStrip) }
        placeLatestPill()
        view.needsLayout = true
    }

    private func refreshQueue() {
        defer { placeLatestPill() }
        guard editingTurnId == nil else { return }
        let wasHidden = queueStrip.isHidden
        queueStrip.show(queue)
        if wasHidden, !queueStrip.isHidden { DS.Motion.appear(queueStrip) }
        view.needsLayout = true
    }

    /// The queue as shown, for UI tests: "paused" first when it is, then each message.
    var queueForTesting: String { (queue.isPaused ? ["paused"] : []) .joined() + queue.items.map { "\n" + $0.text }.joined() }
    func resumeQueueForTesting() { resumeQueue() }
    func steerForTesting(_ text: String) {
        composer.clear()
        composer.insertText(text)
        steerTapped()
    }

    @objc private func textScaleChanged() {
        refreshSessionPill()
        renderFull()
    }

    @objc private func conversationsDeleted() {
        attach(trackKey: attachedTrackKey)
    }

    // MARK: - Model + effort


    /// The + menu: the same menu as `/` and `@` (DS.Menu), opened above the button.
    private func showPlusMenu() {
        if plusMenu.isVisible { return plusMenu.hide() }
        var items = [
            SuggestionItem(value: "image", title: "Attach Image\u{2026}", detail: "A picture for the agent to see", symbol: "photo", group: "Add"),
            SuggestionItem(value: "mention", title: "Add File Reference", detail: "Mention a file, as @ does", symbol: "at", group: "Add"),
            SuggestionItem(value: "new", title: "New Conversation\u{2026}", detail: "Start fresh; this one stays in History", symbol: "square.and.pencil", group: "Conversation"),
            SuggestionItem(value: "history", title: "History\u{2026}", detail: "Reopen a past conversation on this track", symbol: "clock.arrow.circlepath", group: "Conversation"),
        ]
        if let acp = sharedChatHarness {
            let name = acp.agent.displayName
            items.append(SuggestionItem(value: "continue-chat", title: "Continue a \(name) Chat\u{2026}", detail: "One started in Terminal", symbol: "terminal", group: "Conversation"))
            if acp.agentSessionId != nil, !acp.entries.isEmpty {
                items.append(SuggestionItem(value: "continue-terminal", title: "Continue in Terminal", detail: "This chat, in \(name) in Terminal", symbol: "arrow.up.forward.app", group: "Conversation"))
            }
        }
        items.append(SuggestionItem(value: "library", title: "Library\u{2026}", detail: "Saved prompts, instruction files and more", symbol: "books.vertical", group: "Library"))
        plusMenu.truncatesHead = false
        plusMenu.onAccept = { [weak self] item in
            guard let self else { return }
            switch item.value {
            case "image": self.pickImageAttachment()
            case "mention": self.insertMentionTrigger()
            case "new": self.startNewConversation()
            case "history": self.showConversationHistory()
            case "continue-chat": self.showAgentChats(relativeTo: self.plusButton)
            case "continue-terminal": self.continueInTerminal()
            case "library": self.onOpenLibrary?()
            default: break
            }
        }
        plusMenu.showMenu(items: items, above: plusButton)
    }



    /// The history picker: every past conversation on this track, newest first.
    private func showConversationHistory() {
        guard let runner else { return }
        let conversations = runner.archivedConversations
        guard !conversations.isEmpty else {
            appendLocalNotice("No past conversations on this track yet. Starting a new one files the current one here.")
            return
        }
        let picker = ConversationHistoryViewController()
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        picker.items = conversations.map { conversation in
            // A branch is labelled as one: it shares a prefix with the conversation still open,
            // so without this the picker offers two rows that differ only in a title nobody
            // remembers choosing.
            let kind = conversation.isBranch ? "branch · " : ""
            let when = formatter.localizedString(for: conversation.archivedAt, relativeTo: Date())
            return .init(id: conversation.id.uuidString, title: conversation.title.isEmpty ? "Untitled conversation" : conversation.title,
                         detail: "\(kind)\(when) · \(conversation.turnCount) turn\(conversation.turnCount == 1 ? "" : "s")")
        }
        picker.onSelect = { [weak self] value in
            guard let self, let runner = self.runner, let id = UUID(uuidString: value) else { return }
            guard runner.openArchivedConversation(id: id) else {
                self.appendLocalNotice("Couldn't reopen that conversation.")
                return
            }
            self.refreshSessionPill()
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = picker
        popover.show(relativeTo: plusButton.bounds, of: plusButton, preferredEdge: .maxY)
    }

    /// The + popover's "Attach Image…" — an open panel filtered to what the models accept.
    private func pickImageAttachment() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.png, .jpeg, .gif, .webP]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let image = NSImage(contentsOf: url) { composer.addImageAttachment(image) }
        }
    }

    @objc private func insertMentionTrigger() {
        composer.focus()
        composer.insertText("@")
    }


    /// The pill's popover: the agent, and the agent's own settings as it reports them. Heron's
    /// model, effort and scope went with it (SIDE_RFC_HERON_RETIREMENT.md, step 3).
    private func showSessionPopover() {
        let settings = AgentSessionSettingsViewController()
        settings.harness = runner
        let key = attachedTrackKey ?? ""
        if runner == nil {
            // No track yet: the choice is the agent the first one starts on.
            settings.harnessId = DefaultAgent.agent?.id
        } else {
            settings.harnessId = trackStore?.harness(forTrackKey: key)?.id
            settings.offersHeron = trackStore?.hasHeronHistory(key) ?? false
        }
        settings.onAgentChosen = { [weak self] id in self?.chooseAgent(id) }
        settings.folder = workingRootURL?.path
        presentSessionPopover(settings)
    }

    private func presentSessionPopover(_ content: NSViewController) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = content
        popover.delegate = self
        popover.show(relativeTo: sessionPill.bounds, of: sessionPill, preferredEdge: .maxY)
        sessionPopover = popover
    }

    /// The pill's AGENT row (RFC step 4): the same choice as Tracks › Agent. The track's store
    /// change swaps the engine and reattaches Think (`ShellViewController.syncHarnesses`).
    private func chooseAgent(_ id: String) {
        sessionPopover?.close()
        let trackKey = attachedTrackKey ?? ""
        guard runner != nil else {
            // With no project, picking an agent was silently dropped (the owner, 2026-11-06):
            // it's the default agent, the one a project starts on.
            guard let agent = ACPAgent.agent(id: id) else { return }
            guard AgentAvailability.isInstalled(agent) != false else {
                // Not installed: say how, rather than closing the popover on nothing (the review).
                let alert = NSAlert()
                alert.messageText = "\(agent.displayName) isn\u{2019}t installed"
                alert.informativeText = "Install it in a terminal, then pick it again:\n\n\(agent.installHint)"
                alert.addButton(withTitle: "Copy Command")
                alert.addButton(withTitle: "OK")
                let copy = { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(agent.installHint, forType: .string) }
                if let window = view.window {
                    alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { copy() } }
                } else if alert.runModal() == .alertFirstButtonReturn {
                    copy()
                }
                return
            }
            DefaultAgent.chosenId = agent.id
            return
        }
        let current = trackStore?.harness(forTrackKey: trackKey)?.id ?? ""
        guard id != current else { return }
        if let agent = ACPAgent.agent(id: id), AgentAvailability.isInstalled(agent) == false {
            appendLocalNotice("\(agent.displayName) isn't installed. Install it in a terminal, then pick it again:\n\n\(agent.installHint)")
            return
        }
        // Switching puts the current engine away; mid-turn that would drop work in flight.
        if runner?.phase.isBusy == true || runner?.phase == .awaitingApproval {
            appendLocalNotice("Stop the current turn before switching agents.")
            return
        }
        trackStore?.setHarness(id.isEmpty ? nil : id, forTrackKey: trackKey)
    }


    @objc private func defaultAgentChanged() { refreshSessionPill() }

    /// The directory `@`-mentions resolve against: the track's own worktree when it has one,
    /// which is the same directory `AgentRunner` hands its tools.
    /// Make's watcher covers the same worktree Think's mentions resolve against; a change there
    /// makes this index stale. Coalesced, since a build writes hundreds of files in a second.
    /// Only changes under this Think's own root count, and they only mark the index stale: it's
    /// rescanned when an `@` next asks it for files (SIDE_RFC_HERON_EFFICIENCY.md, D7). It used
    /// to rescan a second after any change in any open project, visible or not, so a build
    /// walked the tree again for a list nobody was looking at.
    @objc private func projectFilesDidChange(_ notification: Notification) {
        // Both spellings: the watcher reports real paths (/private/var/…), a root may not be one.
        let roots = Set([fileIndexRoot.path, fileIndexRoot.resolvingSymlinksInPath().path]).map { $0 + "/" }
        let paths = notification.userInfo?[ProjectWatcher.pathsKey] as? [String] ?? []
        guard paths.contains(where: { path in roots.contains { path.hasPrefix($0) } }) else { return }
        fileIndex.markStale()
    }

    private var fileIndexRoot: URL {
        let root = trackStore?.tracks.first { $0.branchName == (attachedTrackKey ?? "") }?.workingDirectoryPath
        return URL(fileURLWithPath: root ?? projectPath ?? "/").standardizedFileURL
    }

    /// Free when the index is current for this root.
    private func refreshFileIndex() {
        guard projectPath != nil else { return }
        fileIndex.refresh(root: fileIndexRoot) {}
    }

    /// Existence check for bare-path linking — same root, same containment rule as opening.
    /// `path#L12-L40` → (path, 12); a plain path has no line.
    private static func splitLineSuffix(_ token: String) -> (path: String, line: Int?) {
        guard let match = token.range(of: #"#L(\d+)(-L\d+)?$"#, options: .regularExpression) else { return (token, nil) }
        let digits = token[match].dropFirst(2).prefix { $0.isNumber }
        return (String(token[..<match.lowerBound]), Int(digits))
    }

    private func mentionedFileExists(_ token: String) -> Bool {
        let path = Self.splitLineSuffix(token).path
        guard let projectPath else { return false }
        let root = trackStore?.tracks.first { $0.branchName == (attachedTrackKey ?? "") }?.workingDirectoryPath ?? projectPath
        let url = URL(fileURLWithPath: root).appendingPathComponent(path).standardizedFileURL
        guard url.path.hasPrefix(URL(fileURLWithPath: root).standardizedFileURL.path + "/") else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Opens a clicked mention in Make, resolved against the same directory the mention itself
    /// resolved against. Silently does nothing for a path that no longer exists — a stale
    /// mention in old scrollback shouldn't produce an error dialog years later.
    private func openMentionedFile(_ token: String) {
        let (path, line) = Self.splitLineSuffix(token)
        guard let projectPath else { return }
        let root = trackStore?.tracks.first { $0.branchName == (attachedTrackKey ?? "") }?.workingDirectoryPath ?? projectPath
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
        if let line { onRevealFileAtLineRequested?(url, line) } else { onRevealFileRequested?(url) }
    }


    func popoverDidClose(_ notification: Notification) {
        sessionPopover = nil
        if pillRefreshDeferred {
            pillRefreshDeferred = false
            refreshSessionPill()
        }
    }



    @objc private func startNewConversation() {
        guard let runner, !runner.entries.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Start a new conversation?"
        alert.informativeText = "This conversation is filed under History, and you can reopen it any time. The agent starts fresh and won't carry anything forward. Checkpoints, usage history, and your files are untouched."
        alert.addButton(withTitle: "Start New")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runner.startNewConversation()
        renderFull()
        refreshSessionPill()
    }

    /// Set when a refresh arrives while the settings popover is open; honored on close.
    private var pillRefreshDeferred = false

    /// The pill's face: model · scope · context, tinted by how full the window is.
    private func refreshSessionPill() {
        // No scope tint: modes were Heron's, and went with it (SIDE_RFC_HERON_RETIREMENT.md).
        pillModeTint.color = .clear
        composer.setModeTint(DS.Color.accent)
        // The popover is anchored to the pill: resizing the pill mid-edit visibly drags the
        // popover sideways. Hold the label until the popover closes.
        if sessionPopover?.isShown == true {
            pillRefreshDeferred = true
            return
        }
        // The agent names itself and its own model (RFC D6).
        var title: String
        if let runner, let agentName = runner.harnessName {
            let model = runner.agentOptions.first { $0.category == .model }?.currentChoice?.name
            title = [agentName, model].compactMap { $0 }.joined(separator: " · ")
        } else if runner != nil {
            title = "Heron (retired)"
        } else {
            // No conversation yet: the agent one would start on, not Heron's name (the owner,
            // 2026-11-06, in a project with no track).
            title = DefaultAgent.agent?.displayName ?? "No agent"
        }
        var tint = NSColor.secondaryLabelColor
        // Context appears once the conversation has one: before the first message it's 0%
        // (Heron) or unknown (an outside agent reports usage only once it answers).
        let hasSentMessage = runner?.entries.contains { if case .userText = $0.kind { return true } else { return false } } ?? false
        if let runner, hasSentMessage, runner.harnessName != nil, runner.contextUsage().windowTokens > 0 {
            let usage = runner.contextUsage()
            title += " · \(Int((usage.fraction * 100).rounded()))%"
            switch usage.status {
            case .comfortable: break
            case .approaching: tint = .systemOrange
            case .critical: tint = .systemRed
            }
        }
        // Animated only on a real change — this refresh runs constantly (usage observer, phase
        // changes) and animating a no-op layout pass would fight other in-flight animations.
        let labelChanged = sessionPill.title != " \(title) "
        if labelChanged, view.window != nil {
            DS.Motion.animate(DS.Motion.smooth, {
                sessionPill.setLabel(title, tint: tint)
                view.layoutSubtreeIfNeeded()
            })
        } else {
            sessionPill.setLabel(title, tint: tint)
        }
        sessionPillGlass.isHidden = sessionPill.isHidden
        pillModeTint.isHidden = sessionPill.isHidden
        refreshChangesPill()
    }

    /// The panel behind the changes pill: every file this conversation edited, with its own
    /// line counts, each row opening in Make.
    ///
    /// The pill was already the collapsed form of this — it reported "3 files +42 −7" and then
    /// sent you to Review, which is the right *eventual* destination but the wrong answer to
    /// "which files?". Answering that in place is what every other harness does, and the parts
    /// were all here already: the runner records per-file counts, and Review knows how to
    /// promote and undo.
    private func showChangedFiles() {
        guard let runner, !runner.appliedEditCounts.isEmpty else { return }
        let panel = ChangedFilesViewController()
        panel.files = runner.appliedEditCounts.map {
            ChangedFilesViewController.Row(path: $0.path, added: $0.added, removed: $0.removed)
        }
        panel.onOpenFile = { [weak self] path in self?.openMentionedFile(path) }
        panel.onOpenReview = { [weak self] in self?.onOpenReviewRequested?() }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = panel
        popover.show(relativeTo: changesPill.bounds, of: changesPill, preferredEdge: .maxY)
    }

    /// "3 files +42 −7" — cumulative applied edits this conversation.
    /// The coordinator's subtracks, one chip each; hidden on a track with none.
    private func refreshSubtracks() {
        guard isViewLoaded else { return }
        let key = attachedTrackKey ?? ""
        let children = key.isEmpty ? [] : (coordinator?.subtracks(of: key) ?? [])
        let rows = children.map { child -> (Track, String, AgentActivity) in
            let state = coordinator?.stateText(of: child.branchName) ?? ("", .none)
            return (child, state.text, state.activity)
        }
        var tokens = 0
        if let projectPath, !children.isEmpty {
            for trackKey in [key] + children.map(\.branchName) { tokens += UsageStore.shared.totals(projectPath: projectPath, trackKey: trackKey).totalTokens }
        }
        let identity = rows.map { "\($0.0.branchName)|\($0.1)|\($0.2)|\($0.0.harnessId ?? "")" }.joined(separator: ";") + "|\(tokens / 1000)"
        guard identity != subtracksIdentity else { return }
        subtracksIdentity = identity
        subtracksStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let wasHidden = subtracksGroup.isHidden
        subtracksGroup.isHidden = rows.isEmpty
        if wasHidden != subtracksGroup.isHidden { view.needsLayout = true }
        guard !rows.isEmpty else { return }
        for (child, state, activity) in rows {
            let chip = ChipButton(symbolName: nil, accessibilityLabel: "Open subtrack \(child.intent): \(state)", height: 24)
            let agent = ACPAgent.agent(id: child.harnessId)?.displayName ?? "Heron"
            let label = NSMutableAttributedString(string: "\u{25CF} ", attributes: [.font: DS.Text.caption(), .foregroundColor: DS.StatusState(activity).color])
            label.append(NSAttributedString(string: child.intent, attributes: [.font: DS.Text.caption(.medium), .foregroundColor: NSColor.labelColor]))
            label.append(NSAttributedString(string: " \u{00B7} \(agent) \u{00B7} \(state)", attributes: [.font: DS.Text.caption(), .foregroundColor: NSColor.secondaryLabelColor]))
            chip.setAttributedLabel(label, identity: child.branchName + state)
            chip.toolTip = "\(child.branchName): open this subtrack"
            let branch = child.branchName
            chip.onPress = { [weak self] in self?.onOpenTrack?(branch) }
            chip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            subtracksStack.addArrangedSubview(chip)
        }
        if tokens > 0 {
            let total = NSTextField(labelWithString: "\(UsageFormatting.tokens(tokens)) tokens with subtracks")
            total.font = DS.Text.caption()
            total.textColor = .tertiaryLabelColor
            total.toolTip = "This track and its subtracks, from Settings \u{203A} Usage."
            subtracksStack.addArrangedSubview(total)
        }
    }

    private func refreshChangesPill() {
        let counts = runner?.appliedEditCounts ?? []
        let isEmpty = counts.isEmpty
        if !isEmpty {
            let added = counts.reduce(0) { $0 + $1.added }
            let removed = counts.reduce(0) { $0 + $1.removed }
            let identity = "\(counts.count)|\(added)|\(removed)|\(pillsDocked)"
            if changesPill.labelIdentity != identity {
                // Green and red, matching the panel behind the pill and every diff in the app —
                // the counts are the part worth reading at a glance, and a uniformly grey label
                // makes them the part that reads last.
                let label = NSMutableAttributedString(
                    string: "\(counts.count) file\(counts.count == 1 ? "" : "s")  ",
                    attributes: [.font: pillFont, .foregroundColor: NSColor.secondaryLabelColor]
                )
                label.append(NSAttributedString(
                    string: "+\(added)",
                    attributes: [.font: pillFont, .foregroundColor: NSColor.systemGreen]
                ))
                label.append(NSAttributedString(
                    string: " −\(removed)",
                    attributes: [.font: pillFont, .foregroundColor: NSColor.systemRed]
                ))
                changesPill.setAttributedLabel(label, identity: identity)
            }
        }
        guard changesPill.isHidden != isEmpty else { return }
        changesPill.isHidden = isEmpty
        changesPillGlass.isHidden = isEmpty
        changesGroup.isHidden = isEmpty
        if !isEmpty { DS.Motion.appear(changesPill) }
    }

    // MARK: - Slash commands

    /// Everything a chip can do, reachable without leaving the keyboard. The list is the router
    /// below, restated — a command that exists here but does nothing is worse than no palette.
    /// Side's own. The agent's follow (`agentCommands`); Heron's autonomy commands went with it
    /// (SIDE_RFC_AGENT_STAGE_POLISH.md: an agent's modes are in the pill).
    /// Side's own commands. `shortcut` is the `Shortcuts` command that does the same from the
    /// keyboard, shown on the command's row.
    private static let slashCommands: [(name: String, blurb: String, symbol: String, shortcut: String?)] = [
        ("new", "Start a new conversation", "square.and.pencil", nil),
        ("history", "Reopen a past conversation on this track", "clock.arrow.circlepath", nil),
        ("library", "Saved prompts, instruction files and more", "books.vertical", "window.library"),
        // Claude Code has no /status over ACP (it did nothing, 2026-12-06): Side's own, the
        // session popover with the session's id and folder.
        ("status", "Agent, model, account, context and session", "info.circle", nil),
    ]

    /// Side's commands as `/` menu rows, each with its shortcut as the person has it set.
    static var sideSlashItems: [SuggestionItem] {
        slashCommands.map {
            SuggestionItem(value: $0.name, title: "/\($0.name)", detail: $0.blurb, symbol: $0.symbol, group: "Side",
                           shortcut: $0.shortcut.flatMap { Shortcuts.chord($0)?.display } ?? "")
        }
    }

    /// The agent's own commands, as it last listed them; empty for an agent that lists none.
    private var agentCommands: [AgentCommand] { (runner as? ACPHarness)?.availableCommands ?? [] }

    /// A `/command` at the start of `text` that nothing answers to, when the agent has said what
    /// its commands are. Sent anyway, Claude Code hands it to the model as a message and spends
    /// a turn on it. A path ("/Users/…") isn't a command: names have no slash.
    private func unknownCommand(in text: String) -> String? {
        guard text.hasPrefix("/"), !agentCommands.isEmpty else { return nil }
        let name = String(text.dropFirst().prefix { !$0.isWhitespace })
        guard !name.isEmpty, !name.contains("/") else { return nil }
        if Self.builtInSlashNames.contains(name) || agentCommands.contains(where: { $0.name == name }) { return nil }
        if PromptLibrary.prompt(named: name, projectRoot: workingRootURL) != nil { return nil }
        return name
    }

    /// Names a saved prompt can't take, because a command already answers to them.
    static var builtInSlashNames: Set<String> { Set(slashCommands.map(\.name)) }

    /// The working copy this track's agent reads: its worktree, else the project.
    private var workingRootURL: URL? {
        guard let projectPath else { return nil }
        return URL(fileURLWithPath: trackStore?.tracks.first { $0.branchName == (attachedTrackKey ?? "") }?.workingDirectoryPath ?? projectPath)
    }

    private func performSlashCommand(_ name: String) {
        switch name {
        case "new": startNewConversation()
        case "history": showConversationHistory()
        case "library": onOpenLibrary?()
        case "status": showSessionPopover()
        case _ where agentCommands.contains(where: { $0.name == name }):
            // Into the composer, not run: most take arguments, and the hint says which.
            composer.insertText("/\(name) ")
        default:
            // A saved prompt goes into the composer for the user to read and send (L2).
            if let prompt = PromptLibrary.prompt(named: name, projectRoot: workingRootURL) {
                composer.insertText(prompt.body)
            }
        }
    }

    // MARK: - Transcript rendering

    // MARK: - Blocks near the viewport

    @MainActor private final class TranscriptBlock {
        var entries: [Int]
        /// `var`: a finished command's block becomes part of the group around it (`foldFinishedCommands`).
        var isGroup: Bool
        var finished = false
        var expanded = false
        /// When the work ended, for a group holding a command: a command's line is added as it
        /// starts, so the group's last line would leave out its running time.
        var endedAt: Date?
        let slot = TranscriptSlot()
        init(entries: [Int], isGroup: Bool) { self.entries = entries; self.isGroup = isGroup }
    }

    /// The view for a block, from the entries as they stand now.
    private func buildBlock(_ block: TranscriptBlock) -> NSView {
        guard let entries = runner?.entries else { return NSView() }
        if !block.isGroup, let index = block.entries.first, entries.indices.contains(index) {
            let view = makeEntryView(entries[index])
            setEntryView(view, at: index)
            (view as? BubbleRowView)?.editEnabled = runner?.phase.isBusy != true
            return view
        }
        let first = block.entries.first.flatMap { entries.indices.contains($0) ? entries[$0] : nil }
        let group = WorkGroupView(startedAt: first?.createdAt ?? Date())
        group.failures = { [weak self, weak block] in
            guard let entries = self?.runner?.entries, let block else { return 0 }
            return block.entries.filter { entries.indices.contains($0) && Self.isFailedStep(entries[$0].kind) }.count
        }
        for index in block.entries where entries.indices.contains(index) {
            addLazyLine(entries[index], index: index, to: group)
        }
        if block.finished { group.finish(endingAt: block.endedAt) } else { currentWorkGroup = group }
        group.setExpandedWithoutAnimation(block.expanded)
        group.onToggle = { [weak block] open in block?.expanded = open }
        return group
    }

    /// A line that went wrong: a command that failed, a tool the agent reported failed, a tool
    /// result that's an error. A stopped command didn't fail; the turn ended under it.
    private static func isFailedStep(_ kind: RunTranscriptEntry.Kind) -> Bool {
        switch kind {
        case .agentCommand(let command): if case .failed = command.state { return true } else { return false }
        case .agentTool(let tool): return tool.status == .failed
        case .subagent(let subagent): return subagent.state == .failed
        case .toolResult(_, let isError): return isError
        default: return false
        }
    }

    /// The turn is over: each command it ran, shown on its own while it ran, goes into the
    /// "Worked for…" group with the work around it, folded like the rest. A run of groups and
    /// commands becomes one group, in the first one's place.
    private func foldFinishedCommands() {
        guard let entries = runner?.entries else { return }
        func isCommand(_ block: TranscriptBlock) -> Bool {
            guard !block.isGroup, block.entries.count == 1, entries.indices.contains(block.entries[0]) else { return false }
            switch entries[block.entries[0]].kind {
            case .agentCommand(let command): return !command.isRunning
            case .subagent(let subagent): return !subagent.isRunning
            default: return false
            }
        }
        func foldable(_ block: TranscriptBlock) -> Bool { block.isGroup || isCommand(block) }
        // Every block, not just the turn's since the last message: one steered in mid-turn sits
        // after the commands it followed. Only runs holding a command change.
        var index = 0
        var folded = false
        // On screen, the fold is seen (the owner, 2026-12-08: it hid at once): where each block
        // shows now, played to where it lands once the turn's end has settled (`playFold`).
        let before = view.window != nil ? foldStart() : []
        while index < blocks.count {
            guard foldable(blocks[index]) else { index += 1; continue }
            var end = index
            while end + 1 < blocks.count, foldable(blocks[end + 1]) { end += 1 }
            let run = Array(blocks[index...end])
            if run.contains(where: isCommand) {
                let first = run[0]
                first.entries = run.flatMap(\.entries)
                first.isGroup = true
                first.finished = true
                // The work ran until what follows it began (the answer), commands included.
                first.endedAt = end + 1 < blocks.count ? blocks[end + 1].entries.first.flatMap { entries.indices.contains($0) ? entries[$0].createdAt : nil } : Date()
                for other in run.dropFirst() { other.slot.removeFromSuperview() }
                // A run of one has nothing after it to remove: `(index + 1)...end` is backwards.
                if end > index { blocks.removeSubrange((index + 1)...end) }
                for entry in first.entries { setEntryView(nil, at: entry) }
                if let old = first.slot.content { foldReplaced[ObjectIdentifier(first.slot)] = old }
                first.slot.fill(buildBlock(first))
                folded = true
            }
            index += 1
        }
        guard folded else { return }
        if !before.isEmpty { pendingFold = before }
        transcriptContainer.layoutSubtreeIfNeeded()
        scheduleJumpRailRefresh()
    }

    /// Where the fold's lifted steps move: over the conversation, in its coordinates.
    private final class FoldOverlay: NSView {
        private let topDown: Bool
        init(frame: NSRect, flipped: Bool) {
            topDown = flipped
            super.init(frame: frame)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override var isFlipped: Bool { topDown }
        // Only a picture of a moment: clicks go to the conversation beneath.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// A block as it showed on screen before the fold.
    private struct FoldStart {
        let slot: TranscriptSlot
        /// Where it showed, in the scroll view's coordinates.
        let rect: NSRect
    }

    /// The blocks on screen now, and where.
    private func foldStart() -> [FoldStart] {
        transcriptContainer.layoutSubtreeIfNeeded()
        let visible = transcriptScroll.bounds
        return blocks.compactMap { block in
            let slot = block.slot
            guard slot.isRealized, slot.window != nil, slot.bounds.height > 0 else { return nil }
            let rect = slot.convert(slot.bounds, to: transcriptScroll)
            return rect.intersects(visible) ? FoldStart(slot: slot, rect: rect) : nil
        }
    }

    /// Plays the fold once the turn's end has laid out. Each block still there slides from where
    /// it showed to where it is; the steps folded away, lifted out over the conversation, fade
    /// where they were; the group's line fades in over the step it replaced.
    /// Measured on screen before and after, so the conversation's own scrolling and pinning at
    /// the turn's end can't make it jump.
    private func playFold() {
        let replaced = foldReplaced
        foldReplaced = [:]
        guard let starts = pendingFold else { return }
        pendingFold = nil
        guard view.window != nil else { return }
        view.layoutSubtreeIfNeeded()
        // In the scroll view's own terms, which are top-down.
        let overlay = FoldOverlay(frame: transcriptScroll.frame, flipped: transcriptScroll.isFlipped)
        overlay.wantsLayer = true
        overlay.layer?.masksToBounds = true
        view.addSubview(overlay, positioned: .above, relativeTo: transcriptScroll)
        var lifted: [NSView] = []
        var arriving: [NSView] = []
        // A step folded away fades where it was, over what moves up beneath it; moved, its own
        // layout came apart.
        func lift(_ content: NSView, at rect: NSRect) {
            content.removeFromSuperview()
            content.translatesAutoresizingMaskIntoConstraints = true
            content.frame = rect
            overlay.addSubview(content)
            content.layoutSubtreeIfNeeded()
            lifted.append(content)
        }
        for start in starts {
            let slot = start.slot
            if slot.window == nil {
                guard let content = slot.content else { continue }
                lift(content, at: start.rect)
            } else if let old = replaced[ObjectIdentifier(slot)] {
                lift(old, at: start.rect)
                slot.alphaValue = 0
                arriving.append(slot)
            } else if let superview = slot.superview, let layer = slot.layer ?? { slot.wantsLayer = true; return slot.layer }() {
                // From where it showed, in its own superview's terms, to where it is.
                let was = superview.convert(start.rect, from: transcriptScroll)
                let offset = was.minY - slot.frame.minY
                guard abs(offset) > 0.5 else { continue }
                let move = DS.Motion.spring(DS.Motion.smooth, keyPath: "transform")
                move.fromValue = CATransform3DMakeTranslation(0, offset, 0)
                move.toValue = CATransform3DIdentity
                layer.add(move, forKey: "fold")
            }
        }
        DS.Motion.fade(duration: DS.Motion.presentDuration, {
            for view in lifted { view.animator().alphaValue = 0 }
            for slot in arriving { slot.animator().alphaValue = 1 }
        }, completion: {
            for slot in arriving { slot.alphaValue = 1 }
        })
        // Gone once the moves have settled too.
        DispatchQueue.main.asyncAfter(deadline: .now() + DS.Motion.smooth.duration) { overlay.removeFromSuperview() }
    }

    private func addLazyLine(_ entry: RunTranscriptEntry, index: Int, to group: WorkGroupView) {
        if case .agentTool(let tool) = entry.kind {
            // A read after a read (a search after a search) joins its line.
            if ToolLines.merges(tool.kind), let run = group.trailingRun, run.kind == tool.kind {
                run.indices.append(index)
                group.countStep(at: entry.createdAt)
                if let view = run.view { setEntryView(view, at: index); showTools(in: view) }
                return
            }
            let run = ToolRun(kind: tool.kind, index: index)
            group.addLine(building: { [weak self, run] in
                let view = ToolLineView(run: run)
                run.view = view
                guard let self else { return view }
                view.text.onPathClicked = { [weak self] path in self?.openMentionedFile(path) }
                for index in run.indices { self.setEntryView(view, at: index) }
                self.showTools(in: view)
                return view
            }, released: { [weak self, run] in
                for index in run.indices { self?.setEntryView(nil, at: index) }
                run.view = nil
            }, isStep: true, at: entry.createdAt)
            if ToolLines.merges(tool.kind) { group.trailingRun = run }
            return
        }
        var isStep = false, isThinking = false
        if case .toolCall = entry.kind { isStep = true }
        if case .agentCommand = entry.kind { isStep = true }
        if case .subagent = entry.kind { isStep = true }
        // Reasoning isn't a step: counting it would inflate "3 steps" into "4" for a turn that
        // called three tools, and the count is how someone judges how much the agent did.
        if case .thinking = entry.kind { isThinking = true }
        group.addLine(building: { [weak self] in
            guard let self, let entries = self.runner?.entries, entries.indices.contains(index) else { return NSView() }
            let view = self.makeEntryView(entries[index])
            self.setEntryView(view, at: index)
            return view
        }, released: { [weak self] in self?.setEntryView(nil, at: index) }, isStep: isStep, isThinking: isThinking, at: entry.createdAt)
    }

    /// Each edit's diffs, computed once (a diff runs git): keyed by its entry, with the diffs
    /// they were computed from.
    private var editDiffs: [UUID: (diffs: [AgentToolPresentation.Diff], texts: [(path: String, text: String)])] = [:]

    /// An edit card drawn from its tool; its diff computed off the main thread the first time.
    private func showEdit(_ tool: AgentToolPresentation, entryId: UUID, in card: AgentEditCard) {
        let exists: (String) -> Bool = { [weak self] in self?.mentionedFileExists($0) ?? false }
        if let cached = editDiffs[entryId], cached.diffs == tool.diffs {
            card.show(tool, diffs: cached.texts, exists: exists)
            return
        }
        card.show(tool, diffs: nil, exists: exists)
        guard let root = workingRootURL else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak card] in
            let texts = tool.diffs.map { diff -> (path: String, text: String) in
                let line = tool.locations.first { $0.path == diff.path }?.line
                    ?? (try? String(contentsOf: root.appendingPathComponent(diff.path), encoding: .utf8)).flatMap { AgentEditCard.line(of: diff.newText, in: $0) }
                return (diff.path, AgentEditCard.diffText(diff, startingAt: line, root: root))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.editDiffs[entryId] = (tool.diffs, texts)
                card?.show(tool, diffs: texts, exists: { [weak self] in self?.mentionedFileExists($0) ?? false })
            }
        }
    }

    /// A tool line drawn from its entries as they stand.
    private func showTools(in view: ToolLineView) {
        guard let entries = runner?.entries else { return }
        let tools = view.run.indices.compactMap { index -> AgentToolPresentation? in
            guard entries.indices.contains(index), case .agentTool(let tool) = entries[index].kind else { return nil }
            return tool
        }
        view.show(tools, exists: { [weak self] in self?.mentionedFileExists($0) ?? false })
    }

    private func setEntryView(_ view: NSView?, at index: Int) {
        while entryViews.count <= index { entryViews.append(nil) }
        entryViews[index] = view
    }

    /// A block's likely height before it has ever been laid out, so the scroller is roughly right.
    private func estimatedHeight(of block: TranscriptBlock) -> CGFloat {
        guard let entries = runner?.entries, let index = block.entries.first, entries.indices.contains(index) else { return 24 }
        if block.isGroup { return 22 }
        switch entries[index].kind {
        case .assistantText(let text), .userText(let text), .failure(let text):
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + max(1, $1.count / 80 + 1) }
            return CGFloat(min(lines, 400)) * 20 + 24
        case .proposal, .commandProposal, .permissionRequest, .agentCommand: return 160
        case .checkpoint: return 0
        case .userImage: return 200
        default: return 24
        }
    }

    /// Holds a block's views, or only its height while it's far from the viewport.
    private final class TranscriptSlot: NSView {
        private(set) var content: NSView?
        private lazy var height = heightAnchor.constraint(equalToConstant: 0)
        var isRealized: Bool { content != nil }

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func fill(_ view: NSView) {
            content?.removeFromSuperview()
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            // A card narrower than the column (an edit's diff) ends short of its edge; pinned to
            // both edges, its own cap became the column's, and the conversation narrowed to the
            // card (the owner saw it, 2026-12-06).
            let trailing = view is NarrowerThanColumn
                ? view.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)
                : view.trailingAnchor.constraint(equalTo: trailingAnchor)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
                view.leadingAnchor.constraint(equalTo: leadingAnchor), trailing,
            ])
            height.isActive = false
            content = view
        }

        func empty(keepingHeight value: CGFloat) {
            content?.removeFromSuperview()
            content = nil
            height.constant = value
            height.isActive = true
        }

        /// What an empty slot says to VoiceOver, so the conversation still reads end to end.
        func describe(_ text: String?) {
            setAccessibilityElement(text != nil)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(text)
        }
    }

    private func realize(_ block: TranscriptBlock) {
        guard !block.slot.isRealized else { return }
        block.slot.fill(buildBlock(block))
        block.slot.describe(nil)
    }

    /// Lets a block's views go, keeping its height. Never the open group, a streaming message,
    /// or the message being edited.
    private func release(_ block: TranscriptBlock) {
        guard block.slot.isRealized, block.isGroup ? block.finished : true else { return }
        if block.entries.contains(where: activeStreamIndices.contains) { return }
        if let editingRow, editingRow.isDescendant(of: block.slot) { return }
        let height = block.slot.frame.height
        for index in block.entries { setEntryView(nil, at: index) }
        block.slot.empty(keepingHeight: height)
        block.slot.describe(accessibilityText(for: block))
    }

    private func accessibilityText(for block: TranscriptBlock) -> String? {
        guard let entries = runner?.entries, let index = block.entries.first, entries.indices.contains(index) else { return nil }
        if block.isGroup { return "Worked, \(block.entries.count) lines" }
        switch entries[index].kind {
        case .userText(let text): return "You: " + String(text.prefix(500))
        case .assistantText(let text): return String(text.prefix(500))
        default: return nil
        }
    }

    private func scheduleRealization() {
        guard !realizationScheduled else { return }
        realizationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.realizationScheduled = false
            self.updateRealization()
        }
    }

    /// Builds the blocks within two screens of the viewport and lets go of those beyond four.
    /// A block that grows or shrinks as it's built above the viewport moves the scroll position
    /// by as much, so what's on screen stays still.
    private func updateRealization() {
        guard !blocks.isEmpty else { return }
        let clip = transcriptScroll.contentView
        let visible = clip.bounds
        let screen = max(visible.height, 200)
        let near = visible.insetBy(dx: 0, dy: -2 * screen)
        let far = visible.insetBy(dx: 0, dy: -4 * screen)
        var shift: CGFloat = 0
        for block in blocks {
            let frame = block.slot.convert(block.slot.bounds, to: transcriptContainer)
            if block.slot.isRealized {
                if !frame.intersects(far) { release(block) }
            } else if frame.intersects(near) {
                let before = frame.height
                realize(block)
                block.slot.layoutSubtreeIfNeeded()
                let after = block.slot.fittingSize.height
                if frame.maxY <= visible.minY { shift += after - before }
            }
        }
        if shift != 0 {
            transcriptContainer.layoutSubtreeIfNeeded()
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + shift))
            transcriptScroll.reflectScrolledClipView(clip)
        }
    }

    @objc private func transcriptScrolled() {
        scheduleRealization()
        updateJumpRailCurrent()
        // Back at the bottom by any means (scrolling, a jump, Page Down): following again.
        if !isFollowing, distanceFromBottom() < 24 { isFollowing = true }
        refreshLatestPill()
    }

    @objc private func transcriptResized() {
        guard isFollowing else { return refreshLatestPill() }
        // A streaming reply's growth glides with its own animation; a snap now would cut it
        // short. Once it's done, look again: skipped and not retried, the last growth (a reply
        // settling, a diff drawn) was never followed, and under load the end was left below.
        let wait = streamFollowUntil - CACurrentMediaTime()
        guard wait <= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.02) { [weak self] in self?.transcriptResized() }
            return
        }
        scrollToBottom()
    }

    /// Until when a reply's animated follow is in flight.
    private var streamFollowUntil: CFTimeInterval = 0

    /// Only the user's own scrolling stops following; the transcript's scrolls never do.
    @objc private func userScrolledTranscript() {
        isFollowing = distanceFromBottom() < 24
        refreshLatestPill()
    }

    private func distanceFromBottom() -> CGFloat {
        bottomScrollOrigin() - transcriptScroll.contentView.bounds.origin.y
    }

    /// `m` above the nearest thing on the composer: the queue when it has messages, else the row of
    /// chips (editing, replying, the pills when they're not in the bar), else the composer itself.
    private func placeLatestPill() {
        let chipRow = DS.Spacing.s + 30
        var lift = DS.Spacing.m
        if !queueStrip.isHidden {
            lift += chipRow + queueStrip.fittingSize.height
        } else if !editingChipGlass.isHidden || !pillsDocked {
            lift += chipRow
        }
        if latestPillBottom.constant != -lift { latestPillBottom.constant = -lift }
    }

    private func refreshLatestPill() {
        let show = !isFollowing && distanceFromBottom() > 24
        if show { placeLatestPill() }
        guard latestPill.isHidden == show else { return }
        latestPill.isHidden = !show
        latestPillGlass.isHidden = !show
        if show { DS.Motion.appear(latestPill) }
    }

    /// Back to the latest, and following it.
    private func jumpToLatest() {
        isFollowing = true
        refreshLatestPill()
        let clip = transcriptScroll.contentView
        DS.Motion.animate(DS.Motion.smooth, {
            clip.animator().setBoundsOrigin(NSPoint(x: 0, y: self.bottomScrollOrigin()))
        }, completion: { [weak self] in self?.transcriptScroll.reflectScrolledClipView(clip) })
    }

    /// Room under the pinned message: enough that it can sit at the top of the view with the
    /// reply below. It shrinks as the reply grows; at none, the reply's end is the bottom, and
    /// following it scrolls with the reply.
    private func updatePinRoom() {
        let base = Self.transcriptBottomInset
        guard let pinnedEntry, let top = blockTop(ofEntry: pinnedEntry) else {
            if transcriptStack.edgeInsets.bottom != base { transcriptStack.edgeInsets.bottom = base; transcriptContainer.layoutSubtreeIfNeeded() }
            return
        }
        let insets = transcriptScroll.contentInsets
        let visible = transcriptScroll.contentView.bounds.height - insets.top - insets.bottom
        let contentEnd = transcriptContainer.bounds.height - transcriptStack.edgeInsets.bottom + base
        let room = max(0, visible - (contentEnd - top) - DS.Spacing.m)
        guard abs(transcriptStack.edgeInsets.bottom - (base + room)) > 0.5 else { return }
        transcriptStack.edgeInsets.bottom = base + room
        transcriptContainer.layoutSubtreeIfNeeded()
    }

    /// The transcript's blocks, one a line: "group N" (its entries), or the one entry's kind.
    var blocksForTesting: [String] {
        guard let entries = runner?.entries else { return [] }
        return blocks.map { block in
            if block.isGroup { return "group \(block.entries.count)" }
            guard let index = block.entries.first, entries.indices.contains(index) else { return "?" }
            switch entries[index].kind {
            case .userText: return "user"
            case .userImage: return "image"
            case .question(let q): return q.outcome == nil ? "question" : "question settled"
            case .meta: return "meta"
            case .assistantText: return "text"
            case .agentCommand(let command): return command.isRunning ? "command running" : "command"
            default: return "other"
            }
        }
    }

    var scrollStateForTesting: String {
        "following \(isFollowing) pill \(!latestPill.isHidden) room \(Int(transcriptStack.edgeInsets.bottom - Self.transcriptBottomInset)) fromBottom \(Int(distanceFromBottom()))"
            + (pinnedEntry.flatMap { blockTop(ofEntry: $0) }.map { " pinnedAt \(Int($0 - transcriptScroll.contentView.bounds.origin.y - transcriptScroll.contentInsets.top))" } ?? "")
    }

    var conversationTitleForTesting: String { conversationTitle.stringValue }
    /// Opens the newest report card's details (/context, /usage).
    func toggleReportDetailsForTesting() {
        func cards(in view: NSView) -> [AgentReportCard] { ((view as? AgentReportCard).map { [$0] } ?? []) + view.subviews.flatMap(cards) }
        cards(in: view).last?.toggleDetails()
    }
    func showStatusForTesting() { performSlashCommand("status") }
    /// Toggles the newest report card's details and logs, each 8 ms for half a second, the card's
    /// top on screen and the scroll position: what moves when it opens.
    func traceReportToggleForTesting(log: @escaping @MainActor (String) -> Void) {
        func cards(in view: NSView) -> [AgentReportCard] { ((view as? AgentReportCard).map { [$0] } ?? []) + view.subviews.flatMap(cards) }
        guard let card = cards(in: view).last else { return log("no card") }
        let start = Date()
        final class Lines { var all: [String] = [] }
        let lines = Lines()
        let sample = { [weak self, weak card] in
            guard let self, let card else { return }
            let top = card.convert(NSPoint(x: 0, y: card.isFlipped ? 0 : card.bounds.height), to: nil).y
            lines.all.append(String(format: "%3.0fms top %.1f scroll %.1f height %.1f room %.0f", Date().timeIntervalSince(start) * 1000, top, self.transcriptScroll.contentView.bounds.origin.y, card.frame.height, self.transcriptStack.edgeInsets.bottom))
        }
        sample()
        card.toggleDetails()
        sample()
        func next() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) {
                MainActor.assumeIsolated {
                    sample()
                    if Date().timeIntervalSince(start) > 0.5 { log(lines.all.joined(separator: "\n")) } else { next() }
                }
            }
        }
        next()
    }

    /// The transcript column's width and the container's: a card must never narrow the column.
    var columnWidthForTesting: String {
        "column \(Int(transcriptStack.frame.width)) of \(Int(transcriptContainer.frame.width))"
    }
    func scrollTranscriptUpForTesting(_ by: CGFloat) {
        let clip = transcriptScroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(-transcriptScroll.contentInsets.top, clip.bounds.origin.y - by)))
        transcriptScroll.reflectScrolledClipView(clip)
        userScrolledTranscript()
    }
    func jumpToLatestForTesting() { jumpToLatest() }
    /// What new content does to the scroll position: follows, or (not following) leaves it.
    func contentArrivedForTesting() { scrollToBottom() }
    var scrollOriginForTesting: CGFloat { transcriptScroll.contentView.bounds.origin.y }

    /// Tests: blocks in the conversation, how many hold views, and live entry views.
    var transcriptStats: (blocks: Int, realized: Int, entryViews: Int) {
        (blocks.count, blocks.filter { $0.slot.isRealized }.count, entryViews.compactMap { $0 }.count)
    }
    /// Tests: the transcript's scroll view.
    var transcriptScrollView: NSScrollView { transcriptScroll }

    private func renderFull() {
        // Pending flushes index into the entry list being replaced. Carrying them across a
        // track switch or a reset made the next flush call setBody(streaming:) against a
        // different conversation's entries — stripping markdown, code blocks, and file links
        // off an unrelated finished message.
        pendingOtherUpdates = []
        activeStreamIndices = []
        stopRevealing()
        // A conversation opens at its end, following, with nothing pinned.
        pinnedEntry = nil
        isFollowing = true
        transcriptStack.edgeInsets.bottom = Self.transcriptBottomInset
        transcriptStack.arrangedSubviews.forEach {
            transcriptStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        transcriptPages = []
        entryViews.removeAll()
        blocks.removeAll()
        currentWorkGroup = nil
        // Blocks for the whole conversation, views only for its end (about three screens): the
        // rest are built as they're scrolled to. A long history used to be built entire.
        let entries = runner?.entries ?? []
        for (index, entry) in entries.enumerated() {
            appendRendered(entry, index: index, realize: false)
        }
        // The last group finished at its own last line: this is the rehydration path.
        if let last = blocks.last, last.isGroup { last.finished = true }
        let budget = max(transcriptScroll.contentView.bounds.height, 400) * 3
        var built: CGFloat = 0
        for block in blocks.reversed() {
            if built < budget {
                realize(block)
                block.slot.layoutSubtreeIfNeeded()
                built += block.slot.fittingSize.height
            } else {
                block.slot.empty(keepingHeight: estimatedHeight(of: block))
                block.slot.describe(accessibilityText(for: block))
            }
        }
        currentWorkGroup = nil
        fadeBeforeCompaction(animated: false)
        refreshEmptyState()
        updateSendButton()
        scrollToBottom()
        scheduleJumpRailRefresh()
    }

    /// What came before the last compaction, faded: still there to read, but the agent works
    /// from its summary now, not from it (the owner, 2026-12-08).
    static let compactedAlpha: CGFloat = 0.55

    private func fadeBeforeCompaction(animated: Bool) {
        guard let entries = runner?.entries else { return }
        let last = entries.lastIndex { if case .agentCompaction(let c) = $0.kind { return !c.isRunning } else { return false } }
        for block in blocks {
            let target: CGFloat = last.map { cut in block.entries.first.map { $0 < cut } ?? false } == true ? Self.compactedAlpha : 1
            guard block.slot.alphaValue != target else { continue }
            if animated {
                DS.Motion.fade(duration: DS.Motion.recedeDuration) { block.slot.animator().alphaValue = target }
            } else {
                block.slot.alphaValue = target
            }
        }
    }

    var fadedBlocksForTesting: Int { blocks.filter { $0.slot.alphaValue < 1 }.count }

    private func appendEntryView(at index: Int) {
        guard let entries = runner?.entries, entries.indices.contains(index) else { return }
        guard blocks.last.map({ ($0.entries.last ?? -1) + 1 == index }) ?? (index == 0) else {
            // Out of sync with the runner (shouldn't happen outside a bug) — safest recovery is
            // a full rebuild rather than rendering into the wrong position.
            renderFull()
            return
        }
        let entry = entries[index]
        let startedBlock = appendRendered(entry, index: index, realize: true)
        emptyState.isHidden = true
        // Only live appends animate — `renderFull` (reattach, track switch) lays the whole
        // history out instantly rather than replaying every arrival. A line that joined an
        // existing group animates the group's header count, not itself.
        if let startedBlock { animateIn(startedBlock.slot) }
        scheduleRealization()
    }

    /// One entry into its block: tool lines, results and reasoning join the open "Worked…"
    /// group (ChatGPT-style: the activity collapsed behind a header counting steps and time);
    /// anything else closes it and starts a block of its own. Returns the block if one started.
    @discardableResult
    private func appendRendered(_ entry: RunTranscriptEntry, index: Int, realize shouldRealize: Bool) -> TranscriptBlock? {
        let isToolLine: Bool
        switch entry.kind {
        // Reasoning belongs in the group for the same reason tool lines do: it is the underlying
        // work, and the group is what keeps it out of the way until asked for.
        case .toolCall, .toolResult, .thinking: isToolLine = true
        // A command shows on its own while it runs; one that's finished (a conversation opened
        // again, say) is a line in the work it was part of.
        case .agentCommand(let command): isToolLine = !command.isRunning
        // A subagent too: on its own while it works, a line in the group once it's done.
        case .subagent(let subagent): isToolLine = !subagent.isRunning
        // An edit with its diff is a card of its own; any other tool is a line in the group.
        case .agentTool(let tool): isToolLine = tool.diffs.isEmpty
        default: isToolLine = false
        }
        setEntryView(nil, at: index)
        if isToolLine, let open = blocks.last, open.isGroup, !open.finished {
            open.entries.append(index)
            if open.slot.isRealized, let group = open.slot.content as? WorkGroupView { addLazyLine(entry, index: index, to: group) }
            return nil
        }
        if let open = blocks.last, open.isGroup, !open.finished {
            open.finished = true
            // A group holding a command ran until this entry began (a command's line is added
            // as it starts).
            if let entries = runner?.entries, open.entries.contains(where: { entries.indices.contains($0) && { if case .agentCommand = entries[$0].kind { return true } else { return false } }($0) }) {
                open.endedAt = entry.createdAt
            }
            (open.slot.content as? WorkGroupView)?.finish(endingAt: open.endedAt)
            currentWorkGroup = nil
        }
        let block = TranscriptBlock(entries: [index], isGroup: isToolLine)
        blocks.append(block)
        addBlock(block.slot, topSpacing: index == 0 ? 0 : Self.spacing(before: entry.kind))
        if shouldRealize { realize(block) }
        return block
    }

    /// The standard arrival (see `DS.Motion`) over the block's settled Auto Layout position.
    private func animateIn(_ view: NSView) {
        transcriptContainer.layoutSubtreeIfNeeded()
        DS.Motion.appear(view)
    }

    private func updateEntryView(at index: Int) {
        guard let entries = runner?.entries, entries.indices.contains(index), entryViews.indices.contains(index) else { return }
        let entry = entries[index]
        switch entry.kind {
        case .assistantText(let text):
            // One flush per tick, not one per token — see scheduleStreamFlush. The growth *and*
            // the scroll ride the same animation group: the old code animated the bubble but
            // snapped the scroll instantly on every token, so the view yanked downward against
            // its own growth animation — that fight was most of the jitter.
            let text = pacers[index]?.visible ?? text
            let clip = transcriptScroll.contentView
            // Only follow the stream while following (step 6); never yank someone who scrolled up
            // to read.
            let wasAtBottom = isFollowing
            if let rich = entryViews[index] as? RichMessageView, rich.isStreaming {
                guard rich.stream(text) else { return }
            } else {
                guard let bubble = (entryViews[index] as? BubbleRowView)?.bubble else { return }
                if streamGainedBlock(at: index, text), let block = blocks.first(where: { $0.entries.contains(index) }), !block.isGroup, block.slot.isRealized {
                    // Its first diagram, table or picture is finished: the reply is drawn as
                    // its prose and blocks from here on; the blocks fade in (no crossfade of the
                    // whole: it left a ghost of the message as the transcript scrolled).
                    block.slot.fill(buildBlock(block))
                } else {
                    // Text that fits the bubble's lines as they are changes nothing around it:
                    // the bubble redraws, and the transcript isn't laid out (D6: it was, on
                    // every flush).
                    let sizeBefore = bubble.bodySize
                    bubble.setBody(text, streaming: true)
                    guard bubble.bodySize != sizeBefore else { return }
                }
            }
            // The growth is laid out at once; only the scroll that follows it glides. Laid out
            // inside the animation, a row grew a line while its bubble kept its old height for
            // two frames, sitting at the row's foot: the reply jumped down a line and back with
            // every line it gained (StreamProbe: 15 a reply; none laid out at once).
            transcriptContainer.layoutSubtreeIfNeeded()
            if wasAtBottom {
                // The room under a pinned message shrinks as the reply grows: it stays put.
                updatePinRoom()
                streamFollowUntil = CACurrentMediaTime() + 0.35
                let target = NSPoint(x: 0, y: bottomScrollOrigin())
                if clip.bounds.origin != target {
                    DS.Motion.animate(DS.Motion.snappy) { clip.animator().setBoundsOrigin(target) }
                }
            }
            if wasAtBottom { transcriptScroll.reflectScrolledClipView(clip) }
            return  // scrollToBottom below would snap; the animated follow above replaces it.
        case .proposal(let presentation):
            guard let card = entryViews[index] as? ProposedEditView else { return }
            // Three ways a proposal card changes after it appears: another fragment of a
            // streaming preview arrived, the preview became a real validated proposal, or a
            // decision was made about one.
            card.update(edit: presentation.edit, diffText: presentation.diffText, isStreaming: presentation.isStreaming)
            if let resolution = presentation.resolution {
                let label = resolution.label
                card.showResolution(label.text, color: Self.color(for: label.color))
            } else if !presentation.isStreaming {
                let proposalId = entry.id
                card.onApply = { [weak self] in self?.runner?.resolve(proposalId: proposalId, decision: .apply) }
                card.onReject = { [weak self] in self?.runner?.resolve(proposalId: proposalId, decision: .reject) }
                card.wholeFileDiff = wholeFileDiffProvider(for: presentation.edit)
                card.enableDecision()
            }
        case .commandProposal(let presentation):
            guard let card = entryViews[index] as? CommandProposalView, let resolution = presentation.resolution else { return }
            showCommandResolution(card, presentation.command, resolution)
        case .subagent(let subagent):
            (entryViews[index] as? SubagentCardView)?.update(subagent)
        case .agentCompaction(let compaction):
            (entryViews[index] as? CompactionDividerView)?.update(compaction)
            if !compaction.isRunning { fadeBeforeCompaction(animated: true) }
        case .agentCommand(let presentation):
            guard let card = entryViews[index] as? CommandProposalView else { return }
            let clip = transcriptScroll.contentView
            let wasAtBottom = isFollowing
            card.update(presentation)
            // Output arrives many times a second: follow it only for someone already at the end.
            guard wasAtBottom else { return }
        case .thinking(let text):
            guard let label = entryViews[index] as? NSTextField else { return }
            label.stringValue = Self.condensedThinking(text)
        case .permissionRequest(let presentation):
            if let chosen = presentation.chosenOptionName { (entryViews[index] as? PermissionRequestView)?.showChoice(chosen) }
        case .question(let question):
            if let ended = question.outcomeText { (entryViews[index] as? QuestionCardView)?.show(ended) }
        case .agentTool(let tool):
            // Its status, title or files changed (ACP tool_call_update): its line, which may be
            // a run's, or its card is drawn again.
            if let view = entryViews[index] as? ToolLineView { showTools(in: view) }
            if let card = entryViews[index] as? AgentEditCard { showEdit(tool, entryId: entry.id, in: card) }
        case .toolCall(let name, let summary):
            // An outside agent reports a tool's result on its own line (ACP tool_call_update).
            (entryViews[index] as? LinkedTextLine)?.configure(
                text: "→ \(name)\(summary)", font: DS.Text.caption(), color: .secondaryLabelColor,
                existingPath: { [weak self] path in self?.mentionedFileExists(path) ?? false }
            )
        case .meta(let text):
            // Checkpoint markers are rewritten once the agent describes what it did, so a meta
            // line is not write-once. Without this the data updated and the label didn't: Review
            // showed the agent's summary while the transcript still showed the request that
            // prompted it, and the two disagreed until the next full rebuild.
            (entryViews[index] as? NSTextField)?.stringValue = text
        default:
            break // Everything else is written once and never revised.
        }
        scrollToBottom()
    }

    private func streamingRichMessage(_ text: String) -> RichMessageView {
        RichMessageView(streaming: text, image: { [weak self] in self?.projectImage($0) }, codeColumns: Self.codeColumns,
                        bubble: { [weak self] part in self?.receivedBubble(part) ?? NSView() },
                        bubbleIn: { ($0 as? BubbleRowView)?.bubble }, maxWidth: 620)
    }

    /// The bubble a streaming reply's text goes into: the reply's own, or the live one after the
    /// last block of a reply drawing rich blocks.
    private func streamingBubble(at index: Int) -> TextBlockView? {
        if let rich = entryViews[safe: index] as? RichMessageView { return rich.liveBubble }
        return (entryViews[safe: index] as? BubbleRowView)?.bubble
    }

    /// The finished part of a streaming reply holds a rich block for the first time: from here on
    /// it's drawn as a `RichMessageView`. Only text finished since the last look is looked at.
    private func streamGainedBlock(at index: Int, _ text: String) -> Bool {
        let scanned = richScanned[index] ?? 0
        let finished = MarkdownRenderer.finishedBlocksEnd(in: text, from: scanned)
        guard finished > scanned else { return false }
        richScanned[index] = finished
        return RichBlocks.holdsBlock(RichBlocks.slice(text, scanned, finished), image: { [weak self] in self?.projectImage($0) }, codeColumns: Self.codeColumns)
    }

    /// One `RunTranscriptEntry` → exactly one view. Headers ("You"/"Assistant") aren't a
    /// separate entry — they're drawn as part of the same block as the text they belong to.
    private func receivedBubble(_ text: String) -> NSView {
        let bubble = TextBlockView(style: .received, body: text, maxBubbleWidth: 620, pathResolver: { [weak self] path in self?.mentionedFileExists(path) ?? false })
        // The agent quotes paths back constantly; making those live too means "@" and a
        // plain mention behave the same wherever they appear.
        bubble.onMentionClicked = { [weak self] path in self?.openMentionedFile(path) }
        let row = BubbleRowView(bubble: bubble, alignRight: false)
        // The bubble's text when the reply starts: a streaming reply's view is filled in place.
        row.onReply = { [weak self, weak row] in if let row { self?.beginReply(quoting: row.bubble.plainText) } }
        return row
    }

    /// The message still arriving: the turn's latest entry while the agent works, or one the
    /// stream is flushing into.
    private func isStreaming(_ entry: RunTranscriptEntry) -> Bool {
        guard let runner, let index = runner.entries.lastIndex(where: { $0.id == entry.id }) else { return false }
        return activeStreamIndices.contains(index) || (runner.phase.isBusy && index == runner.entries.count - 1)
    }

    /// An image the agent wrote into the track's folder, by the path it gave.
    private func projectImage(_ path: String) -> URL? {
        guard let projectPath else { return nil }
        let root = URL(fileURLWithPath: trackStore?.tracks.first { $0.branchName == (attachedTrackKey ?? "") }?.workingDirectoryPath ?? projectPath).standardizedFileURL
        let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/"), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func makeEntryView(_ entry: RunTranscriptEntry) -> NSView {
        switch entry.kind {
        case .meta(let text):
            return makeLabel(text, font: DS.Text.body(), color: .tertiaryLabelColor)
        case .permissionRequest(let presentation):
            // An outside agent asking before it acts: its own options, its own words (RFC D3).
            let card = PermissionRequestView(presentation: presentation)
            let entryId = entry.id
            card.onChoose = { [weak self] optionId in self?.runner?.answerPermission(proposalId: entryId, optionId: optionId) }
            return card
        case .question(let question):
            // The agent asking you something (AskUserQuestion): answered on the card.
            let card = QuestionCardView(question: question)
            let entryId = entry.id
            card.onAnswer = { [weak self] answers in (self?.runner as? ACPHarness)?.answerQuestion(entryId: entryId, answers: answers) }
            return card
        case .compaction(let text):
            // A meta line, with Undo while the compaction can still be undone
            // (SIDE_RFC_HERON_EFFICIENCY.md, D4). Undo rebuilds the transcript, so the line goes.
            let line = CompactionLineView(text: text, canUndo: runner?.canUndoCompaction ?? false)
            line.onUndo = { [weak self] in
                guard let self, let runner = self.runner, runner.undoCompaction() else { return }
                self.renderFull()
                self.refreshSessionPill()
            }
            return line
        case .checkpoint:
            // Not in the conversation (the owner, 2026-12-08: they take up space): each turn's
            // changes are under its message in the outline, and in Review. A block of no height
            // keeps the entries and blocks in step.
            return CheckpointPlaceholder()
        case .userImage(let data):
            return ImageBubbleRowView(imageData: data, alignRight: true)
        case .userText(let text):
            // iMessage-shaped: sent messages are solid-accent bubbles hugging their own content
            // against the trailing edge; no "You" header — the side and color carry that.
            let bubble = TextBlockView(style: .sent, body: text, maxBubbleWidth: 460, pathResolver: { [weak self] path in self?.mentionedFileExists(path) ?? false })
            bubble.onMentionClicked = { [weak self] path in self?.openMentionedFile(path) }
            let row = BubbleRowView(bubble: bubble, alignRight: true)
            row.onReply = { [weak self, weak row] in if let row { self?.beginReply(quoting: row.bubble.plainText) } }
            // Only a message that came from a persisted turn can be edited — a locally-rendered
            // notice has nothing in the session to fork at.
            if let turnId = entry.sourceTurnId {
                row.onEdit = { [weak self, weak row] in
                    guard let self, let row else { return }
                    self.beginEditingMessage(turnId: turnId, row: row)
                }
            }
            return row
        case .assistantText(let text):
            // Claude Code's /context and /usage, as cards: they come whole, in one chunk.
            switch AgentReport.parse(text) {
            case .context(let report)?: return ContextReportCard(report)
            case .usage(let report)?: return UsageReportCard(report)
            case nil: break
            }
            // A message holding a diagram, a table or a picture draws them (rich blocks); one
            // still arriving draws each as soon as it's finished.
            if isStreaming(entry) {
                let index = runner?.entries.lastIndex(where: { $0.id == entry.id })
                let visible = index.flatMap { pacers[$0]?.visible } ?? text
                if RichMessageView.streamedTextHoldsBlock(visible, image: { [weak self] in self?.projectImage($0) }, codeColumns: Self.codeColumns) {
                    return streamingRichMessage(visible)
                }
            } else if RichBlocks.mayContainBlocks(text) {
                let segments = RichBlocks.segments(text, image: { [weak self] path in self?.projectImage(path) }, codeColumns: Self.codeColumns)
                if segments.contains(where: { if case .block = $0 { return true } else { return false } }) {
                    return RichMessageView(segments: segments, bubble: { [weak self] part in self?.receivedBubble(part) ?? NSView() }, maxWidth: 620)
                }
            }
            return receivedBubble(text)
        case .thinking(let text):
            // Italic and dimmer than a tool line: it reads as the model's aside rather than as
            // something it did. Wrapping, because reasoning is prose and truncating it mid-clause
            // would leave a line that says less than nothing.
            let label = makeLabel(Self.condensedThinking(text), font: DS.Text.caption(), color: .tertiaryLabelColor)
            label.font = NSFontManager.shared.convert(DS.Text.caption(), toHaveTrait: .italicFontMask)
            return label
        case .agentTool(let tool) where !tool.diffs.isEmpty:
            let card = AgentEditCard()
            card.header.onPathClicked = { [weak self] path in self?.openMentionedFile(path) }
            showEdit(tool, entryId: entry.id, in: card)
            return card
        case .agentTool(let tool):
            // Built by its group (`addLazyLine`), which joins runs; this is a line on its own.
            let view = ToolLineView(run: ToolRun(kind: tool.kind, index: runner?.entries.lastIndex { $0.id == entry.id } ?? 0))
            view.text.onPathClicked = { [weak self] path in self?.openMentionedFile(path) }
            view.show([tool], exists: { [weak self] in self?.mentionedFileExists($0) ?? false })
            return view
        case .toolCall(let name, let summary):
            // System text, not terminal output — and its paths are live.
            return makeToolLine("→ \(name)\(summary)", color: .secondaryLabelColor)
        case .toolResult(let text, let isError):
            return makeToolLine(text, color: isError ? .systemOrange : .secondaryLabelColor)
        case .failure(let text):
            let bubble = TextBlockView(style: .error, body: text, maxBubbleWidth: 620)
            return BubbleRowView(bubble: bubble, alignRight: false)
        case .proposal(let presentation):
            let card = ProposedEditView(edit: presentation.edit, diffText: presentation.diffText, isStreaming: presentation.isStreaming)
            if presentation.isStreaming {
                // Nothing to wire up: the buttons are hidden until the arguments land.
            } else if let resolution = presentation.resolution {
                let label = resolution.label
                card.showResolution(label.text, color: Self.color(for: label.color))
            } else {
                let proposalId = entry.id
                card.onApply = { [weak self] in self?.runner?.resolve(proposalId: proposalId, decision: .apply) }
                card.onReject = { [weak self] in self?.runner?.resolve(proposalId: proposalId, decision: .reject) }
                card.wholeFileDiff = wholeFileDiffProvider(for: presentation.edit)
            }
            return card
        case .agentCommand(let presentation):
            return CommandProposalView(agentCommand: presentation)
        case .subagent(let subagent):
            return SubagentCardView(subagent: subagent)
        case .agentCompaction(let compaction):
            return CompactionDividerView(compaction: compaction)
        case .commandProposal(let presentation):
            let card = CommandProposalView(command: presentation.command)
            if let resolution = presentation.resolution {
                showCommandResolution(card, presentation.command, resolution)
            } else {
                let proposalId = entry.id
                card.onApply = { [weak self] in self?.runner?.resolve(proposalId: proposalId, decision: .apply) }
                card.onReject = { [weak self] in self?.runner?.resolve(proposalId: proposalId, decision: .reject) }
            }
            return card
        }
    }

    /// The whole file with the proposal's changes, computed off-main from the proposal's own
    /// base and proposed content (held until it's resolved).
    private func wholeFileDiffProvider(for edit: ProposedEdit) -> ((@escaping @MainActor (String) -> Void) -> Void)? {
        guard !edit.proposedContent.isEmpty || edit.isNewFile, let projectPath else { return nil }
        let base = edit.baseContent, proposed = edit.proposedContent
        let root = URL(fileURLWithPath: projectPath)
        return { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                let full = GitDiffComputer.unifiedDiffText(original: base, proposed: proposed, projectRoot: root, contextLines: 1_000_000)
                DispatchQueue.main.async { completion(full) }
            }
        }
    }

    private func showCommandResolution(_ card: CommandProposalView, _ command: ProposedCommand, _ resolution: CommandPresentation.Resolution) {
        switch resolution {
        case .executed(let output) where command.fetchURL != nil:
            // A fetched page isn't terminal output: a short preview, no terminal to open.
            let preview = output.isEmpty ? "(no content)" : String(output.prefix(300))
            card.showResolution("Fetched: \(preview)", color: DS.Color.statusVerified)
        case .executed(let output):
            // The terminal's tail, in place (§5.1): what it printed, and the way to its terminal.
            card.showResolution("Ran", color: DS.Color.statusVerified)
            card.showOutputTail(output, onOpenInRun: { [weak self] in self?.onOpenRunRequested?() })
        case .rejected:
            card.showResolution("Rejected", color: .secondaryLabelColor)
        }
    }

    private static func spacing(before kind: RunTranscriptEntry.Kind) -> CGFloat {
        switch kind {
        case .checkpoint: return 0
        case .meta, .compaction, .userText, .userImage, .assistantText, .proposal, .commandProposal, .permissionRequest, .question, .agentCommand, .subagent: return 8
        case .agentCompaction: return 16
        case .toolCall, .agentTool, .toolResult, .failure, .thinking: return 4
        }
    }

    private static func color(for semantic: ProposalPresentation.ResolutionColor) -> NSColor {
        switch semantic {
        case .success: return .systemGreen
        case .neutral: return .secondaryLabelColor
        case .warning: return .systemOrange
        case .failure: return .systemRed
        }
    }

    /// Rendered directly into the transcript, with no runner behind it — only reachable when no
    /// project is open at all, since `configure` is always called before this stage is visible
    /// once a project exists.
    private func appendLocalNotice(_ text: String) {
        addBlock(makeLabel(text, font: DS.Text.body(), color: .tertiaryLabelColor), topSpacing: transcriptPages.isEmpty ? 0 : 8)
    }

    /// A tool-activity line whose file paths are clickable.
    ///
    /// These lines are where the agent says what it *did* — "→ read_file path: src/x.ts" — so
    /// the path in them is the most obviously clickable thing in the transcript, and it wasn't.
    /// Bubbles already linkify paths; this brings the same treatment to the lines inside a
    /// Worked group.
    private func makeToolLine(_ text: String, color: NSColor) -> NSView {
        let view = LinkedTextLine()
        view.configure(
            text: text, font: DS.Text.caption(), color: color,
            existingPath: { [weak self] path in self?.mentionedFileExists(path) ?? false }
        )
        view.onPathClicked = { [weak self] path in self?.openMentionedFile(path) }
        return view
    }

    /// Reasoning, trimmed to something a collapsed group can hold.
    ///
    /// Claude 4 and later already return *summarized* thinking, so this is a bound rather than a
    /// summarizer — but a bound is still needed: a local model asked to reason hard will happily
    /// produce twenty thousand characters, and an unbounded label inside a scroll view inside a
    /// group is how a transcript starts dropping frames on every token.
    private static let maxThinkingCharacters = 2_000

    static func condensedThinking(_ text: String) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxThinkingCharacters else { return collapsed }
        // The tail, not the head: reasoning ends where it concluded, and the conclusion is the
        // part worth reading.
        return "…" + String(collapsed.suffix(maxThinkingCharacters))
    }

    private func makeLabel(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func addBlock(_ view: NSView, topSpacing: CGFloat? = nil) {
        let page: NSStackView
        if let last = transcriptPages.last, last.arrangedSubviews.count < Self.blocksPerPage {
            page = last
            if let topSpacing, let previous = page.arrangedSubviews.last { page.setCustomSpacing(topSpacing, after: previous) }
        } else {
            page = NSStackView()
            page.orientation = .vertical
            page.alignment = .leading
            page.spacing = transcriptStack.spacing
            page.translatesAutoresizingMaskIntoConstraints = false
            if let topSpacing, let previous = transcriptPages.last { transcriptStack.setCustomSpacing(topSpacing, after: previous) }
            transcriptStack.addArrangedSubview(page)
            page.widthAnchor.constraint(equalTo: transcriptStack.widthAnchor, constant: -(transcriptStack.edgeInsets.left + transcriptStack.edgeInsets.right)).isActive = true
            transcriptPages.append(page)
        }
        page.addArrangedSubview(view)
        // Full-width blocks: wrapping labels need a definite width to compute their height, and
        // diff cards should span the transcript rather than hug their content.
        view.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
        scrollToBottom()
    }

    /// Applies at most one streamed-text update per ~50ms — comfortably faster than the eye
    /// needs, comfortably slower than tokens arrive, and long enough for each growth animation
    /// to actually play. Also caps markdown re-parsing at 20/s instead of per-token.
    private func scheduleStreamFlush() {
        guard !streamFlushScheduled else { return }
        streamFlushScheduled = true
        // Captured so a flush scheduled before a track switch can't apply to the runner that
        // replaced it.
        let scheduledFor = runner
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
            guard let self else { return }
            self.streamFlushScheduled = false
            guard self.runner === scheduledFor else { return }
            let indices = self.pendingOtherUpdates
            self.pendingOtherUpdates = []
            for index in indices.sorted() { self.updateEntryView(at: index) }
        }
    }

    private func startRevealing() {
        guard revealLink == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(revealFrame(_:)))
        link.add(to: .main, forMode: .common)
        revealLink = link
        lastRevealFrame = nil
    }

    private func stopRevealing() {
        revealLink?.invalidate()
        revealLink = nil
        pacers = [:]
        richScanned = [:]
        settleWhenRevealed = false
    }

    /// One frame: each reply behind its text shows a share of the rest; blocks fading in step.
    @objc private func revealFrame(_ link: CADisplayLink) {
        let started = CACurrentMediaTime()
        let continued = lastRevealFrame != nil
        let elapsed = lastRevealFrame.map { min(link.timestamp - $0, 0.1) } ?? link.duration
        lastRevealFrame = link.timestamp
        var fading = false
        for index in pacers.keys.sorted() {
            guard var pacer = pacers[index] else { continue }
            if pacer.advance(by: elapsed) {
                pacers[index] = pacer
                updateEntryView(at: index)
            } else if let bubble = streamingBubble(at: index), bubble.isFading {
                bubble.stepFade()
            }
            if let bubble = streamingBubble(at: index), bubble.isFading { fading = true }
        }
        if StreamProbe.shared.isOn, let index = pacers.keys.max(), let shown = pacers[index]?.shown {
            StreamProbe.shared.frame(time: link.timestamp, target: link.targetTimestamp, interval: link.duration, shown: shown,
                                     work: CACurrentMediaTime() - started, continued: continued)
            // Where layout puts it (an animation in flight shows it on its way there).
            if let bubble = streamingBubble(at: index), let window = view.window, let contentHeight = window.contentView?.bounds.height {
                let frame = bubble.convert(bubble.bounds, to: nil)
                StreamProbe.shared.bubble(time: link.timestamp, top: contentHeight - frame.maxY, height: frame.height,
                                          scroll: transcriptScroll.contentView.bounds.origin.y)
            }
        }
        guard pacers.allSatisfy({ $0.value.isCaughtUp }), !fading else { return }
        revealLink?.invalidate()
        revealLink = nil
        if settleWhenRevealed {
            settleWhenRevealed = false
            finalizeStreamedBubbles()
        }
    }

    /// Every reply's text shown now: something structural follows it.
    private func revealAllStreamedText() {
        for index in pacers.keys.sorted() where pacers[index]?.isCaughtUp == false {
            pacers[index]?.revealAll()
            updateEntryView(at: index)
        }
        if settleWhenRevealed {
            settleWhenRevealed = false
            finalizeStreamedBubbles()
        }
    }

    /// Settles streamed messages once they stop changing: the whole message drawn as it was
    /// streamed (block by block), and its rich blocks (diagrams, tables, images) drawn.
    private func finalizeStreamedBubbles() {
        let indices = activeStreamIndices
        activeStreamIndices = []
        pacers = [:]
        richScanned = [:]
        settleWhenRevealed = false
        guard let entries = runner?.entries else { return }
        var settled = indices
        // A message that arrived whole is never flushed: it's settled here too.
        if runner?.phase.isBusy != true, let last = entries.indices.last(where: { if case .assistantText = entries[$0].kind { return true } else { return false } }) {
            settled.insert(last)
        }
        for index in settled {
            guard entries.indices.contains(index), entryViews.indices.contains(index),
                  case .assistantText(let text) = entries[index].kind else { continue }
            // Its blocks were drawn as they finished: the rest settles in place.
            if let rich = entryViews[index] as? RichMessageView, rich.isStreaming {
                rich.finishStreaming(text)
                continue
            }
            guard let bubble = (entryViews[index] as? BubbleRowView)?.bubble else { continue }
            // Rich blocks: the message is built again, its blocks drawn.
            if RichBlocks.mayContainBlocks(text), RichBlocks.segments(text, image: { [weak self] in self?.projectImage($0) }, codeColumns: Self.codeColumns).contains(where: { if case .block = $0 { return true } else { return false } }),
               let block = blocks.first(where: { $0.entries.contains(index) }), !block.isGroup, block.slot.isRealized {
                // The streamed text becomes its drawn blocks: one crossfade, not a cut.
                DS.Motion.crossfade(block.slot, duration: DS.Motion.presentDuration)
                block.slot.fill(buildBlock(block))
                continue
            }
            if indices.contains(index) { bubble.setBody(text) }
        }
        if !settled.isEmpty { transcriptContainer.layoutSubtreeIfNeeded() }
    }

    private func scrollToBottom() {
        // After the next layout pass, so the newly added block's height is already accounted
        // for — scrolling before layout lands short of the real bottom. Once per turn of the run
        // loop however many updates asked for it: each one lays out the transcript.
        // Not following (the user scrolled up to read): nothing moves; the pill says there's more.
        guard isFollowing else { return refreshLatestPill() }
        guard !scrollToBottomScheduled else { return }
        scrollToBottomScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollToBottomScheduled = false
            // Asked for before the user scrolled up, it runs after: still following?
            guard self.isFollowing else { return self.refreshLatestPill() }
            self.transcriptContainer.layoutSubtreeIfNeeded()
            self.updatePinRoom()
            // `+ contentInsets.bottom` is load-bearing, and its absence was a shipping bug: the
            // composer floats *over* the transcript, so the real bottom is the content height
            // plus the inset reserving room for it. Without the inset this scrolled to a bottom
            // short by exactly the composer's height, parking the last block underneath it —
            // and when that block was an edit proposal, its Apply and Reject buttons were
            // covered by the composer and could not be clicked at all. The single most
            // important interaction in the app was unreachable, and no test caught it because
            // every test asserts on the model, not on what the composer happens to overlap.
            // Through the animator, at no duration: it replaces a reply's follow still in flight,
            // which otherwise finished afterwards at its older, higher target (the end of a long
            // reply was left 180 pt below the view).
            let target = NSPoint(x: 0, y: self.bottomScrollOrigin())
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                self.transcriptScroll.contentView.animator().setBoundsOrigin(target)
            }
            self.transcriptScroll.contentView.scroll(to: target)
            self.transcriptScroll.reflectScrolledClipView(self.transcriptScroll.contentView)
        }
    }

    /// The clip view's origin with the last block just above the composer — never above the
    /// top inset. The transcript is inset below the window's top row, so its *top* position is
    /// `-contentInsets.top`, not 0: clamping at 0 scrolled a short conversation (a first message,
    /// a lone notice) up under the top row until the user scrolled it back down.
    private func bottomScrollOrigin() -> CGFloat {
        let insets = transcriptScroll.contentInsets
        let bottom = transcriptContainer.bounds.height - transcriptScroll.contentView.bounds.height + insets.bottom
        return max(-insets.top, bottom)
    }
}

/// One chat bubble, iMessage-shaped: a solid rounded fill hugging its own content, no header —
/// which side it sits on and what color it is carry "who said this." Body text renders through
/// `MarkdownRenderer` (the same one Make's preview uses), and a streamed delta re-measures the
/// bubble's width in place so it grows with the response instead of being sized once.
final class TextBlockView: NSView, NSTextViewDelegate {
    enum Style {
        case sent      // the user: accent-filled, white text
        case received  // the assistant: gray-filled, standard text
        case error     // a failure: red-tinted, keeps a small header since it isn't a chat turn

        var fillColor: NSColor {
            switch self {
            case .sent: return DS.Color.accent
            case .received: return DS.Color.bubbleReceived
            case .error: return NSColor.systemRed.withAlphaComponent(0.18)
            }
        }
        var textColor: NSColor {
            switch self {
            case .sent: return .white
            case .received: return .labelColor
            case .error: return .systemRed
            }
        }
    }

    /// An `NSTextView`, not an `NSTextField`. This is the scroll-stutter fix, third attempt and
    /// the structural one: a text *field* draws its whole attributed string through
    /// NSStringDrawing whenever any part of it needs display, so an 8,000-character compaction
    /// summary re-rendered end-to-end on every scroll frame that clipped it. A text view owns a
    /// layout manager and draws only the glyph ranges actually visible. It also gives mentions
    /// real `.link` handling — click, pointing-hand cursor, and AX — replacing a hand-rolled
    /// hitTest/cursor-rect/glyph-measurement stack that was itself a source of per-frame work.
    private let bodyText = MarkdownTextView()
    /// Called with a project-relative path when a mention in this bubble is clicked. Set by the
    /// row builder; nil for bubbles where mentions aren't meaningful.
    var onMentionClicked: ((String) -> Void)?
    private let style: Style
    private let maxBubbleWidth: CGFloat
    private let bodyWidthConstraint: NSLayoutConstraint
    private let bodyHeightConstraint: NSLayoutConstraint
    /// The text's measured size, which is what the transcript's layout depends on.
    var bodySize: CGSize { CGSize(width: bodyWidthConstraint.constant, height: bodyHeightConstraint.constant) }
    /// The raw source text (not the rendered `NSAttributedString`) — kept so Copy hands back
    /// what was actually said, not whatever `MarkdownRenderer` happened to produce.
    private(set) var plainText: String = ""

    private static let insets = NSEdgeInsets(top: 7, left: 12, bottom: 8, right: 12)

    /// How many characters of a code block fit on one line of a bubble `bubbleWidth` wide: its
    /// code is indented 10 on each side (MarkdownRenderer), in the body size less 1.5, monospaced.
    static func codeColumns(bubbleWidth: CGFloat) -> Int {
        let font = NSFont.monospacedSystemFont(ofSize: DS.Text.body().pointSize - 1.5, weight: .regular)
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        return max(1, Int((bubbleWidth - insets.left - insets.right - 20) / advance))
    }

    /// Which side the speech tail points, if any. Errors are notices, not speech — no tail.
    private var tail: Tail {
        switch style {
        case .sent: return .trailing
        case .received: return .leading
        case .error: return .none
        }
    }
    enum Tail { case none, leading, trailing }
    /// How far the tail pokes past the bubble body. The body is inset by this on the tail side,
    /// so autolayout sees one rect and the curve lives inside it.
    static let tailWidth: CGFloat = 6

    /// Answers "is this token a real project file?" — set at init so the *first* render can
    /// already link paths the agent quotes without an @ (which is how it usually writes them).
    private let pathResolver: ((String) -> Bool)?

    init(style: Style, body: String, maxBubbleWidth: CGFloat, pathResolver: ((String) -> Bool)? = nil) {
        self.style = style
        self.maxBubbleWidth = maxBubbleWidth
        self.pathResolver = pathResolver
        self.bodyWidthConstraint = bodyText.widthAnchor.constraint(equalToConstant: 10)
        self.bodyHeightConstraint = bodyText.heightAnchor.constraint(equalToConstant: 10)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // The bubble shape — rounded rect plus the speech tail — is drawn in draw(_:), not a
        // layer cornerRadius: a tail isn't expressible as a corner radius, which is the whole
        // difference between "rounded rectangle" and "speech bubble."
        wantsLayer = true

        bodyText.isEditable = false
        bodyText.isSelectable = true
        bodyText.drawsBackground = false
        bodyText.textContainerInset = .zero
        bodyText.textContainer?.lineFragmentPadding = 0
        bodyText.delegate = self
        // Mentions carry their own colors; without this, AppKit repaints every link blue.
        bodyText.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        bodyText.translatesAutoresizingMaskIntoConstraints = false

        var topAnchorForBody = topAnchor
        var topConstant = Self.insets.top
        if case .error = style {
            let headerLabel = NSTextField(labelWithString: "Error")
            headerLabel.font = DS.Text.caption(.semibold)
            headerLabel.textColor = .systemRed
            headerLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(headerLabel)
            NSLayoutConstraint.activate([
                headerLabel.topAnchor.constraint(equalTo: topAnchor, constant: Self.insets.top),
                headerLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.insets.left),
            ])
            topAnchorForBody = headerLabel.bottomAnchor
            topConstant = 3
        }

        addSubview(bodyText)
        let leadingInset = Self.insets.left + (tail == .leading ? Self.tailWidth : 0)
        let trailingInset = Self.insets.right + (tail == .trailing ? Self.tailWidth : 0)
        NSLayoutConstraint.activate([
            bodyText.topAnchor.constraint(equalTo: topAnchorForBody, constant: topConstant),
            bodyText.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            bodyText.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailingInset),
            bodyText.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.insets.bottom),
            bodyWidthConstraint,
            bodyHeightConstraint,
        ])
        setBody(body)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // UIKit-style coordinates so the classic bubble path (written for iOS, where y grows
    // downward) transfers verbatim.
    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
        // A bubble built before Think was first on screen got its own frame but never ran its
        // own layout pass, so the text view inside stayed 0×0: every bubble drawn, no text in
        // any, until re-entering Think rebuilt them in-window (owner, 2026-09-23).
        needsLayout = true
    }

    /// The iMessage bubble: a rounded rect whose bottom tail-side corner sweeps out into a small
    /// curl. This is all a "speech bubble" is — the widely-circulated pair of bezier paths from
    /// the shape Apple ships, one per direction, with the corner radius baked into the curve
    /// control points (which is why it ignores DS.Radius).
    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width
        let h = bounds.height
        let path = NSBezierPath()
        switch tail {
        case .none:
            path.appendRoundedRect(bounds, xRadius: DS.Radius.bubble, yRadius: DS.Radius.bubble)
        case .trailing:
            path.move(to: NSPoint(x: w - 22, y: h))
            path.line(to: NSPoint(x: 17, y: h))
            path.curve(to: NSPoint(x: 0, y: h - 17), controlPoint1: NSPoint(x: 7.61, y: h), controlPoint2: NSPoint(x: 0, y: h - 7.61))
            path.line(to: NSPoint(x: 0, y: 17))
            path.curve(to: NSPoint(x: 17, y: 0), controlPoint1: NSPoint(x: 0, y: 7.61), controlPoint2: NSPoint(x: 7.61, y: 0))
            path.line(to: NSPoint(x: w - 21, y: 0))
            path.curve(to: NSPoint(x: w - 4, y: 17), controlPoint1: NSPoint(x: w - 11.61, y: 0), controlPoint2: NSPoint(x: w - 4, y: 7.61))
            path.line(to: NSPoint(x: w - 4, y: h - 11))
            path.curve(to: NSPoint(x: w, y: h), controlPoint1: NSPoint(x: w - 4, y: h - 1), controlPoint2: NSPoint(x: w, y: h))
            path.line(to: NSPoint(x: w + 0.05, y: h - 0.01))
            path.curve(to: NSPoint(x: w - 11.04, y: h - 4.04), controlPoint1: NSPoint(x: w - 4.07, y: h + 0.43), controlPoint2: NSPoint(x: w - 8.16, y: h - 1.06))
            path.curve(to: NSPoint(x: w - 22, y: h), controlPoint1: NSPoint(x: w - 16, y: h), controlPoint2: NSPoint(x: w - 19, y: h))
        case .leading:
            path.move(to: NSPoint(x: 22, y: h))
            path.line(to: NSPoint(x: w - 17, y: h))
            path.curve(to: NSPoint(x: w, y: h - 17), controlPoint1: NSPoint(x: w - 7.61, y: h), controlPoint2: NSPoint(x: w, y: h - 7.61))
            path.line(to: NSPoint(x: w, y: 17))
            path.curve(to: NSPoint(x: w - 17, y: 0), controlPoint1: NSPoint(x: w, y: 7.61), controlPoint2: NSPoint(x: w - 7.61, y: 0))
            path.line(to: NSPoint(x: 21, y: 0))
            path.curve(to: NSPoint(x: 4, y: 17), controlPoint1: NSPoint(x: 11.61, y: 0), controlPoint2: NSPoint(x: 4, y: 7.61))
            path.line(to: NSPoint(x: 4, y: h - 11))
            path.curve(to: NSPoint(x: 0, y: h), controlPoint1: NSPoint(x: 4, y: h - 1), controlPoint2: NSPoint(x: 0, y: h))
            path.line(to: NSPoint(x: -0.05, y: h - 0.01))
            path.curve(to: NSPoint(x: 11.04, y: h - 4.04), controlPoint1: NSPoint(x: 4.07, y: h + 0.43), controlPoint2: NSPoint(x: 8.16, y: h - 1.06))
            path.curve(to: NSPoint(x: 22, y: h), controlPoint1: NSPoint(x: 16, y: h), controlPoint2: NSPoint(x: 19, y: h))
        }
        path.close()
        style.fillColor.setFill()
        path.fill()
    }

    /// The text view's own link plumbing — replaces a hand-rolled hitTest/glyph-rect stack.
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == "side-mention" else { return false }
        let path = String(url.absoluteString.dropFirst("side-mention://".count))
            .removingPercentEncoding ?? ""
        guard !path.isEmpty else { return false }
        onMentionClicked?(path)
        return true
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { plainText }
    /// The bubble speaks for its content, so the label inside it must not also be an element —
    /// otherwise VoiceOver reads every message twice (an audit caught exactly that).
    override func accessibilityChildren() -> [Any]? { [] }

    /// Parsed-markdown cache, keyed by text + style + text scale.
    ///
    /// Think re-renders every bubble whenever the stage is entered (it's a projection of the
    /// runner, not a retained view tree), and markdown parsing dominates that. A single large
    /// bubble — a compaction summary is thousands of characters — made entering Think stutter
    /// every time. Bounded so a long conversation can't turn the cache into the leak that
    /// `AgentSessionStore` was restructured to remove.
    private static var renderCache: [String: NSAttributedString] = [:]
    private static var renderCacheKeys: [String] = []
    private static let renderCacheLimit = 64

    private static func renderedMarkdown(_ text: String, style: Style, startsMessage: Bool = true) -> NSAttributedString {
        let key = "\(style)|\(DS.Text.Scale.current.rawValue)|\(startsMessage)|\(text)"
        if let cached = renderCache[key] { return cached }
        let rendered = MarkdownRenderer.render(text, baseFont: DS.Text.body(), textColor: style.textColor, startsMessage: startsMessage)
        renderCache[key] = rendered
        renderCacheKeys.append(key)
        if renderCacheKeys.count > renderCacheLimit, let oldest = renderCacheKeys.first {
            renderCacheKeys.removeFirst()
            renderCache.removeValue(forKey: oldest)
        }
        return rendered
    }

    /// What `text` adds to `previous`, when it only adds: found by UTF-8 offset, which a native
    /// string indexes in constant time, and checked on the last bytes before it. Comparing the
    /// whole prefix and dropping it by characters were each linear in the message, once per flush
    /// (SIDE_RFC_HERON_EFFICIENCY.md, D6).
    static func appended(to previous: String, in text: String) -> String? {
        let old = previous.utf8, new = text.utf8
        guard new.count >= old.count else { return nil }
        let boundary = new.index(new.startIndex, offsetBy: old.count)
        let checked = min(old.count, 64)
        guard new[new.index(boundary, offsetBy: -checked)..<boundary].elementsEqual(old[old.index(old.endIndex, offsetBy: -checked)...]) else { return nil }
        // A boundary inside a character (a combining mark added to it) isn't an append.
        guard let start = boundary.samePosition(in: text.unicodeScalars) else { return nil }
        return String(text.unicodeScalars[start...])
    }

    /// A streamed reply as it's drawn (SIDE_RFC_AGENT_STAGE_POLISH.md, step 2): its finished
    /// blocks rendered once and left alone, the block still arriving rendered again each frame.
    /// Nil once the message is settled.
    private struct Streamed {
        /// Where the finished blocks end in the text (UTF-8) and in the text storage (UTF-16).
        var textEnd = 0
        var storageEnd = 0
        /// Blocks still fading in: where each starts in the storage, its own colors, and when it
        /// began. The last one is the open block, whose range runs to the storage's end.
        var fading: [(location: Int, rendered: NSAttributedString, start: CFTimeInterval)] = []
        /// Where each block that has faded in starts in the storage: its fade is never played
        /// again. Without it, the block still arriving started a new one each time its last
        /// ended (every 0.3 s), and again when it finished: the reply flickered as it streamed.
        var faded: Set<Int> = []
    }
    private var streamed: Streamed?

    /// A new block fades in once, as it starts: never replayed, none under Reduce Motion.
    static let blockFade: CFTimeInterval = 0.3
    /// True while a block is still fading in: the transcript keeps drawing frames for it.
    var isFading: Bool { !(streamed?.fading.isEmpty ?? true) }
    /// What the bubble draws, for tests.
    var renderedBody: NSAttributedString { bodyText.attributedString() }

    /// A message rendered block by block, exactly as `setBody(_:streaming:)` draws it while it
    /// streams, so the settled message doesn't re-flow when the stream ends.
    private func renderedInBlocks(_ text: String) -> NSMutableAttributedString {
        let result = NSMutableAttributedString()
        var from = 0
        while true {
            let end = MarkdownRenderer.finishedBlocksEnd(in: text, from: from)
            guard end > from else { break }
            result.append(renderedSpan(Self.slice(text, from, end), startsMessage: from == 0, cached: true))
            from = end
        }
        if from < text.utf8.count { result.append(renderedSpan(Self.slice(text, from, nil), startsMessage: from == 0, cached: true)) }
        return result
    }

    private static func slice(_ text: String, _ from: Int, _ to: Int?) -> String {
        let utf8 = text.utf8
        let start = utf8.index(utf8.startIndex, offsetBy: from)
        let end = to.map { utf8.index(utf8.startIndex, offsetBy: $0) } ?? utf8.endIndex
        return String(decoding: utf8[start..<end], as: UTF8.self)
    }

    /// One span of a message, rendered with its mentions and quoted paths live. The block still
    /// arriving changes every frame, so it isn't cached (it would push finished ones out).
    private func renderedSpan(_ text: String, startsMessage: Bool, cached: Bool) -> NSMutableAttributedString {
        let source = cached ? Self.renderedMarkdown(text, style: style, startsMessage: startsMessage)
            : MarkdownRenderer.render(text, baseFont: DS.Text.body(), textColor: style.textColor, startsMessage: startsMessage)
        let rendered = NSMutableAttributedString(attributedString: source)
        // Mentions read as references and act like them: tinted, underlined, and clickable
        // straight into Make — as real `.link` attributes, so the text view supplies the click
        // handling and cursor itself. Styling the *rendered* string keeps ranges aligned with
        // what's on screen after markdown processing.
        for range in FileMentionResolver.tokenRanges(in: rendered.string) {
            let token = (rendered.string as NSString).substring(with: range)
            let path = String(token.dropFirst())
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            guard let url = URL(string: "side-mention://\(encoded)") else { continue }
            rendered.addAttributes([
                .link: url,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                // On the accent-filled sent bubble, accent-on-accent would vanish; white already
                // reads as emphasis there, so underline carries it instead.
                .foregroundColor: style == .sent ? NSColor.white : DS.Color.accent,
                .font: DS.Text.code(11.5, weight: .medium),
            ], range: range)
        }
        linkBarePaths(in: rendered)
        return rendered
    }

    func setBody(_ text: String, streaming: Bool = false) {
        if streaming {
            // Each frame's renders let go as it ends, not when the run loop next drains: a burst
            // of updates in one pass kept every one of them alive, and AppKit's table of
            // attribute sets grew with them.
            autoreleasepool { streamBody(text) }
            return
        }
        streamed = nil
        streamingMeasureStorage = nil
        streamingMeasuredFrom = 0
        streamingWidest = 0
        plainText = text
        let rendered = renderedInBlocks(text)
        // The renderer terminates every block with "\n\n" — fine in a document preview, but in
        // a bubble that trailing run becomes visible empty space below the last line.
        while rendered.length > 0, let last = rendered.string.last, last.isNewline || last == " " {
            rendered.deleteCharacters(in: NSRange(location: rendered.length - 1, length: 1))
        }
        bodyText.textStorage?.setAttributedString(rendered)
        fitToContent(rendered, monotonicWidth: false)
    }

    /// Mid-stream: formatted as it arrives. Blocks that are finished (a blank line or a closed
    /// fence after them) are rendered once and never touched again; only the open block is
    /// rendered again and replaced, so the text storage and its layout change only at the end
    /// (replacing the whole message per flush read as it "refreshing" as it arrived). An open
    /// code fence draws as a code block from its first line.
    private func streamBody(_ text: String) {
        guard let storage = bodyText.textStorage else { return }
        let text = Self.withoutPendingMarkup(text)
        let measure = streamingMeasure
        if streamed == nil || Self.appended(to: plainText, in: text) == nil {
            storage.setAttributedString(NSAttributedString())
            measure.storage.setAttributedString(NSAttributedString())
            streamed = Streamed()
            streamingMeasuredFrom = 0
            streamingWidest = 0
        }
        plainText = text
        guard var state = streamed else { return }
        let now = CACurrentMediaTime()
        let fades = !DS.Motion.reduceMotion
        // Lines from the open block's first on may change; those before it are measured.
        if state.storageEnd < measure.storage.length {
            streamingMeasuredFrom = min(streamingMeasuredFrom, measure.layout.glyphIndexForCharacter(at: state.storageEnd))
        }
        let replaced = NSRange(location: state.storageEnd, length: storage.length - state.storageEnd)
        let finishedEnd = MarkdownRenderer.finishedBlocksEnd(in: text, from: state.textEnd)
        let content = NSMutableAttributedString()
        if finishedEnd > state.textEnd {
            // The open block finished, and maybe more after it: rendered once, from here on fixed.
            var from = state.textEnd
            while from < finishedEnd {
                let end = MarkdownRenderer.finishedBlocksEnd(in: text, from: from)
                let block = end > from && end <= finishedEnd ? end : finishedEnd
                let rendered = renderedSpan(Self.slice(text, from, block), startsMessage: from == 0, cached: true)
                let location = state.storageEnd + content.length
                if let index = state.fading.firstIndex(where: { $0.location == location }) {
                    state.fading[index].rendered = rendered
                } else if fades, state.faded.insert(location).inserted {
                    state.fading.append((location, rendered, now))
                }
                content.append(rendered)
                from = block
            }
            state.textEnd = finishedEnd
            state.storageEnd += content.length
        }
        let open = renderedSpan(Self.slice(text, state.textEnd, nil), startsMessage: state.textEnd == 0, cached: false)
        if open.length > 0 {
            if let index = state.fading.firstIndex(where: { $0.location == state.storageEnd }) {
                state.fading[index].rendered = open
            } else if fades, state.faded.insert(state.storageEnd).inserted {
                state.fading.append((state.storageEnd, open, now))
            }
        }
        content.append(open)
        storage.replaceCharacters(in: replaced, with: content)
        measure.storage.replaceCharacters(in: replaced, with: content)
        streamed = state
        applyFade(at: now)
        // Measured with trailing newlines trimmed: every block ends in one, and sizing to it
        // left a blank band at the bubble's bottom until the final render stripped it.
        let full = measure.storage.string as NSString
        var end = full.length
        while end > 0, let scalar = Unicode.Scalar(full.character(at: end - 1)), CharacterSet.whitespacesAndNewlines.contains(scalar) { end -= 1 }
        fitStreaming(measure, length: end)
    }

    /// A last line that is only markup so far (`-`, `##`, a fence's backticks, `1.`) waits for
    /// the text after it. Shown, it drew as a line of plain text, then vanished when the next
    /// character made it a list item, heading or fence: the bubble shrank a line and grew back,
    /// and read as shaking.
    ///
    /// A Markdown table's rows wait too, until a line that isn't one ends the table: it's drawn
    /// as a table then, and its rows as text were pipes run together on one line.
    static func withoutPendingMarkup(_ text: String) -> String {
        var text = Substring(text)
        let lineStart = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let line = text[lineStart...]
        if !line.isEmpty, line.allSatisfy({ " \t#>*+-_=~`|:.)0123456789".contains($0) }) { text = text[..<lineStart] }
        // Trailing lines starting with a pipe, outside a code fence.
        var end = text.endIndex
        while end > text.startIndex {
            let body = text[..<end].hasSuffix("\n") ? text.index(before: end) : end
            let start = text[..<body].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            guard text[start..<body].drop(while: { $0 == " " }).hasPrefix("|") else { break }
            end = start
        }
        if end < text.endIndex, text[..<end].components(separatedBy: "```").count % 2 == 1 { text = text[..<end] }
        return String(text)
    }

    /// Each block still fading in drawn at its share of its own colors. Colors only: the
    /// layout, and so the bubble's size, never change for it.
    func stepFade() { applyFade(at: CACurrentMediaTime()) }

    private func applyFade(at now: CFTimeInterval) {
        guard var state = streamed, !state.fading.isEmpty, let storage = bodyText.textStorage else { return }
        storage.beginEditing()
        state.fading.removeAll { block in
            let range = NSRange(location: block.location, length: min(block.rendered.length, storage.length - block.location))
            guard range.length > 0 else { return true }
            let progress = min(1, (now - block.start) / Self.blockFade)
            // Eased out: most of the way there early, then settling.
            let alpha = 1 - pow(1 - progress, 3)
            block.rendered.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: range.length)) { value, run, _ in
                guard let color = value as? NSColor else { return }
                let target = NSRange(location: range.location + run.location, length: run.length)
                storage.addAttribute(.foregroundColor, value: progress >= 1 ? color : color.withAlphaComponent(color.alphaComponent * alpha), range: target)
            }
            return progress >= 1
        }
        storage.endEditing()
        streamed = state
    }

    private static let barePathPattern = try? NSRegularExpression(
        // Something/with/a/slash ending in .ext — the shape of a quoted project path. Existence
        // is checked before linking, so prose that merely looks path-ish stays prose.
        pattern: #"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.[A-Za-z0-9]{1,8}"#
    )

    /// The agent quotes paths constantly without `@` — those become the same live links a
    /// mention gets, but only when the file actually exists in the project.
    private func linkBarePaths(in rendered: NSMutableAttributedString) {
        guard let pathResolver, let regex = Self.barePathPattern else { return }
        let text = rendered.string as NSString
        for match in regex.matches(in: rendered.string, range: NSRange(location: 0, length: text.length)) {
            let range = match.range
            guard rendered.attribute(.link, at: range.location, effectiveRange: nil) == nil else { continue }
            let path = text.substring(with: range)
            guard pathResolver(path) else { continue }
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            guard let url = URL(string: "side-mention://\(encoded)") else { continue }
            rendered.addAttributes([
                .link: url,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .foregroundColor: style == .sent ? NSColor.white : DS.Color.accent,
            ], range: range)
        }
    }

    /// A layout of the streaming text at the bubble's widest, kept while it streams: appending
    /// lays out only what was appended. Measuring the whole message from scratch on every flush
    /// (about 30 a second) was most of what streaming cost, and grew with the message.
    private var streamingMeasureStorage: (storage: NSTextStorage, layout: NSLayoutManager, container: NSTextContainer)?
    private var streamingMeasure: (storage: NSTextStorage, layout: NSLayoutManager, container: NSTextContainer) {
        if let existing = streamingMeasureStorage { return existing }
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: maxBubbleWidth - Self.insets.left - Self.insets.right, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        streamingMeasureStorage = (storage, layout, container)
        return (storage, layout, container)
    }

    /// Lines measured so far while streaming: the widest, and the glyph the last one starts at.
    /// Only lines from there on can have changed, so a flush measures those (D6).
    private var streamingWidest: CGFloat = 0
    private var streamingMeasuredFrom = 0

    private func fitStreaming(_ measure: (storage: NSTextStorage, layout: NSLayoutManager, container: NSTextContainer), length: Int) {
        let range = NSRange(location: 0, length: min(length, measure.storage.length))
        guard range.length > 0 else { return }
        measure.layout.ensureLayout(forCharacterRange: range)
        let glyphs = measure.layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        if streamingMeasuredFrom >= NSMaxRange(glyphs) { streamingMeasuredFrom = 0; streamingWidest = 0 }
        // The widest line's text, not its fragment (a fragment spans the container).
        let recent = NSRange(location: streamingMeasuredFrom, length: NSMaxRange(glyphs) - streamingMeasuredFrom)
        var bottom: CGFloat = 0
        measure.layout.enumerateLineFragments(forGlyphRange: recent) { _, used, _, lineGlyphs, _ in
            self.streamingWidest = max(self.streamingWidest, used.maxX + Self.rightIndent(measure.storage, measure.layout, lineGlyphs))
            self.streamingMeasuredFrom = lineGlyphs.location
            bottom = used.maxY
        }
        let availableWidth = maxBubbleWidth - Self.insets.left - Self.insets.right
        let measuredWidth = max(10, min(ceil(streamingWidest) + 2, availableWidth))
        bodyWidthConstraint.constant = max(bodyWidthConstraint.constant, measuredWidth)
        bodyHeightConstraint.constant = max(10, ceil(bottom) + 1)
    }

    /// Hug the content: measure against the cap and clamp the view to exactly what it needs —
    /// a short "ok" is a small pill, a long reply a full-width-capped block. Mid-stream the
    /// width only grows: re-measuring both directions as words arrive made the edge wobble.
    private func fitToContent(_ rendered: NSAttributedString, monotonicWidth: Bool) {
        let availableWidth = maxBubbleWidth - Self.insets.left - Self.insets.right
        let storage = NSTextStorage(attributedString: rendered)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: availableWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        var widest: CGFloat = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, used, _, lineGlyphs, _ in
            widest = max(widest, used.maxX + Self.rightIndent(storage, layout, lineGlyphs))
        }
        let measuredWidth = max(10, min(ceil(widest) + 2, availableWidth))
        bodyWidthConstraint.constant = monotonicWidth ? max(bodyWidthConstraint.constant, measuredWidth) : measuredWidth
        // Its height at the width it takes, spacing between paragraphs included.
        let bounding = rendered.boundingRect(with: NSSize(width: measuredWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        bodyHeightConstraint.constant = max(10, ceil(bounding.height) + 1)
    }

    /// The room a line keeps on its right (a code panel's tail indent): a bubble only as wide as
    /// the line's text wrapped it once more than measured, and the text after spilled out of the
    /// bubble (2026-12-07). With it, every line fits at the width taken, so the height holds.
    private static func rightIndent(_ storage: NSTextStorage, _ layout: NSLayoutManager, _ glyphs: NSRange) -> CGFloat {
        let index = layout.characterIndexForGlyph(at: glyphs.location)
        guard index < storage.length, let style = storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle else { return 0 }
        return style.tailIndent < 0 ? -style.tailIndent : 0
    }
}

/// Consecutive tool activity collapsed behind a "Worked 7s · 3 steps" header — the ChatGPT
/// treatment: the work is there for whoever wants it, and one quiet line for everyone else.
/// Lines are added as they happen; the header ticks while the run is live and settles on the
/// final duration when it finishes.
/// One line of text whose file paths are clickable, sized to its content.
///
/// An `NSTextView` rather than an `NSTextField` for the same reason the bubbles use one: it
/// supports real `.link` attributes, so AppKit supplies the hit-testing and the cursor instead
/// of this having to hand-roll glyph geometry.
final class LinkedTextLine: NSView, NSTextViewDelegate {
    var onPathClicked: ((String) -> Void)?
    private let textView = NSTextView()
    private var widthConstraint: NSLayoutConstraint!
    private var heightConstraint: NSLayoutConstraint!

    /// Same shape rule the bubbles use: something/with/a/slash ending in an extension.
    private static let pathPattern = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.[A-Za-z0-9]{1,8}"#
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.delegate = self
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textView)
        widthConstraint = textView.widthAnchor.constraint(equalToConstant: 10)
        heightConstraint = textView.heightAnchor.constraint(equalToConstant: 10)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
            textView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            widthConstraint, heightConstraint,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, font: NSFont, color: NSColor, existingPath: (String) -> Bool) {
        let rendered = NSMutableAttributedString(
            string: text, attributes: [.font: font, .foregroundColor: color]
        )
        if let regex = Self.pathPattern {
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let path = ns.substring(with: match.range)
                // Existence-checked, so prose that merely looks path-shaped stays prose — the
                // same rule the bubbles apply.
                guard existingPath(path) else { continue }
                let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
                guard let url = URL(string: "side-mention://\(encoded)") else { continue }
                rendered.addAttributes([
                    .link: url,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: DS.Color.accent,
                ], range: match.range)
            }
        }
        configure(attributed: rendered)
    }

    /// Text whose links are already set.
    func configure(attributed rendered: NSAttributedString) {
        textView.textStorage?.setAttributedString(rendered)
        let cap: CGFloat = 620
        let bounding = rendered.boundingRect(
            with: NSSize(width: cap, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        widthConstraint.constant = max(10, min(ceil(bounding.width) + 2, cap))
        heightConstraint.constant = max(10, ceil(bounding.height) + 1)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == "side-mention" else { return false }
        let path = String(url.absoluteString.dropFirst("side-mention://".count)).removingPercentEncoding ?? ""
        guard !path.isEmpty else { return false }
        onPathClicked?(path)
        return true
    }
}

/// `internal` rather than `private` so its collapse geometry and hit region can be tested.
/// Three separate layout bugs shipped here because the only check was a screenshot.
/// The clickable header of a `WorkGroupView`, exposed to accessibility as the disclosure it is.
///
/// The group toggles via `mouseDown` and a `hitTest` override — invisible to VoiceOver, which
/// meant the agent's reasoning (rendered inside the group since `a324fb0`) and every tool line
/// were mouse-gated. Mirrors `HeaderClickView` in the diff cards: one element, a disclosure
/// role, an expanded state, and a press action that calls the same `toggle()` a click does.
/// (2026-09-01 audit, H15.)
final class WorkGroupHeaderView: NSStackView {
    var onPress: (() -> Void)?
    var isExpandedForAccessibility: () -> Bool = { false }
    var titleForAccessibility: () -> String = { "" }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .disclosureTriangle }
    override func accessibilityLabel() -> String? { titleForAccessibility() }
    override func accessibilityValue() -> Any? { isExpandedForAccessibility() ? "expanded" : "collapsed" }
    override func isAccessibilityExpanded() -> Bool { isExpandedForAccessibility() }
    override func accessibilityActionDescription(_ action: NSAccessibility.Action) -> String? {
        action == .press ? (isExpandedForAccessibility() ? "Collapse" : "Expand") : nil
    }
    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

final class WorkGroupView: NSView {
    /// Collapsing is done by hiding an **arranged subview of a stack view**, which is the one
    /// mechanism in AppKit that actually removes a view from layout.
    ///
    /// Two wrong answers came first. `content.isHidden` alone did nothing, because the content
    /// was positioned by explicit constraints and a hidden view still contributes its intrinsic
    /// height — that was the tall empty band between messages. Pinning its height to
    /// `fittingSize` instead under-measured wrapping text, so the expanded content overflowed
    /// its own bounds and drew on top of the next message. A stack view answers both: hidden
    /// arranged subviews collapse to nothing, and visible ones get their natural height.
    private let outer = NSStackView()
    private let headerRow = WorkGroupHeaderView()
    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let content = NSStackView()
    private let startedAt: Date
    /// The last line this group received. The duration is measured to *here*, not to whenever
    /// `finish()` happens to be called: a rehydrated transcript finished every group at the
    /// timestamp of the conversation's final entry, so a two-step group from last night
    /// reported "Worked for 676m".
    private var lastLineAt: Date
    private var finishedAt: Date?
    private var stepCount = 0
    private var hasThinking = false
    private var expanded = false
    private var timer: Timer?
    private var didAnchorChevron = false
    private var finished: Bool { finishedAt != nil }

    init(startedAt: Date) {
        self.startedAt = startedAt
        self.lastLineAt = startedAt
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.wantsLayer = true
        chevron.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            // Fixed size so the title never shifts: the first version swapped
            // chevron.right for chevron.down on a button, and those symbols differ in width.
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 10),
        ])

        titleLabel.font = DS.Text.caption(.medium)
        titleLabel.textColor = .secondaryLabelColor

        headerRow.setViews([chevron, titleLabel], in: .leading)
        // One spoken element, not three: the chevron and the title are parts of the disclosure.
        chevron.setAccessibilityElement(false)
        titleLabel.setAccessibilityElement(false)
        headerRow.onPress = { [weak self] in self?.toggle() }
        headerRow.isExpandedForAccessibility = { [weak self] in self?.expanded ?? false }
        headerRow.titleForAccessibility = { [weak self] in self?.titleLabel.stringValue ?? "" }
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = DS.Spacing.s

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = DS.Spacing.xs
        content.isHidden = true
        content.edgeInsets = NSEdgeInsets(top: DS.Spacing.xs, left: 20, bottom: 0, right: 0)

        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 0
        outer.addArrangedSubview(headerRow)
        outer.addArrangedSubview(content)
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)

        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: topAnchor),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.widthAnchor.constraint(equalTo: outer.widthAnchor),
        ])
        refreshHeader()
    }

    /// A line in the open group. A command's card is the group's width: it has none of its own,
    /// and its command (a wrapping label) gave way to nothing, leaving "Ran >" (2026-12-08).
    private func arrange(_ view: NSView) {
        content.addArrangedSubview(view)
        if view is CommandProposalView || view is SubagentCardView {
            view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -(content.edgeInsets.left + content.edgeInsets.right)).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The chevron's anchor point is set here, once, and never inside the animation. Changing
    /// `anchorPoint` *moves* a layer, so doing it on the first toggle made the glyph visibly
    /// jump before the rotation started.
    override func layout() {
        super.layout()
        guard !didAnchorChevron, chevron.frame.width > 0, let layer = chevron.layer else { return }
        didAnchorChevron = true
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: chevron.frame.midX, y: chevron.frame.midY)
    }

    // The ticking follows window membership instead of deinit (Swift 6 forbids touching the
    // main-actor Timer there): leaving the window stops the tick; coming back while still
    // unfinished resumes it, so a group discarded mid-run can't orphan a timer.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        timer?.invalidate()
        timer = nil
        if newWindow != nil, !finished {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.refreshHeader() }
            }
        }
    }


    /// Clicks on the header toggle; clicks inside the expanded content fall through to that
    /// line's own links.
    ///
    /// The comparison is `>=`, not `<=`, and that sign is the whole bug history of this method:
    /// this view is **unflipped**, so its stack lays the header out at the *top*, which in
    /// AppKit's default geometry is *high* y. The first version tested `point.y <= maxY`, which
    /// matched everywhere when collapsed and nowhere useful when expanded — the group opened
    /// and then could never be closed.
    override func mouseDown(with event: NSEvent) {
        guard isInHeader(convert(event.locationInWindow, from: nil)) else {
            return super.mouseDown(with: event)
        }
        toggle()
    }

    /// Claims header-region points for this view *before* its subviews see them.
    ///
    /// Without this, `mouseDown` was never called at all: `NSTextField` hit-tests to itself and
    /// swallows the click, so the title label absorbed every press on the header. The very first
    /// version worked only by accident — the header *was* an NSButton, so the button's own
    /// action fired. Replacing it with a chevron plus a label silently removed the click target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        if bounds.contains(local), isInHeader(local) { return self }
        return super.hitTest(point)
    }

    /// This view is **unflipped**, so its stack lays the header out at the *top*, which in
    /// AppKit's default geometry is *high* y — hence `>=`. An earlier `<=` matched everywhere
    /// when collapsed and nowhere useful when expanded, so the group opened and never closed.
    func isInHeader(_ local: NSPoint) -> Bool {
        local.y >= headerRow.frame.minY - DS.Spacing.xs
    }

    override func resetCursorRects() {
        addCursorRect(headerRow.frame.insetBy(dx: 0, dy: -2), cursor: .pointingHand)
    }

    /// The run of reads or searches the last line shows, which the next one of its kind joins;
    /// any other line ends it.
    var trailingRun: ToolRun?

    /// A step that joined the last line (a read added to "Read 4 files").
    func countStep(at date: Date) { count(isStep: true, isThinking: false, at: date) }

    func addLine(_ view: NSView, isStep: Bool, isThinking: Bool = false, at date: Date) {
        trailingRun = nil
        arrange(view)
        count(isStep: isStep, isThinking: isThinking, at: date)
    }

    /// A line made only while the group is open, and let go when it closes. A collapsed group
    /// shows only its header, so building its lines (a file read can be 40 KB of text) was most
    /// of what a long conversation held in memory.
    func addLine(building build: @escaping () -> NSView, released release: @escaping () -> Void, isStep: Bool, isThinking: Bool = false, at date: Date) {
        trailingRun = nil
        lazyLines.append((build, release))
        if expanded { arrange(build()) }
        count(isStep: isStep, isThinking: isThinking, at: date)
    }

    private var lazyLines: [(build: () -> NSView, release: () -> Void)] = []
    /// Told when the group opens or closes (the transcript remembers it for a rebuilt group).
    var onToggle: ((Bool) -> Void)?

    private func count(isStep: Bool, isThinking: Bool, at date: Date) {
        lastLineAt = max(lastLineAt, date)
        if isStep { stepCount += 1 }
        if isThinking { hasThinking = true }
        refreshHeader()
    }

    /// Opens a rebuilt group as it was, without animating.
    func setExpandedWithoutAnimation(_ open: Bool) {
        guard open != expanded else { return }
        expanded = open
        buildOrReleaseLazyLines()
        chevron.layer?.transform = CATransform3DMakeRotation(expanded ? -.pi / 2 : 0, 0, 0, 1)
        content.isHidden = !expanded
    }

    private func buildOrReleaseLazyLines() {
        guard !lazyLines.isEmpty else { return }
        if expanded {
            for line in lazyLines { arrange(line.build()) }
        } else {
            let eager = content.arrangedSubviews.count - lazyLines.count
            for view in content.arrangedSubviews.suffix(from: max(0, eager)) { content.removeArrangedSubview(view); view.removeFromSuperview() }
            for line in lazyLines { line.release() }
        }
    }

    /// Finishes at the group's own last line, which is what the header claims to measure: the
    /// span of the tool work, not the age of the conversation.
    /// `endingAt`: when the work ended, if later than its last line (a command's running time).
    func finish(endingAt end: Date? = nil) {
        guard !finished else { return }
        if let end { lastLineAt = max(lastLineAt, end) }
        finishedAt = lastLineAt
        timer?.invalidate()
        timer = nil
        refreshHeader()
    }

    /// Nil under a second: "Worked for 0s" said nothing true.
    private static func format(_ interval: TimeInterval) -> String? {
        let seconds = max(0, Int(interval.rounded()))
        guard seconds >= 1 else { return nil }
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    /// How many of its lines failed, asked each time the header is drawn: a line's status
    /// changes after it's added (a read fails, a command exits 1).
    var failures: () -> Int = { 0 } { didSet { refreshHeader() } }

    /// The failure count's color, if one is shown.
    var failureColorForTesting: NSColor? {
        let title = titleLabel.attributedStringValue
        guard title.length > 0 else { return nil }
        return title.attribute(.foregroundColor, at: title.length - 1, effectiveRange: nil) as? NSColor == .systemRed ? .systemRed : nil
    }

    private func refreshHeader() {
        // Always stated: an earlier version hid the elapsed time whenever the work took under a
        // second, which is most of them, so in practice it never appeared.
        // Live, it ticks from the start; finished, it is the span between first and last line.
        let elapsed = Self.format((finishedAt ?? Date()).timeIntervalSince(startedAt))
        // A turn that reasoned and then answered without calling anything has a group with
        // content but no steps. "Worked for 3s · 0 steps" invites the question "doing what?" and
        // then refuses to answer it; thinking is what it was doing, so the header says so.
        // Under a second there's no time to state: "Worked · 2 steps", "Thought briefly".
        if stepCount == 0, hasThinking {
            titleLabel.stringValue = finished
                ? (elapsed.map { "Thought for \($0)" } ?? "Thought briefly")
                : (elapsed.map { "Thinking \($0)" } ?? "Thinking")
        } else {
            let steps = "\(stepCount) step\(stepCount == 1 ? "" : "s")"
            titleLabel.stringValue = finished
                ? (elapsed.map { "Worked for \($0) · \(steps)" } ?? "Worked · \(steps)")
                : (elapsed.map { "Working \($0) · \(steps)" } ?? "Working · \(steps)")
        }
        // Folded, a failure still shows, in red, as Claude Code does (the owner, 2026-12-06).
        let failed = failures()
        let title = NSMutableAttributedString(string: titleLabel.stringValue, attributes: [.font: DS.Text.caption(.medium), .foregroundColor: NSColor.secondaryLabelColor])
        if failed > 0 {
            title.append(NSAttributedString(string: " · \(failed) failed", attributes: [.font: DS.Text.caption(.medium), .foregroundColor: NSColor.systemRed]))
        }
        titleLabel.attributedStringValue = title
        // On the header element — the disclosure VoiceOver lands on — and on the group too, which
        // stays a plain container (not an element) so its lines remain reachable underneath.
        headerRow.setAccessibilityLabel(titleLabel.stringValue)
        setAccessibilityLabel(titleLabel.stringValue)
    }

    /// Read by tests and by the header's accessibility state.
    var isExpanded: Bool { expanded }

    @objc func toggle() {
        expanded.toggle()
        if expanded { buildOrReleaseLazyLines() }
        onToggle?(expanded)
        NSAccessibility.post(element: headerRow, notification: .valueChanged)
        DS.Motion.animate(DS.Motion.snappy, {
            // Clockwise: on macOS a layer's positive rotation is counter-clockwise, so pointing
            // a right-facing chevron *down* is a negative angle. The first version used +90 and
            // pointed it up.
            chevron.layer?.transform = CATransform3DMakeRotation(expanded ? -.pi / 2 : 0, 0, 0, 1)
            content.isHidden = !expanded
            enclosingScrollView?.documentView?.layoutSubtreeIfNeeded()
        }, completion: { [weak self] in
            // Closed: its lines go once they're out of sight.
            guard let self, !self.expanded else { return }
            self.buildOrReleaseLazyLines()
        })
    }
}

/// One attached image in the transcript: rounded, capped, pinned to its sender's side. Sized
/// at init from the decoded image so layout never has to ask the bitmap anything again.
private final class ImageBubbleRowView: NSView {
    private let imageData: Data

    init(imageData: Data, alignRight: Bool) {
        self.imageData = imageData
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = DS.Radius.bubble
        imageView.layer?.masksToBounds = true
        var displaySize = NSSize(width: 160, height: 120)
        if let image = NSImage(data: imageData), image.size.width > 0, image.size.height > 0 {
            imageView.image = image
            let cap: CGFloat = 260
            let scale = min(1, min(cap / image.size.width, cap / image.size.height))
            displaySize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        }
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: displaySize.width),
            imageView.heightAnchor.constraint(equalToConstant: displaySize.height),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            alignRight
                ? imageView.trailingAnchor.constraint(equalTo: trailingAnchor)
                : imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
        ])
        toolTip = "Click to open"
        setAccessibilityLabel("Attached image")
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        ImagePreviewOpener.open(data: imageData)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// A transparent full-width transcript row holding one bubble pinned to its side, plus the
/// hover-revealed Copy affordance sitting *outside* the bubble (inside, it collided with text
/// and got clipped by the bubble's rounded corners) — iMessage's "actions live beside the
/// bubble, not on it" arrangement.
private final class BubbleRowView: NSView {
    let bubble: TextBlockView
    private let copyButton = NSButton(title: "", target: nil, action: nil)
    private let editButton = NSButton(title: "", target: nil, action: nil)
    private let replyButton = NSButton(title: "", target: nil, action: nil)
    private let actions = NSStackView()
    /// Revealed in the room the bubble leaves as it's swiped toward the middle.
    private let replyArrow = NSImageView()
    private let alignRight: Bool
    private var trackingArea: NSTrackingArea?
    /// Set only for a message the user can rewrite — their own. Showing it on an assistant bubble
    /// would offer to edit what the agent said, which "no accidental surveillance" and
    /// attributability both rule out.
    var onEdit: (() -> Void)? {
        didSet { editButton.isHidden = onEdit == nil }
    }
    /// Quotes this message in the composer: a two-finger swipe toward the middle (iMessage's
    /// gesture), or the hover Reply button for a mouse and VoiceOver.
    var onReply: (() -> Void)? {
        didSet { replyButton.isHidden = onReply == nil }
    }

    init(bubble: TextBlockView, alignRight: Bool) {
        self.bubble = bubble
        self.alignRight = alignRight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(bubble)

        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")?.withSymbolConfiguration(config)
        copyButton.isBordered = false
        copyButton.contentTintColor = .tertiaryLabelColor
        copyButton.target = self
        copyButton.action = #selector(copyTapped)
        copyButton.toolTip = "Copy message"
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        editButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Edit")?.withSymbolConfiguration(config)
        editButton.isBordered = false
        editButton.contentTintColor = .tertiaryLabelColor
        editButton.target = self
        editButton.action = #selector(editTapped)
        editButton.toolTip = "Edit and re-send from here"
        editButton.isHidden = true
        editButton.translatesAutoresizingMaskIntoConstraints = false

        replyButton.image = NSImage(systemSymbolName: "arrowshape.turn.up.left", accessibilityDescription: "Reply")?.withSymbolConfiguration(config)
        replyButton.isBordered = false
        replyButton.contentTintColor = .tertiaryLabelColor
        replyButton.target = self
        replyButton.action = #selector(replyTapped)
        replyButton.toolTip = "Reply. Quotes this message (or swipe it with two fingers)"
        replyButton.isHidden = true
        replyButton.translatesAutoresizingMaskIntoConstraints = false

        replyArrow.image = NSImage(systemSymbolName: "arrowshape.turn.up.left.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        replyArrow.contentTintColor = .secondaryLabelColor
        replyArrow.alphaValue = 0
        replyArrow.wantsLayer = true
        replyArrow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(replyArrow)
        bubble.wantsLayer = true

        // One fading group, so hover reveals the row rather than each glyph separately.
        actions.orientation = .horizontal
        actions.spacing = 0
        actions.alphaValue = 0
        actions.translatesAutoresizingMaskIntoConstraints = false
        // Edit sits nearer the bubble on both sides: it's the consequential one, and the
        // consequential control belongs closest to the thing it acts on.
        for button in alignRight ? [copyButton, replyButton, editButton] : [editButton, replyButton, copyButton] {
            actions.addArrangedSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 22),
                button.heightAnchor.constraint(equalToConstant: 22),
            ])
        }
        addSubview(actions)

        var constraints = [
            bubble.topAnchor.constraint(equalTo: topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
            actions.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -6),
            replyArrow.centerYAnchor.constraint(equalTo: bubble.centerYAnchor),
            alignRight
                ? replyArrow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
                : replyArrow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
        ]
        if alignRight {
            constraints += [
                bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
                bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 60),
                actions.trailingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: -6),
            ]
        } else {
            constraints += [
                bubble.leadingAnchor.constraint(equalTo: leadingAnchor),
                bubble.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -60),
                actions.leadingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: 6),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    /// Dims the bubble while its text is loaded in the composer being rewritten, so it's obvious
    /// which message the composer is about to replace.
    func setEditing(_ editing: Bool) {
        animator().alphaValue = editing ? 0.45 : 1
    }

    /// Off while a turn is running: forking a conversation mid-stream would rewind turns the
    /// model is still answering. Disabled rather than hidden, so the affordance doesn't appear
    /// and vanish as the agent starts and stops.
    var editEnabled: Bool = true {
        didSet {
            editButton.isEnabled = editEnabled
            editButton.toolTip = editEnabled
                ? "Edit and re-send from here"
                : "Wait for the current turn to finish"
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    // Checked against where the pointer actually is, not just which event arrived: rows are
    // built stacked at one origin and laid out a moment later, so a pointer resting there sent
    // every new row a mouseEntered — and no row ever got the matching exit. Every copy and edit
    // icon in the transcript showed at once until each row was hovered.
    private var pointerIsInside: Bool {
        guard let window else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }
    override func mouseEntered(with event: NSEvent) { DS.Motion.fade { actions.animator().alphaValue = pointerIsInside ? 1 : 0 } }
    override func mouseExited(with event: NSEvent) { DS.Motion.fade { actions.animator().alphaValue = 0 } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        actions.alphaValue = 0
    }
    override func layout() {
        super.layout()
        // Settle to the truth after every layout pass — including showing them for a row that
        // has just been laid out under a pointer that never moved.
        let shouldShow = pointerIsInside && window?.isKeyWindow == true
        if (actions.alphaValue > 0) != shouldShow { actions.alphaValue = shouldShow ? 1 : 0 }
    }

    @objc private func editTapped() { onEdit?() }
    @objc private func replyTapped() { onReply?() }

    // MARK: Swipe to reply

    /// How far the bubble goes before letting go replies, and how far it can be pulled at all.
    static let replyThreshold: CGFloat = 56
    private static let maxPull: CGFloat = 80
    /// nil until a gesture shows which way it's going; vertical ones are the transcript's scroll.
    private var swipeIsHorizontal: Bool?
    private var swipeTravel = CGSize.zero
    private var pull: CGFloat = 0
    /// Momentum after a claimed swipe is the swipe's too, not a scroll.
    private var swallowingMomentum = false

    override func scrollWheel(with event: NSEvent) {
        guard onReply != nil, event.hasPreciseScrollingDeltas else { return super.scrollWheel(with: event) }
        if !event.momentumPhase.isEmpty {
            if swallowingMomentum { if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { swallowingMomentum = false }; return }
            return super.scrollWheel(with: event)
        }
        if event.phase.contains(.began) {
            swipeIsHorizontal = nil
            swipeTravel = .zero
            swallowingMomentum = false
        }
        // The fingers' movement, whichever way scrolling is set to go.
        let fingers = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        if swipeIsHorizontal == nil, event.phase.contains(.changed) {
            swipeTravel.width += abs(event.scrollingDeltaX)
            swipeTravel.height += abs(event.scrollingDeltaY)
            if swipeTravel.width + swipeTravel.height > 6 {
                swipeIsHorizontal = swipeTravel.width > swipeTravel.height * 1.5
            }
        }
        guard swipeIsHorizontal == true else { return super.scrollWheel(with: event) }
        if event.phase.contains(.changed) {
            // Toward the middle only: a received bubble goes right, a sent one left. Past the
            // threshold it resists, as a rubber band does.
            let raw = pull + (alignRight ? -fingers : fingers)
            let crossed = (pull >= Self.replyThreshold) != (raw >= Self.replyThreshold)
            pull = min(max(raw, 0), Self.maxPull)
            if crossed { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            showPull(animated: false)
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            let replies = event.phase.contains(.ended) && pull >= Self.replyThreshold
            pull = 0
            swipeIsHorizontal = nil
            swallowingMomentum = true
            showPull(animated: true)
            if replies { onReply?() }
        }
    }

    private func showPull(animated: Bool) {
        let offset = alignRight ? -pull : pull
        let progress = min(pull / Self.replyThreshold, 1)
        let move = CATransform3DMakeTranslation(offset, 0, 0)
        for layer in [bubble.layer, actions.layer].compactMap({ $0 }) {
            if animated, !DS.Motion.reduceMotion {
                let spring = DS.Motion.spring(keyPath: "transform")
                spring.fromValue = layer.presentation()?.transform ?? layer.transform
                spring.toValue = move
                layer.add(spring, forKey: "swipe")
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = move
            CATransaction.commit()
        }
        if animated { DS.Motion.fade { replyArrow.animator().alphaValue = 0 } } else { replyArrow.alphaValue = progress }
        replyArrow.contentTintColor = progress >= 1 ? .controlAccentColor : .secondaryLabelColor
    }


    @objc private func copyTapped() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(bubble.plainText, forType: .string)
        // Quick confirmation: the icon crossfades to a green check, then back — the "it worked"
        // beat every copy affordance owes the user.
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        DS.Motion.fade({ copyButton.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self else { return }
            self.copyButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied")?.withSymbolConfiguration(config)
            self.copyButton.contentTintColor = .systemGreen
            DS.Motion.fade { self.copyButton.animator().alphaValue = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
                guard let self else { return }
                DS.Motion.fade({ self.copyButton.animator().alphaValue = 0 }, completion: { [weak self] in
                    guard let self else { return }
                    let normalConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                    self.copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy")?.withSymbolConfiguration(normalConfig)
                    self.copyButton.contentTintColor = .tertiaryLabelColor
                    DS.Motion.fade { self.copyButton.animator().alphaValue = 1 }
                })
            }
        })
    }
}

/// The chat input: a rounded container that grows with its text (one to six lines), an embedded
/// circular send button that becomes a stop button while the agent is busy, Return to send and
/// Shift-Return for a newline — the input treatment every real chat app trains people to expect,
/// replacing the single-line text field + "Send" push button.
/// Finds the `@…` token under the caret. Not `rangeForUserCompletion` + `complete(_:)` — see
/// `MentionCompletionPopup` for why that approach was abandoned.



/// A menu-style row for an action popover: accent highlight on hover, the classic menu blink on
/// click. NSButton can't do either without fighting its cell, and the missing feedback was the
/// complaint — you couldn't tell which option you'd picked.
/// A rounded view whose backing layer is a bottom-up gradient wash of one color — the mode
/// indicator on the session pill. Layer-hosting so the gradient tracks the view's size for free.
private final class GradientEdgeView: NSView {
    private let gradient = CAGradientLayer()

    var color: NSColor = .clear {
        didSet { gradient.colors = [color.cgColor, NSColor.clear.cgColor] }
    }

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // y=0 is the bottom in an unflipped layer: the wash rises from the bottom edge and is
        // gone by 80% of the height.
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 0.8)
        gradient.cornerRadius = cornerRadius
        gradient.masksToBounds = true
        layer = gradient
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// What this conversation changed: one row per file, with its own line counts.
///
/// Sorted by size of change rather than alphabetically — the file with forty edited lines is the
/// one worth looking at first, and a path list sorted by name buries it next to a one-line
/// import fix.
private final class ChangedFilesViewController: NSViewController {
    struct Row {
        let path: String
        let added: Int
        let removed: Int
    }

    var files: [Row] = []
    var onOpenFile: ((String) -> Void)?
    var onOpenReview: (() -> Void)?

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()

        let totalAdded = files.reduce(0) { $0 + $1.added }
        let totalRemoved = files.reduce(0) { $0 + $1.removed }
        let header = NSTextField(labelWithString: "\(files.count) file\(files.count == 1 ? "" : "s") changed")
        header.font = DS.Text.body(.semibold)
        header.textColor = .labelColor

        let counts = NSTextField(labelWithString: "+\(totalAdded)  −\(totalRemoved)")
        counts.font = DS.Text.caption(.medium)
        counts.textColor = .secondaryLabelColor

        let headerRow = NSStackView(views: [header, NSView(), counts])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.distribution = .fill

        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 1
        for file in files.sorted(by: { ($0.added + $0.removed) > ($1.added + $1.removed) }) {
            let row = ChangedFileRow(file: file) { [weak self] in
                self?.view.window?.performClose(nil)
                self?.onOpenFile?(file.path)
            }
            rows.addArrangedSubview(row)
        }

        // Review is where promoting and undoing live, so the panel points at it rather than
        // reimplementing either — this answers "which files", Review answers "now what".
        let reviewButton = NSButton(title: "Open Changes", target: self, action: #selector(reviewTapped))
        reviewButton.bezelStyle = .rounded
        reviewButton.controlSize = .small
        reviewButton.font = DS.Text.caption()

        let stack = NSStackView(views: [headerRow, rows, reviewButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.m
        stack.edgeInsets = NSEdgeInsets(top: DS.Spacing.l, left: DS.Spacing.l, bottom: DS.Spacing.l, right: DS.Spacing.l)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(equalToConstant: 420),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -DS.Spacing.l * 2),
            rows.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -DS.Spacing.l * 2),
        ])
        for case let row as ChangedFileRow in rows.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
    }

    @objc private func reviewTapped() {
        view.window?.performClose(nil)
        onOpenReview?()
    }
}

/// One changed file: directory dimmed, filename emphasized, counts right-aligned.
private final class ChangedFileRow: NSView {
    private let highlight = NSView()
    private let pathLabel = NSTextField(labelWithString: "")
    private let countsLabel = NSTextField(labelWithString: "")
    private let action: () -> Void
    private var trackingArea: NSTrackingArea?

    init(file: ChangedFilesViewController.Row, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = DS.Radius.control
        highlight.bindLayerBackground(DS.Color.accent)
        highlight.alphaValue = 0
        highlight.translatesAutoresizingMaskIntoConstraints = false
        addSubview(highlight)

        // The filename is what identifies the row; the directory is context. Dimming the
        // directory makes a list of deep paths scannable instead of a wall of slashes.
        let separator = (file.path as NSString).lastPathComponent
        let directory = String(file.path.dropLast(separator.count))
        let styled = NSMutableAttributedString(
            string: directory,
            attributes: [.font: DS.Text.body(), .foregroundColor: NSColor.tertiaryLabelColor]
        )
        styled.append(NSAttributedString(
            string: separator,
            attributes: [.font: DS.Text.body(.medium), .foregroundColor: NSColor.labelColor]
        ))
        pathLabel.attributedStringValue = styled
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pathLabel)

        let counts = NSMutableAttributedString(
            string: "+\(file.added)",
            attributes: [.font: DS.Text.caption(.medium), .foregroundColor: NSColor.systemGreen]
        )
        counts.append(NSAttributedString(
            string: "  −\(file.removed)",
            attributes: [.font: DS.Text.caption(.medium), .foregroundColor: NSColor.systemRed]
        ))
        countsLabel.attributedStringValue = counts
        countsLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countsLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            highlight.topAnchor.constraint(equalTo: topAnchor),
            highlight.bottomAnchor.constraint(equalTo: bottomAnchor),
            highlight.leadingAnchor.constraint(equalTo: leadingAnchor),
            highlight.trailingAnchor.constraint(equalTo: trailingAnchor),
            pathLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.s),
            pathLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            countsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: pathLabel.trailingAnchor, constant: DS.Spacing.m),
            countsLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.s),
            countsLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = file.path
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { highlight.alphaValue = 0.18 }
    override func mouseExited(with event: NSEvent) { highlight.alphaValue = 0 }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// The conversation history picker: one row per past conversation, newest first.
///
/// Rows lead with the conversation's own first message rather than a date, because that is what
/// someone recognizes it by — "the one where I asked about the migration", not "the one from
/// Tuesday". The date and size follow as secondary detail.
final class ConversationHistoryViewController: NSViewController, NSSearchFieldDelegate {
    /// One row: a past conversation, or one of the agent's chats.
    struct Item {
        let id: String
        let title: String
        let detail: String
    }
    /// Nil while they're still being found.
    var items: [Item]? = [] { didSet { if isViewLoaded { rebuildRows(matching: searchField.stringValue) } } }
    var onSelect: ((String) -> Void)?
    var placeholder = "Search conversations"
    var emptyText = "No past conversations on this track yet."
    var loadingText = ""

    private let searchField = NSSearchField()
    private let rows = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "")
    /// Enough to scroll through; the search field is what makes a long history usable, so the
    /// cap exists only to keep the popover from becoming taller than the screen.
    private static let maxRows = 200
    private static let visibleRowLimit = 8

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()

        searchField.placeholderString = placeholder
        searchField.delegate = self
        searchField.font = DS.Text.body()
        searchField.translatesAutoresizingMaskIntoConstraints = false

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 2
        rows.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = DS.Text.caption()
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        // Scrolled, because a history that has to fit in a popover is a history you stop
        // keeping. The row limit above sets the popover's height, not the list's length.
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = rows
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let container = NSStackView(views: [searchField, scroll, emptyLabel])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = DS.Spacing.s
        container.edgeInsets = NSEdgeInsets(top: DS.Spacing.m, left: DS.Spacing.m, bottom: DS.Spacing.m, right: DS.Spacing.m)
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(equalToConstant: 420),
            searchField.widthAnchor.constraint(equalTo: container.widthAnchor, constant: -DS.Spacing.m * 2),
            scroll.widthAnchor.constraint(equalTo: container.widthAnchor, constant: -DS.Spacing.m * 2),
            rows.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        rebuildRows(matching: "")
        // Typing should work the moment the popover opens.
        DispatchQueue.main.async { [weak self] in
            self?.view.window?.makeFirstResponder(self?.searchField)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        rebuildRows(matching: searchField.stringValue)
    }

    /// Matches on the conversation's own title, case- and diacritic-insensitively — the same
    /// leniency the rest of the app's search uses, since nobody types "café" to find "cafe".
    private func matches(_ item: Item, _ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return item.title.range(
            of: query, options: [.caseInsensitive, .diacriticInsensitive]
        ) != nil
    }

    private func rebuildRows(matching query: String) {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let filtered = (items ?? []).filter { matches($0, query) }.prefix(Self.maxRows)

        emptyLabel.isHidden = !filtered.isEmpty
        if items == nil {
            emptyLabel.stringValue = loadingText
        } else if filtered.isEmpty {
            emptyLabel.stringValue = query.isEmpty ? emptyText : "Nothing matches \u{201C}\(query)\u{201D}."
        }

        var rowHeights: CGFloat = 0
        for item in filtered {
            let row = ConversationHistoryRow(title: item.title, detail: item.detail) { [weak self] in
                self?.view.window?.performClose(nil)
                self?.onSelect?(item.id)
            }
            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            rowHeights += 1
        }
        // The popover's height follows the *visible* rows, up to the limit; beyond that the
        // list scrolls rather than the popover growing past the screen.
        let shown = min(rowHeights, CGFloat(Self.visibleRowLimit))
        scrollHeight?.isActive = false
        let height = max(1, shown) * 42
        scrollHeight = rows.enclosingScrollView?.heightAnchor.constraint(equalToConstant: height)
        scrollHeight?.isActive = true
    }

    private var scrollHeight: NSLayoutConstraint?
}

/// One history row: title above, date and turn count below, menu-style highlight on hover.
private final class ConversationHistoryRow: NSView {
    private let highlight = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let action: () -> Void
    private var trackingArea: NSTrackingArea?

    init(title: String, detail: String, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = DS.Radius.control
        highlight.bindLayerBackground(DS.Color.accent)
        highlight.alphaValue = 0
        highlight.translatesAutoresizingMaskIntoConstraints = false
        addSubview(highlight)

        titleLabel.stringValue = title
        titleLabel.font = DS.Text.body()
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        detailLabel.stringValue = detail
        detailLabel.font = DS.Text.caption()
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(detailLabel)

        NSLayoutConstraint.activate([
            highlight.topAnchor.constraint(equalTo: topAnchor),
            highlight.bottomAnchor.constraint(equalTo: bottomAnchor),
            highlight.leadingAnchor.constraint(equalTo: leadingAnchor),
            highlight.trailingAnchor.constraint(equalTo: trailingAnchor),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.l),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -DS.Spacing.l),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            detailLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.l),
            detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setHighlighted(_ on: Bool) {
        highlight.alphaValue = on ? 1 : 0
        titleLabel.textColor = on ? .white : .labelColor
        detailLabel.textColor = on ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHighlighted(true) }
    override func mouseExited(with event: NSEvent) { setHighlighted(false) }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// The + button's popover — the same presentation as the session pill, because it feels right:
/// anchored, arrowed, springy. Rows read like menu items but live in the popover material.
private final class ComposerTextView: NSTextView {
    /// Handles images pasted or dropped into the field; returns true when consumed. Set by
    /// ComposerView, which owns the attachment strip.
    var onImagesDropped: (([NSImage]) -> Bool)?
    /// ⌘Return, while this field has the keyboard (step 5: steer).
    var onCommandReturn: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, [36, 76].contains(event.keyCode),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, let onCommandReturn {
            onCommandReturn()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private static func imageURLs(on pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
    }

    /// ⌘V with a screenshot on the clipboard attaches it. Text still wins when both are
    /// present (copying from a browser often carries both) — attaching is only for pastes
    /// that would otherwise do nothing.
    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        var images = Self.imageURLs(on: pasteboard).compactMap { NSImage(contentsOf: $0) }
        if images.isEmpty, pasteboard.string(forType: .string) == nil {
            images = (pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage]) ?? []
        }
        if !images.isEmpty, onImagesDropped?(images) == true { return }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !Self.imageURLs(on: sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let images = Self.imageURLs(on: sender.draggingPasteboard).compactMap { NSImage(contentsOf: $0) }
        if !images.isEmpty, onImagesDropped?(images) == true { return true }
        return super.performDragOperation(sender)
    }

    /// Whether the caret sits on the first visual line — the condition under which Up means
    /// "recall" rather than "move the caret".
    var caretIsOnFirstLine: Bool {
        guard let layoutManager, let container = textContainer else { return true }
        let caret = selectedRange().location
        var effective = NSRange()
        let glyphIndex = layoutManager.glyphIndexForCharacter(at: min(caret, max(0, (string as NSString).length - 1)))
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &effective)
        let firstRect = layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        _ = container
        return abs(lineRect.minY - firstRect.minY) < 0.5
    }

    /// Drawn by the text view itself at the glyph origin the layout manager uses, so it can
    /// never disagree with the insertion point — the overlay-label approach kept drifting by a
    /// couple of points (the label cell pads its title rect; the container inset doesn't).
    var placeholderString: String = ""
    var showsPlaceholder = true

    // The placeholder is drawn, so AppKit doesn't know it exists; say it, and what the field is
    // (§4.4, audit 30.10).
    override func accessibilityLabel() -> String? { "Message" }
    override func accessibilityPlaceholderValue() -> String? { placeholderString.isEmpty ? nil : placeholderString }

    /// Text drawn just after the message's end, never part of it: a command's argument hint, or
    /// a notice. Drawn like the placeholder, so it can't land in what's sent or copied.
    var ghostSuffix: (text: String, color: NSColor)? {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let ghost = ghostSuffix, !string.isEmpty, let layoutManager, let textContainer {
            let length = (string as NSString).length
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: length - 1, length: 1), actualCharacterRange: nil)
            let last = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            NSAttributedString(string: (string.hasSuffix(" ") ? "" : "  ") + ghost.text, attributes: [
                .font: font ?? DS.Text.body(),
                .foregroundColor: ghost.color,
            ]).draw(at: NSPoint(x: last.maxX + textContainerOrigin.x, y: last.minY + textContainerOrigin.y))
        }
        guard string.isEmpty, showsPlaceholder, !placeholderString.isEmpty else { return }
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
                             y: textContainerInset.height)
        NSAttributedString(string: placeholderString, attributes: [
            .font: font ?? DS.Text.body(),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]).draw(at: origin)
    }

    /// The range of the mention being typed, or nil when the caret isn't inside one. Extends back
    /// to the `@` so `@src/deep/nes` is one token rather than stopping at each `/`.
    /// The `/command` token being typed, or nil. Only at the very start of the message — a
    /// slash mid-sentence is a path or a date, and hijacking it would make "src/main.c" untypable.
    var slashRange: NSRange? {
        let text = string as NSString
        guard text.length > 0, text.character(at: 0) == unichar(UInt8(ascii: "/")) else { return nil }
        let caret = selectedRange().location
        var end = 0
        while end < text.length {
            guard let scalar = Unicode.Scalar(text.character(at: end)),
                  !CharacterSet.whitespacesAndNewlines.contains(scalar) else { break }
            end += 1
        }
        guard caret <= end else { return nil }
        return NSRange(location: 0, length: end)
    }

    var mentionRange: NSRange? {
        let text = string as NSString
        let caret = selectedRange().location
        guard caret > 0, caret <= text.length else { return nil }
        var index = caret - 1
        while index >= 0 {
            let character = text.character(at: index)
            if character == unichar(UInt8(ascii: "@")) {
                // An `@` inside a word (an email address) isn't a mention.
                if index > 0, let previous = Unicode.Scalar(text.character(at: index - 1)),
                   !CharacterSet.whitespacesAndNewlines.contains(previous) {
                    return nil
                }
                return NSRange(location: index, length: caret - index)
            }
            if let scalar = Unicode.Scalar(character), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
            index -= 1
        }
        return nil
    }
}

/// A queued image in the composer: 48pt rounded thumbnail with an always-visible ✕. No hover
/// dance — on a surface this small, discoverable beats tidy.
private final class AttachmentChipView: NSView {
    private let onPreview: () -> Void
    private let onRemove: () -> Void

    init(thumbnail: NSImage, onPreview: @escaping () -> Void, onRemove: @escaping () -> Void) {
        self.onPreview = onPreview
        self.onRemove = onRemove
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let imageView = NSImageView()
        imageView.image = thumbnail
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = DS.Radius.control
        imageView.layer?.masksToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        let removeButton = NSButton(title: "", target: self, action: #selector(removeTapped))
        removeButton.isBordered = false
        removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove attachment")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(removeButton)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48),
            heightAnchor.constraint(equalToConstant: 48),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            removeButton.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func removeTapped() { onRemove() }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPreview()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// Opens image bytes in the system viewer via a temp file — a full in-app lightbox isn't
/// worth building until something needs more than "let me look at that closely."
enum ImagePreviewOpener {
    static func open(data: Data, mediaType: String? = nil) {
        let ext: String
        if let mediaType {
            ext = mediaType == "image/png" ? "png" : "jpg"
        } else {
            // Sniff PNG's signature; everything else we produce is JPEG.
            ext = data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "png" : "jpg"
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("side-image-\(UUID().uuidString).\(ext)")
        guard (try? data.write(to: url)) != nil else { return }
        NSWorkspace.shared.open(url)
    }
}

private final class ComposerView: NSView, NSTextViewDelegate {
    /// One handler for the button and Return alike — the owner decides whether that means
    /// send or stop based on the runner's phase.
    var onAction: (() -> Void)?
    /// Shift+Tab — cycle the agent's tool scope without leaving the keyboard.
    /// Escape with no candidate list showing. Returns whether it was acted on.
    var onEscape: (() -> Bool)?
    /// The user's own past messages, newest first — supplied by the owner, which has the
    /// conversation. Consulted lazily so it always reflects the current track.
    var messageHistory: (() -> [String])?
    /// How far back the composer is currently showing, 0 meaning "the user's own draft".
    private var historyOffset = 0
    /// What was typed before recall started, so walking back down returns it rather than
    /// leaving the composer holding someone else's sentence.
    private var draftBeforeRecall: String?

    private let textView = ComposerTextView()

    /// One image queued for the next send — already downscaled and encoded.
    private struct ImageAttachment {
        let id = UUID()
        let data: Data
        let mediaType: String
        let thumbnail: NSImage
    }
    private var attachments: [ImageAttachment] = []
    private let attachmentStrip = NSStackView()
    private var stripHeightConstraint: NSLayoutConstraint!
    private var stripTopConstraint: NSLayoutConstraint!
    var hasAttachments: Bool { !attachments.isEmpty }
    /// Supplies `@`-mention candidates. Set by the owner, which knows the track's working
    /// directory; nil until then, and completion simply does nothing in that case.
    var mentionCandidates: ((String) -> [String])?
    /// Slash commands: the menu's rows for what's typed after `/` (ranked by the owner when
    /// something is typed, in their groups when nothing is), and the handler that runs one. Set
    /// by the owner, which knows what the commands mean.
    var slashCandidates: ((String) -> [SuggestionItem])?
    var onSlashCommand: ((String) -> Void)?
    /// ⌘Return: into the running turn (step 5).
    var onSteer: (() -> Void)? { didSet { textView.onCommandReturn = onSteer } }
    /// What a command's arguments are, shown after `/name ` until something is typed.
    var slashHint: ((String) -> String?)?

    /// A short note after the message, in the hint's place, until the next keystroke: what
    /// stopped it going (an unknown command).
    func showNotice(_ text: String) {
        textView.ghostSuffix = (text, .systemRed)
        Spoken.announce(text)
    }

    /// `/name ` and nothing more typed: that command's hint.
    private func commandHint() -> (String, NSColor)? {
        let text = textView.string
        guard text.hasPrefix("/"), text.hasSuffix(" "), let slashHint else { return nil }
        let name = String(text.dropFirst().dropLast())
        guard !name.isEmpty, !name.contains(where: \.isWhitespace), let hint = slashHint(name) else { return nil }
        return (hint, .tertiaryLabelColor)
    }
    /// Fires when the composer starts or stops holding text while focused.
    var onEngagedChanged: ((Bool) -> Void)?
    private var isEngaged = false {
        didSet { if isEngaged != oldValue { onEngagedChanged?(isEngaged) } }
    }
    private let mentionPopup = MentionCompletionPopup()
    /// Whether the popup currently holds slash commands (accepting runs one) rather than
    /// mention paths (accepting inserts one).
    private var popupShowsCommands = false
    /// True from mic-tap until text arrives (or the field is cleared) — keeps the placeholder
    /// from sitting underneath dictation's glowing cursor.
    private var isDictating = false
    private let scroll = NSScrollView()

    private let actionButton = CircularIconButton(diameter: 28)
    /// Replaces Send while no model is set up (§6).
    private let setupButton = NSButton(title: "", target: nil, action: nil)
    var onSendReplacementTapped: (() -> Void)?
    private let micButton = NSButton()
    private var textHeightConstraint: NSLayoutConstraint!
    /// Includes the text container's own 8pt vertical padding each side.
    private static let minTextHeight: CGFloat = 36
    private static let maxTextHeight: CGFloat = 136
    /// Half the single-row height: 36pt text area + 4pt scroll insets each side = 44.
    static let capsuleRadius: CGFloat = 22

    var text: String { textView.string }

    var placeholder: String = "" {
        didSet {
            textView.placeholderString = placeholder
            textView.needsDisplay = true
        }
    }

    var isEnabled: Bool = true {
        didSet {
            textView.isEditable = isEnabled && !isSendReplaced
            actionButton.isEnabled = isEnabled
            alphaValue = isEnabled ? 1 : 0.6
        }
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        // The composer is *itself* the glass capsule — one pill, no pill-inside-a-pill. The +
        // button lives outside in the stage on its own glass circle, as Messages arranges it.
        let glass = DS.makeGlass(cornerRadius: Self.capsuleRadius)
        addSubview(glass)

        textView.font = DS.Text.body()
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.delegate = self
        mentionPopup.onAccept = { [weak self] item in
            guard let self else { return }
            if self.popupShowsCommands {
                self.clear()
                self.onSlashCommand?(item.value)
            } else {
                self.insertMention(item.value)
            }
        }
        // Vertical inset computed so one line of the actual font sits centered in the
        // single-line band — a fixed 8pt left the text riding high once the font shrank to the
        // body role (36 - ~16 line = 20 of slack, split 8/12 toward the top).
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: textView.font ?? DS.Text.body()))
        textView.textContainerInset = NSSize(width: 12, height: max(8, (Self.minTextHeight - lineHeight) / 2))
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        micButton.isBordered = false
        micButton.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Dictate")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        micButton.contentTintColor = .tertiaryLabelColor
        micButton.wantsLayer = true
        micButton.target = self
        micButton.action = #selector(micTapped)
        micButton.toolTip = "Dictate"
        micButton.translatesAutoresizingMaskIntoConstraints = false

        actionButton.setGradientFill(DS.Color.accent)
        actionButton.target = self
        actionButton.action = #selector(actionTapped)
        setBusy(false)

        attachmentStrip.orientation = .horizontal
        attachmentStrip.alignment = .centerY
        attachmentStrip.spacing = DS.Spacing.s
        attachmentStrip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(attachmentStrip)
        textView.onImagesDropped = { [weak self] images in
            guard let self, !images.isEmpty else { return false }
            for image in images { self.addImageAttachment(image) }
            return true
        }

        addSubview(scroll)
        addSubview(micButton)
        addSubview(actionButton)
        setupButton.bezelStyle = .push
        setupButton.controlSize = .small
        setupButton.bezelColor = DS.Color.accent
        setupButton.target = self
        setupButton.action = #selector(setupTapped)
        setupButton.isHidden = true
        setupButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(setupButton)
        NSLayoutConstraint.activate([
            setupButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            setupButton.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -Self.capsuleRadius),
        ])
        textHeightConstraint = scroll.heightAnchor.constraint(equalToConstant: Self.minTextHeight)
        stripHeightConstraint = attachmentStrip.heightAnchor.constraint(equalToConstant: 0)
        stripTopConstraint = attachmentStrip.topAnchor.constraint(equalTo: topAnchor, constant: 0)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            textHeightConstraint,
            // The scroll hugs the capsule and the padding lives *inside* the text container:
            // dictation draws a glow around the insertion cursor, and with the old tight scroll
            // frame that glow clipped on every edge. Same visual text position, more headroom.
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.s),
            scroll.trailingAnchor.constraint(equalTo: micButton.leadingAnchor, constant: -2),
            // The attachment strip sits above the text inside the same capsule; both its
            // height and its top pad collapse to zero when nothing is attached, so the empty
            // composer's geometry is untouched.
            stripTopConstraint,
            stripHeightConstraint,
            // Same x as the first glyph of the text: the scroll's inset plus the container's.
            attachmentStrip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.s + 12),
            attachmentStrip.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: attachmentStrip.bottomAnchor, constant: DS.Spacing.xs),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.xs),
            // Mic and send are centered on the *single-line band* — the bottom capsule-height of
            // the field — not inset from the bottom edge, which is what left them sitting low.
            // As the field grows they stay pinned to that band, like Messages.
            micButton.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -DS.Spacing.m),
            micButton.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -Self.capsuleRadius),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            actionButton.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -Self.capsuleRadius),
        ])
    }

    // MARK: - Image attachments

    /// Downscales, encodes, and queues an image for the next send, with a removable chip in
    /// the strip. Encoding happens here — at attach time, once — not at send time.
    ///
    /// Chips are added and removed *individually*, never rebuilt wholesale: tearing the strip
    /// down and re-adding every chip replayed the appear animation on images that hadn't
    /// changed, and the double layout pass read as a flicker on collapse.
    func addImageAttachment(_ image: NSImage) {
        guard let encoded = Self.encodeForUpload(image) else { return }
        let attachment = ImageAttachment(data: encoded.data, mediaType: encoded.mediaType, thumbnail: encoded.thumbnail)
        attachments.append(attachment)
        let chip = AttachmentChipView(
            thumbnail: attachment.thumbnail,
            onPreview: { ImagePreviewOpener.open(data: attachment.data, mediaType: attachment.mediaType) },
            onRemove: { [weak self] in self?.removeAttachment(id: attachment.id) }
        )
        chip.identifier = NSUserInterfaceItemIdentifier(attachment.id.uuidString)
        attachmentStrip.addArrangedSubview(chip)
        updateStripSpace(animated: true)
        DS.Motion.appear(chip)
    }

    func attachmentPayloads() -> [AgentImageAttachment] {
        attachments.map { AgentImageAttachment(mediaType: $0.mediaType, base64: $0.data.base64EncodedString()) }
    }

    /// Loads text into the field as if it had been typed — used to put a sent message back for
    /// editing.
    func setText(_ text: String) {
        historyOffset = 0
        draftBeforeRecall = nil
        mentionPopup.hide()
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textDidChange(Notification(name: NSText.didChangeNotification))
    }

    /// Restores a sent message's images. Routed back through `addImageAttachment` rather than
    /// pushed straight into `attachments`, so the strip, its chips, and the encoding all come from
    /// the one tested path — an image already within the upload cap survives the round trip
    /// unchanged.
    func setAttachments(_ payloads: [AgentImageAttachment]) {
        attachments.removeAll()
        attachmentStrip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for payload in payloads {
            guard let data = Data(base64Encoded: payload.base64), let image = NSImage(data: data) else { continue }
            addImageAttachment(image)
        }
        updateStripSpace(animated: false)
    }

    private func removeAttachment(id: UUID) {
        attachments.removeAll { $0.id == id }
        guard let chip = attachmentStrip.arrangedSubviews.first(where: { $0.identifier?.rawValue == id.uuidString }) else {
            return updateStripSpace(animated: true)
        }
        // The object leaves, then the space closes — a short fade first, so the collapse never
        // shows a band of empty strip where the chip just was.
        DS.Motion.fade({ chip.animator().alphaValue = 0 }, completion: { [weak self] in
            chip.removeFromSuperview()
            self?.updateStripSpace(animated: true)
        })
    }

    /// Opens or closes the strip's slot in the capsule. The grow/shrink is a layout shift right
    /// under the cursor — animated so it reads as the composer making room, not jumping.
    private func updateStripSpace(animated: Bool) {
        let targetHeight: CGFloat = attachments.isEmpty ? 0 : 48
        let targetTop: CGFloat = attachments.isEmpty ? 0 : DS.Spacing.m
        guard stripHeightConstraint.constant != targetHeight || stripTopConstraint.constant != targetTop else { return }
        guard animated else {
            stripHeightConstraint.constant = targetHeight
            stripTopConstraint.constant = targetTop
            return
        }
        DS.Motion.animate(DS.Motion.snappy, {
            stripHeightConstraint.constant = targetHeight
            stripTopConstraint.constant = targetTop
            superview?.layoutSubtreeIfNeeded()
        })
    }

    /// Longest side capped at 1568px (the API's documented sweet spot — anything bigger is
    /// downscaled server-side anyway, after being paid for). PNG when there's alpha,
    /// JPEG otherwise; a retina screenshot lands in the low hundreds of KB.
    private static func encodeForUpload(_ image: NSImage) -> (data: Data, mediaType: String, thumbnail: NSImage)? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0 else { return nil }
        let scale = min(1, 1568 / CGFloat(max(cg.width, cg.height)))
        let targetWidth = max(1, Int(CGFloat(cg.width) * scale))
        let targetHeight = max(1, Int(CGFloat(cg.height) * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: targetWidth, pixelsHigh: targetHeight,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: targetWidth, height: targetHeight)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            .draw(in: NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        NSGraphicsContext.restoreGraphicsState()
        let alphaInfo = cg.alphaInfo
        let hasAlpha = !(alphaInfo == .none || alphaInfo == .noneSkipLast || alphaInfo == .noneSkipFirst)
        let encoded: (Data, String)?
        if hasAlpha, let png = rep.representation(using: .png, properties: [:]) {
            encoded = (png, "image/png")
        } else if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) {
            encoded = (jpeg, "image/jpeg")
        } else {
            encoded = nil
        }
        guard let (data, mediaType) = encoded, let thumbnail = NSImage(data: data) else { return nil }
        return (data, mediaType, thumbnail)
    }

    /// System dictation into the field — the same thing Edit → Start Dictation does. Honest
    /// speech-to-text without shipping a speech stack; a real transcription pipeline can replace
    /// it later without the button moving.
    @objc private func micTapped() {
        window?.makeFirstResponder(textView)
        // The placeholder has to go *now*: dictation draws its glowing insertion cursor at the
        // text origin, and the placeholder sat under it until the first words arrived. (The
        // startup delay itself is macOS spinning up the dictation service — not ours to fix.)
        isDictating = true
        textView.showsPlaceholder = false
        textView.needsDisplay = true
        acknowledgeMic()
        startDictation()
    }

    /// The click answered at once: macOS's dictation bubble takes about 400 ms to appear (in
    /// TextEdit too), so the glyph lights in the accent and fades back as the bubble takes over.
    /// A flash, not a state: AppKit says nothing public when dictation ends.
    private func acknowledgeMic() {
        micFadeBack?.cancel()
        micButton.layer?.removeAnimation(forKey: "micAcknowledge")
        micButton.contentTintColor = DS.Color.accent
        let fadeBack = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // A colour change, not movement, so it fades under Reduce Motion too.
            let fade = CATransition()
            fade.type = .fade
            fade.duration = DS.Motion.recedeDuration
            fade.timingFunction = DS.Motion.fadeCurve
            micButton.layer?.add(fade, forKey: "micAcknowledge")
            micButton.contentTintColor = .tertiaryLabelColor
        }
        micFadeBack = fadeBack
        DispatchQueue.main.asyncAfter(deadline: .now() + DS.Motion.acknowledgeHold, execute: fadeBack)
    }
    private var micFadeBack: DispatchWorkItem?
    /// Edit › Start Dictation; a test stands in for it.
    private var startDictation: () -> Void = { NSApp.sendAction(Selector(("startDictation:")), to: nil, from: nil) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Walks the recall window. Returns whether it consumed the key.
    private func recallHistory(offset: Int) -> Bool {
        guard let history = messageHistory?(), !history.isEmpty else { return false }
        let target = historyOffset + offset
        guard target >= 0, target <= history.count else { return false }
        if historyOffset == 0, target > 0 { draftBeforeRecall = textView.string }
        historyOffset = target
        let text = target == 0 ? (draftBeforeRecall ?? "") : history[target - 1]
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        textDidChange(Notification(name: NSText.didChangeNotification))
        return true
    }

    func clear() {
        // A sent message ends the recall window — the next Up starts from the newest again.
        historyOffset = 0
        draftBeforeRecall = nil
        // Sending has to take the candidate list down with it, or it hangs over an empty field.
        isDictating = false
        mentionPopup.hide()
        // No animation on send: the whole composer resets at once, same as the text clearing.
        attachments.removeAll()
        attachmentStrip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        updateStripSpace(animated: false)
        textView.string = ""
        textDidChange(Notification(name: NSText.didChangeNotification))
    }

    func focus() {
        window?.makeFirstResponder(textView)
    }

    /// Types on the user's behalf — used by the + menu to start an @-mention, which then opens
    /// the same completion popup typing it by hand would.
    func insertText(_ text: String) {
        textView.insertText(text, replacementRange: textView.selectedRange())
    }

    /// The send button carries the scope color — the thing you look at as you commit a message.
    func setModeTint(_ color: NSColor) {
        actionButton.setGradientFill(color)
    }

    func setBusy(_ busy: Bool) {
        actionButton.setSymbol(busy ? "stop.fill" : "arrow.up", pointSize: 11, weight: .bold, color: .white, accessibilityLabel: busy ? "Stop" : "Send")
    }

    @objc private func actionTapped() { onAction?() }
    @objc private func setupTapped() { onSendReplacementTapped?() }

    /// A button in Send's place when nothing can be sent (a retired Heron), and the text read-only.
    func setSendReplacement(_ title: String?) {
        if let title { setupButton.title = title }
        isSendReplaced = title != nil
        showsSendReplacement(isSendReplaced)
        textView.isEditable = isEnabled && !isSendReplaced
    }
    private var isSendReplaced = false
    var sendReplacementForTesting: String? { isSendReplaced ? setupButton.title : nil }

    func showsSendReplacement(_ needed: Bool) {
        setupButton.isHidden = !needed
        actionButton.isHidden = needed
        // Dictation sits beside Send; the wider setup button takes both places.
        micButton.isHidden = needed
    }

    func textDidEndEditing(_ notification: Notification) { isEngaged = false }

    func textDidChange(_ notification: Notification) {
        isEngaged = !textView.string.isEmpty && textView.window?.firstResponder === textView
        if !textView.string.isEmpty { isDictating = false }
        textView.showsPlaceholder = !isDictating
        textView.ghostSuffix = commandHint()
        textView.needsDisplay = true
        updateMentionPopup()
        highlightMentions()
        guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer).height + textView.textContainerInset.height * 2
        let target = min(max(used, Self.minTextHeight), Self.maxTextHeight)
        if textHeightConstraint.constant != target {
            textHeightConstraint.constant = target
            scroll.hasVerticalScroller = target >= Self.maxTextHeight
        }
    }

    /// Return sends, Shift-Return inserts the newline.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // While the list is up it owns the arrows, Return, Tab, and Escape — anything else falls
        // through to normal editing, so typing never stops working.
        if mentionPopup.isVisible {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                mentionPopup.moveSelection(by: -1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                mentionPopup.moveSelection(by: 1)
                return true
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                mentionPopup.acceptSelection()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                mentionPopup.hide()
                return true

            default:
                break
            }
        }
        // Escape stops the run — with the candidate list already handled above, so Escape's
        // first job is still dismissing it. Reaching for the mouse should never be the only way
        // to interrupt an agent.
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            return onEscape?() ?? false
        }
        // Shell-style recall, with the one guard that keeps it from breaking editing: Up only
        // recalls while the caret is on the first line, so inside a multi-line message it still
        // moves the caret. Down walks back toward the draft.
        if commandSelector == #selector(NSResponder.moveUp(_:)), self.textView.caretIsOnFirstLine {
            return recallHistory(offset: 1)
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)), historyOffset > 0 {
            return recallHistory(offset: -1)
        }
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
        onAction?()
        return true
    }

    /// Tints `@…` tokens so a mention reads as a reference rather than as prose.
    ///
    /// Applied as *temporary* layout attributes, not to the text storage: editing storage inside
    /// a change notification is how the earlier recursion crash happened, and temporary
    /// attributes exist precisely for transient styling like this. They also can't end up in the
    /// text the user copies out.
    private func highlightMentions() {
        guard let layoutManager = textView.layoutManager else { return }
        let full = NSRange(location: 0, length: (textView.string as NSString).length)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        for range in FileMentionResolver.tokenRanges(in: textView.string) {
            layoutManager.addTemporaryAttributes([
                .foregroundColor: DS.Color.accent,
                .backgroundColor: DS.Color.accent.withAlphaComponent(0.12),
            ], forCharacterRange: range)
        }
    }

    /// Shows or hides the candidate list for whatever mention is under the caret. Only ever
    /// *displays* — the text is untouched until someone accepts a row, which is what keeps this
    /// from fighting the keystrokes that triggered it.
    private func updateMentionPopup() {
        // A leading "/" is a command, and wins over mentions — same immediate-open rule as `@`.
        if let slash = textView.slashRange, let slashCandidates {
            let partial = String((textView.string as NSString).substring(with: slash).dropFirst())
            let commands = slashCandidates(partial)
            guard !commands.isEmpty else { return mentionPopup.hide() }
            popupShowsCommands = true
            mentionPopup.truncatesHead = false
            var caretRect = textView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
            if caretRect == .zero { caretRect = window?.convertToScreen(convert(bounds, to: nil)) ?? .zero }
            mentionPopup.show(items: commands, grouped: partial.isEmpty, below: caretRect, parent: window)
            return
        }
        popupShowsCommands = false
        mentionPopup.truncatesHead = true
        // `length >= 1` — a bare `@` opens the list immediately, which is what every other
        // harness does and what someone typing `@` is asking for.
        guard let range = textView.mentionRange, range.length >= 1, let mentionCandidates else {
            return mentionPopup.hide()
        }
        let token = (textView.string as NSString).substring(with: range)
        let partial = String(token.dropFirst())
        let matches = mentionCandidates(partial)
        guard !matches.isEmpty else { return mentionPopup.hide() }

        // Positioned against the caret's own rect so the list tracks the text, not the field.
        var caretRect = textView.firstRect(forCharacterRange: NSRange(location: range.location, length: 0), actualRange: nil)
        if caretRect == .zero { caretRect = window?.convertToScreen(convert(bounds, to: nil)) ?? .zero }
        mentionPopup.show(items: matches.map(Self.fileSuggestion), grouped: false, below: caretRect, parent: window)
    }

    /// Replaces the typed token with the accepted path, plus a trailing space so the next word
    /// isn't swallowed into the mention.
    /// A file's row: its name, and the folder it's in.
    private static func fileSuggestion(_ path: String) -> SuggestionItem {
        let isFolder = path.hasSuffix("/")
        let trimmed = isFolder ? String(path.dropLast()) : path
        let name = (trimmed as NSString).lastPathComponent
        let folder = (trimmed as NSString).deletingLastPathComponent
        return SuggestionItem(value: path, title: isFolder ? name + "/" : name, detail: folder, symbol: isFolder ? "folder" : "doc")
    }

    /// The menu as shown, for UI tests.
    var suggestionsForTesting: String { mentionPopup.isVisible ? mentionPopup.rowsForTesting : "hidden" }

    var micTintForTesting: NSColor? { micButton.contentTintColor }
    private(set) var micDictationsForTesting = 0
    /// Clicks the mic as a person would, with macOS's dictation left out.
    func micClickForTesting() {
        startDictation = { [weak self] in self?.micDictationsForTesting += 1 }
        micButton.performClick(nil)
    }

    /// Typed into the field a character at a time, as keys would.
    func typeForTesting(_ text: String) {
        window?.makeFirstResponder(textView)
        for character in text { textView.insertText(String(character), replacementRange: textView.selectedRange()) }
    }

    /// The menu's keys: "up", "down", "return", "escape".
    func menuKeyForTesting(_ key: String) {
        switch key {
        case "up": mentionPopup.moveSelection(by: -1)
        case "down": mentionPopup.moveSelection(by: 1)
        case "return": mentionPopup.acceptSelection()
        case "escape": mentionPopup.hide()
        default: break
        }
    }

    private func insertMention(_ path: String) {
        guard let range = textView.mentionRange else { return }
        let replacement = "@\(path) "
        if textView.shouldChangeText(in: range, replacementString: replacement) {
            textView.replaceCharacters(in: range, with: replacement)
            textView.didChangeText()
        }
        textView.setSelectedRange(NSRange(location: range.location + (replacement as NSString).length, length: 0))
    }
}

// MARK: - The jump bar (SIDE_DESIGN_SESSIONS_2026-11-06.md, session 2)

extension ThinkWorkspaceViewController {
    fileprivate func installJumpRail(beside column: NSLayoutGuide) {
        jumpRail.isHidden = true
        jumpRail.onJump = { [weak self] index in self?.jump(toEntry: index) }
        view.addSubview(jumpRail)
        NSLayoutConstraint.activate([
            jumpRail.leadingAnchor.constraint(equalTo: column.trailingAnchor, constant: DS.Spacing.s),
            jumpRail.widthAnchor.constraint(equalToConstant: JumpRail.width),
            jumpRail.topAnchor.constraint(equalTo: view.topAnchor, constant: ChromeHost.rowHeight + DS.Spacing.l),
            jumpRail.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -DS.Spacing.l),
        ])
        // Where the ticks fall changes as blocks are built and measured.
        transcriptContainer.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: transcriptContainer, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleJumpRailRefresh() }
        }
        // ⌥⌘↑ and ⌥⌘↓: your previous and next message, while Agent is in front.
        jumpKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.view.window, self.view.window?.isKeyWindow == true, !self.view.isHiddenOrHasHiddenAncestor,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]) == [.command, .option],
                  event.keyCode == 126 || event.keyCode == 125 else { return event }
            return self.jumpToMessage(next: event.keyCode == 125) ? nil : event
        }
    }

    func scheduleJumpRailRefresh() {
        guard isViewLoaded, !jumpRailScheduled else { return }
        jumpRailScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.jumpRailScheduled = false
            self?.refreshJumpRail()
        }
    }

    /// Each message you sent, where its block sits in the conversation, and how its turn went.
    private func refreshJumpRail() {
        let entries = runner?.entries ?? []
        let height = transcriptContainer.bounds.height
        var marks: [JumpRail.Mark] = []
        let userIndices = entries.indices.filter { if case .userText = entries[$0].kind { return true } else { return false } }
        for (position, index) in userIndices.enumerated() {
            guard case .userText(let text) = entries[index].kind else { continue }
            // A block not built yet has no place; the outline needs none.
            let top = blockTop(ofEntry: index) ?? 0
            let end = position + 1 < userIndices.count ? userIndices[position + 1] : entries.count
            var state: DS.StatusState?
            for later in entries[(index + 1)..<end] {
                switch later.kind {
                case .failure: state = .failed
                case .permissionRequest(let p) where p.chosenOptionName == nil: if state == nil { state = .needsYou }
                case .question(let q) where q.outcome == nil: if state == nil { state = .needsYou }
                case .proposal(let p) where p.resolution == nil: if state == nil { state = .needsYou }
                default: break
                }
            }
            let line = text.split(separator: "\n").first.map(String.init) ?? text
            marks.append(.init(id: index, fraction: height > 0 ? top / height : 0, text: line.count > 80 ? String(line.prefix(79)) + "\u{2026}" : line, state: state))
        }
        // One message has nowhere else to go.
        jumpRail.marks = marks.count >= 2 ? marks : []
        refreshOutline(messages: marks)
        // The outline says all the rail does, and more: the rail is for narrower windows.
        let railShows = marks.count >= 2 && !marginsShown
        if jumpRail.isHidden, railShows, view.window != nil {
            // Its first appearance, at the second message: a fade, not a pop.
            jumpRail.alphaValue = 0
            jumpRail.isHidden = false
            DS.Motion.fade(duration: DS.Motion.presentDuration) { jumpRail.animator().alphaValue = 1 }
        } else {
            jumpRail.isHidden = !railShows
        }
        updateJumpRailCurrent()
    }

    /// The top of the block holding an entry, in the transcript's (flipped) coordinates.
    private func blockTop(ofEntry index: Int) -> CGFloat? {
        guard let block = blocks.first(where: { $0.entries.contains(index) }), block.slot.superview != nil else { return nil }
        return block.slot.convert(block.slot.bounds, to: transcriptContainer).minY
    }

    /// The message the view is showing: the last one whose top is above the view's upper third.
    private func updateJumpRailCurrent() {
        guard !jumpRail.isHidden || !outlineView.isHidden else { return }
        let visible = transcriptScroll.documentVisibleRect
        let line = visible.minY + transcriptScroll.contentInsets.top + visible.height / 3
        let messages = outlineView.isHidden ? jumpRail.marks.map(\.id) : outlineView.content.items.compactMap { item -> Int? in
            if case .message(let id, _, _, _, _) = item { return id } else { return nil }
        }
        let current = messages.last { (blockTop(ofEntry: $0) ?? .greatestFiniteMagnitude) <= line } ?? messages.first
        jumpRail.current = current
        outlineView.current = current
    }

    /// Scrolls a message to the top of the view, under the top row.
    func jump(toEntry index: Int) {
        guard let top = blockTop(ofEntry: index) else { return }
        let insets = transcriptScroll.contentInsets
        let maxY = max(-insets.top, transcriptContainer.bounds.height - transcriptScroll.contentView.bounds.height + insets.bottom)
        let y = min(max(top - insets.top - DS.Spacing.m, -insets.top), maxY)
        // A glide to the message, so you see which way you went; at once under Reduce Motion.
        let clip = transcriptScroll.contentView
        DS.Motion.animate(DS.Motion.smooth, {
            clip.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
        }, completion: { [weak self] in
            guard let self else { return }
            self.transcriptScroll.reflectScrolledClipView(clip)
        })
        jumpRail.current = index
        outlineView.current = index
    }

    /// ⌥⌘↑ / ⌥⌘↓. False when there's no message that way.
    @discardableResult
    func jumpToMessage(next: Bool) -> Bool {
        let marks = jumpRail.marks.isEmpty ? [] : jumpRail.marks
        guard !marks.isEmpty else { return false }
        let at = (jumpRail.current ?? outlineView.current).flatMap { current in marks.firstIndex { $0.id == current } } ?? marks.count - 1
        let target = next ? at + 1 : at - 1
        guard marks.indices.contains(target) else { return false }
        jump(toEntry: marks[target].id)
        return true
    }

    /// The newest message's rich blocks, and what each drew.
    var richBlocksForTesting: String {
        guard let index = runner?.entries.lastIndex(where: { if case .assistantText = $0.kind { return true } else { return false } }),
              entryViews.indices.contains(index), let message = entryViews[index] as? RichMessageView else { return "none" }
        return message.blockViews.map { view -> String in
            var line = "block \(view.block.kind) source=\(view.isShowingSourceForTesting) card=\(Int(view.frame.width)) button=\(Int(view.sourceButtonWidthsForTesting.laidOut))/\(Int(view.sourceButtonWidthsForTesting.needed))"
            if let problem = view.problem { line += " problem=\(problem)" }
            if let mermaid = view.firstDescendant(MermaidView.self), let size = mermaid.drawnSize { line += " drawn=\(Int(size.width))x\(Int(size.height))" }
            if let table = view.firstDescendant(TableBlockView.self) { line += " rows=\(table.rowsForTesting.count) first=\(table.rowsForTesting.first?.first ?? "-")" }
            if let image = view.firstDescendant(NSImageView.self), let picture = image.image { line += " picture=\(Int(picture.size.width))x\(Int(picture.size.height))" }
            return line
        }.joined(separator: "\n") + "\nbubbles \(message.arrangedSubviews.count - message.blockViews.count)"
    }

    func richBlockActionForTesting(_ action: String) {
        guard let index = runner?.entries.lastIndex(where: { if case .assistantText = $0.kind { return true } else { return false } }),
              entryViews.indices.contains(index), let message = entryViews[index] as? RichMessageView else { return }
        switch action {
        case "source": message.blockViews.first?.toggleSource()
        case "sort": message.blockViews.lazy.compactMap { $0.firstDescendant(TableBlockView.self) }.first?.sortForTesting(column: 1, ascending: false)
        default: break
        }
    }

    var jumpRailForTesting: String {
        (["shown \(!jumpRail.isHidden)", "current \(jumpRail.current.map(String.init) ?? "-")"]
            + jumpRail.marks.map { "mark \($0.id) \(String(format: "%.2f", $0.fraction)) \($0.state.map { "\($0)" } ?? "-") \($0.text)" }).joined(separator: "\n")
    }
}

// MARK: - The margins (SIDE_RFC_AGENT_MARGINS.md)

extension ThinkWorkspaceViewController {
    /// From the column's edge to the margin: clear of the jump rail beside the column.
    static let marginInset: CGFloat = DS.Spacing.s + JumpRail.width + DS.Spacing.section
    /// From the margin to the window's edge: clear of the conversation's scroller.
    static let marginOuterInset: CGFloat = DS.Spacing.section + DS.Spacing.s
    /// The margin's width at most, and the least it shows at: narrower, it would wrap every
    /// line.
    static let marginWidth: CGFloat = 260
    static let marginMinimumWidth: CGFloat = 200
    /// A margin's preferred width gives way to the column's (490).
    static let marginWidthPriority = NSLayoutConstraint.Priority(480)

    fileprivate func installNowMargin(beside column: NSLayoutGuide) {
        nowView.isHidden = true
        nowView.scrollTarget = transcriptScroll
        nowView.onOpenServer = { server in
            if let url = URL(string: "http://\(server.address)") { NSWorkspace.shared.open(url) }
        }
        nowView.onStopServer = { server in RunningServers.shared.stop(server) }
        view.addSubview(nowView)
        nowBottom = nowView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -DS.Spacing.l)
        // As wide as the room allows, up to its width: over its labels' hugging (250), under the
        // column's own width (490), so it never narrows the column, and the window's stay-put
        // (500), so it never sizes the window. At the column's 490, two margins took 80 pt from it.
        let preferredWidth = nowView.widthAnchor.constraint(equalToConstant: Self.marginWidth)
        preferredWidth.priority = Self.marginWidthPriority
        NSLayoutConstraint.activate([
            nowView.leadingAnchor.constraint(equalTo: column.trailingAnchor, constant: Self.marginInset),
            nowView.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -Self.marginOuterInset),
            nowView.widthAnchor.constraint(lessThanOrEqualToConstant: Self.marginWidth),
            preferredWidth,
            nowView.topAnchor.constraint(equalTo: view.topAnchor, constant: ChromeHost.rowHeight + DS.Spacing.section),
            nowBottom,
        ])
        // A server the agent started, or one that stopped: Running, or the strip above the
        // composer when there's no margin.
        nowObservers.append(NotificationCenter.default.addObserver(forName: RunningServers.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAgentServers() }
        })
    }

    /// The outline, mirroring the now margin across the column: as wide as the room allows, up to
    /// the margin's width, its edge at the same distance from the column.
    fileprivate func installOutlineMargin(beside column: NSLayoutGuide) {
        outlineView.isHidden = true
        outlineView.scrollTarget = transcriptScroll
        outlineView.onJump = { [weak self] index in self?.jump(toEntry: index) }
        outlineView.onOpenChange = { [weak self] id in self?.onOpenCheckpointRequested?(id) }
        view.addSubview(outlineView)
        outlineBottom = outlineView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -DS.Spacing.l)
        let preferredWidth = outlineView.widthAnchor.constraint(equalToConstant: Self.marginWidth)
        preferredWidth.priority = Self.marginWidthPriority
        NSLayoutConstraint.activate([
            outlineView.trailingAnchor.constraint(equalTo: column.leadingAnchor, constant: -Self.marginInset),
            outlineView.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: Self.marginOuterInset),
            outlineView.widthAnchor.constraint(lessThanOrEqualToConstant: Self.marginWidth),
            preferredWidth,
            outlineView.topAnchor.constraint(equalTo: view.topAnchor, constant: ChromeHost.rowHeight + DS.Spacing.section),
            outlineBottom,
        ])
    }

    /// The outline from the conversation's entries: each message, what its turn changed (the
    /// checkpoints up to the next message), and the compactions between them.
    fileprivate func refreshOutline(messages marks: [JumpRail.Mark]) {
        guard marginsShown || glyphsShown, let entries = runner?.entries, !marks.isEmpty else {
            outlineView.show(.init())
            outlineView.isHidden = true
            outlineGlyphs.show([])
            return
        }
        let ids = entries.compactMap { entry -> UUID? in if case .checkpoint(let id, _) = entry.kind { return id } else { return nil } }
        if ids.contains(where: { outlineCheckpoints[$0] == nil }), let acp = runner as? ACPHarness {
            for checkpoint in acp.trackCheckpoints { outlineCheckpoints[checkpoint.id] = checkpoint }
        }
        let states = Dictionary(marks.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        var items: [AgentOutlineView.Content.Item] = []
        var open: (id: Int, text: String, sentAt: Date, changes: [AgentOutlineView.Content.Change])?
        func close() {
            guard let message = open else { return }
            items.append(.message(id: message.id, text: message.text, sentAt: message.sentAt, state: states[message.id] ?? nil, changes: message.changes))
            open = nil
        }
        for (index, entry) in entries.enumerated() {
            switch entry.kind {
            case .userText(let text):
                close()
                let line = text.split(separator: "\n").first.map(String.init) ?? text
                open = (index, line, entry.createdAt, [])
            case .checkpoint(let id, let text):
                let checkpoint = outlineCheckpoints[id]
                let counts = checkpoint.flatMap { $0.fileChanges.isEmpty ? nil : $0.fileChanges }
                open?.changes.append(.init(
                    checkpoint: id, intent: checkpoint?.declaredIntent ?? text,
                    files: checkpoint?.changedFilePaths.count ?? 0,
                    added: counts?.reduce(0) { $0 + $1.added }, removed: counts?.reduce(0) { $0 + $1.removed }))
            case .agentCompaction(let compaction) where !compaction.isRunning:
                close()
                items.append(.compaction)
            case .compaction:
                close()
                items.append(.compaction)
            default:
                break
            }
        }
        close()
        let content = AgentOutlineView.Content(items: items)
        if let popoverOutline { popoverOutline.show(content); sizeMarginPopover() }
        outlineGlyphs.show(glyphsShown ? content.glyphs : [])
        guard marginsShown else {
            outlineView.show(.init())
            outlineView.isHidden = true
            return
        }
        outlineView.show(content)
        if outlineView.isHidden, view.window != nil {
            outlineView.isHidden = false
            DS.Motion.appear(outlineView, distance: 0)
        } else {
            outlineView.isHidden = false
        }
    }

    /// From the column's edge to the glyphs: clear of the jump rail.
    static let glyphInset: CGFloat = DS.Spacing.s + JumpRail.width + DS.Spacing.m

    /// Room beside the column for the glyphs, though not for the margins: about 1,056 pt and
    /// wider. Narrower, the session pill and the server strip are what's left.
    private var hasRoomForGlyphs: Bool {
        let margin = (view.bounds.width - column.frame.width) / 2
        return margin >= Self.glyphInset + AgentMarginGlyphs.width + Self.marginOuterInset
    }

    fileprivate func installMarginGlyphs(beside column: NSLayoutGuide) {
        for glyphs in [nowGlyphs, outlineGlyphs] { view.addSubview(glyphs) }
        let top = ChromeHost.rowHeight + DS.Spacing.section - DS.Spacing.m
        NSLayoutConstraint.activate([
            nowGlyphs.leadingAnchor.constraint(equalTo: column.trailingAnchor, constant: Self.glyphInset),
            nowGlyphs.topAnchor.constraint(equalTo: view.topAnchor, constant: top),
            outlineGlyphs.trailingAnchor.constraint(equalTo: column.leadingAnchor, constant: -Self.glyphInset),
            outlineGlyphs.topAnchor.constraint(equalTo: view.topAnchor, constant: top),
        ])
        nowGlyphs.onClick = { [weak self] in self?.openFoldedNow() }
        outlineGlyphs.onClick = { [weak self] in self?.openFoldedOutline() }
    }

    /// The now margin, whole, beside its glyphs; it keeps up while open.
    private func openFoldedNow() {
        let now = AgentNowView()
        now.onOpenServer = nowView.onOpenServer
        now.onStopServer = nowView.onStopServer
        presentMarginPopover(now, from: nowGlyphs, edge: .minX)
        popoverNow = now
        refreshNowNow()
    }

    /// The outline, whole, beside its glyphs: a message goes to it, a change opens its sheet.
    private func openFoldedOutline() {
        let outline = AgentOutlineView()
        outline.onJump = { [weak self] index in
            self?.marginPopover?.close()
            self?.jump(toEntry: index)
        }
        outline.onOpenChange = { [weak self] id in
            self?.marginPopover?.close()
            self?.onOpenCheckpointRequested?(id)
        }
        outline.current = outlineView.current ?? jumpRail.current
        presentMarginPopover(outline, from: outlineGlyphs, edge: .maxX)
        popoverOutline = outline
        refreshOutline(messages: jumpRail.marks.isEmpty ? outlineMessagesForPopover() : jumpRail.marks)
    }

    /// The rail holds no marks for one message; the outline still has a row for it.
    private func outlineMessagesForPopover() -> [JumpRail.Mark] {
        (runner?.entries ?? []).enumerated().compactMap { index, entry in
            if case .userText(let text) = entry.kind { return .init(id: index, fraction: 0, text: text, state: nil) } else { return nil }
        }
    }

    /// Opens toward the conversation: the glyphs sit at the window's edges.
    private func presentMarginPopover(_ content: NSView, from anchor: NSView, edge: NSRectEdge) {
        marginPopover?.close()
        popoverNow = nil
        popoverOutline = nil
        let host = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: host.topAnchor, constant: DS.Spacing.xl),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -DS.Spacing.xl),
            content.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: DS.Spacing.xl),
            content.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -DS.Spacing.xl),
        ])
        let controller = NSViewController()
        controller.view = host
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !DS.Motion.reduceMotion
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: Self.marginWidth + DS.Spacing.xl * 2, height: 200)
        marginPopover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: edge)
        sizeMarginPopover()
    }

    /// As tall as what it holds, up to most of the window.
    private func sizeMarginPopover() {
        guard let popover = marginPopover, let content: NSView = popoverNow ?? popoverOutline else { return }
        let height: CGFloat
        if let now = content as? AgentNowView { height = now.contentHeight } else if let outline = content as? AgentOutlineView { height = outline.contentHeight } else { return }
        let limit = max(200, view.bounds.height * 0.7)
        popover.contentSize = NSSize(width: Self.marginWidth + DS.Spacing.xl * 2, height: min(limit, height + DS.Spacing.xl * 2))
    }

    var glyphsForTesting: String { "now \(nowGlyphs.stateForTesting)\noutline \(outlineGlyphs.stateForTesting)" }
    func openFoldedForTesting(_ which: String) { which == "now" ? openFoldedNow() : openFoldedOutline() }
    var marginPopoverForTesting: String {
        guard marginPopover?.isShown == true else { return "closed" }
        return popoverNow?.stateForTesting ?? popoverOutline?.stateForTesting ?? "empty"
    }

    var outlineForTesting: String { outlineView.isHidden ? "hidden" : outlineView.stateForTesting }
    func clickOutlineChangeForTesting(message id: Int) { outlineView.clickChangeForTesting(message: id) }

    /// Whether the stage has room for the margin beside the column. The column is centred in the
    /// whole stage either way: the margin takes only what's left beside it.
    private var hasRoomForMargins: Bool {
        let margin = (view.bounds.width - column.frame.width) / 2
        return margin >= Self.marginInset + Self.marginMinimumWidth + Self.marginOuterInset
    }

    /// Run on every layout: the margin follows the window's width and the bar's height.
    func layoutMargins() {
        guard isViewLoaded, nowBottom != nil else { return }
        let bottom = -(bottomObstruction + DS.Spacing.l)
        if nowBottom.constant != bottom { nowBottom.constant = bottom }
        if outlineBottom.constant != bottom { outlineBottom.constant = bottom }
        let shown = runner != nil && hasRoomForMargins
        if shown != marginsShown {
            marginsShown = shown
            // The servers move between Running and the strip above the composer.
            refreshAgentServers()
            refreshNowNow()
            // The outline and the jump rail trade places.
            scheduleJumpRailRefresh()
        }
        let glyphs = runner != nil && !shown && hasRoomForGlyphs
        if glyphs != glyphsShown {
            glyphsShown = glyphs
            if !glyphs { marginPopover?.close() }
            refreshNowNow()
            scheduleJumpRailRefresh()
        }
        applyNowVisibility(animated: false)
    }

    private func applyNowVisibility(animated: Bool) {
        let visible = marginsShown && !nowView.content.isEmpty
        guard nowView.isHidden == visible else { return }
        nowView.isHidden = !visible
        if visible, animated, view.window != nil { DS.Motion.appear(nowView, distance: 0) }
    }

    /// Once per burst of runner events: a streaming reply sends many.
    func scheduleNowRefresh() {
        guard isViewLoaded, !nowRefreshScheduled else { return }
        nowRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.nowRefreshScheduled = false
            self.refreshNowNow()
        }
    }

    /// Cheap: what the runner and `RunningServers` already hold, no git or disk.
    private func refreshNowNow() {
        guard isViewLoaded else { return }
        guard marginsShown || glyphsShown, let runner else {
            nowView.show(.init())
            nowGlyphs.show([])
            applyNowVisibility(animated: false)
            return
        }
        var content = AgentNowView.Content()
        content.status = Self.nowStatus(runner)
        content.plan = (runner as? ACPHarness)?.plan ?? []
        // Folded, the servers stay in the strip above the composer, with their buttons.
        if marginsShown, let projectPath {
            content.servers = RunningServers.shared.agentServers(inProject: URL(fileURLWithPath: projectPath), trackKey: attachedTrackKey ?? "")
        }
        content.subagents = runner.entries.compactMap { entry in
            guard case .subagent(let subagent) = entry.kind, subagent.state == .running else { return nil }
            return .init(title: subagent.title, type: subagent.agentType)
        }
        let hasSentMessage = runner.entries.contains { if case .userText = $0.kind { return true } else { return false } }
        let usage = runner.contextUsage()
        if hasSentMessage, runner.harnessName != nil, usage.windowTokens > 0 {
            content.context = .init(used: usage.usedTokens, window: usage.windowTokens, status: usage.status)
        }
        nowView.show(marginsShown ? content : .init())
        nowGlyphs.show(glyphsShown ? content.glyphs : [])
        if let popoverNow { popoverNow.show(content); sizeMarginPopover() }
        applyNowVisibility(animated: true)
    }

    /// The status line: working (since when, and on what), waiting on you, or stopped short.
    /// Nothing while the agent is idle or has finished.
    static func nowStatus(_ runner: any Harness) -> AgentNowView.Content.Status {
        switch runner.phase {
        case .streaming, .runningTools:
            return .working(since: (runner as? ACPHarness)?.turnStartedAt, step: currentStep(runner.entries))
        case .awaitingApproval:
            return .needsYou("Waiting for your answer")
        case .blocked(.stalled):
            return .failed("No word from the agent for a while")
        case .blocked(.roundTripLimit):
            return .needsYou("Paused after many steps. Send a message to continue")
        case .blocked(.budgetReached):
            return .needsYou("This month's budget is reached")
        case .blocked(.failed):
            return .failed("The turn ended in an error")
        case .idle, .finishedTurn:
            return .none
        }
    }

    /// What the agent is running now: the latest step of the turn still under way.
    static func currentStep(_ entries: [RunTranscriptEntry]) -> String? {
        for entry in entries.reversed() {
            switch entry.kind {
            case .userText: return nil
            case .agentCommand(let command) where command.isRunning && !command.runsInBackground:
                return command.command
            // A pending tool has only its kind's name yet ("Terminal"): the step is the one
            // under way.
            case .agentTool(let tool) where tool.status == .inProgress:
                return tool.title
            case .subagent(let subagent) where subagent.state == .running:
                return "Subagent: \(subagent.title)"
            default: continue
            }
        }
        return nil
    }

    var marginStateForTesting: String {
        view.layoutSubtreeIfNeeded()
        return (["shown \(marginsShown)", "visible \(!nowView.isHidden)", "column-x \(Int(column.frame.minX))",
                 "column-width \(Int(column.frame.width))", "outline-visible \(!outlineView.isHidden)", "rail-shown \(!jumpRail.isHidden)",
                 "glyphs-now \(nowGlyphs.stateForTesting)", "glyphs-outline \(outlineGlyphs.stateForTesting)", "popover \(marginPopoverForTesting.replacingOccurrences(of: "\n", with: " / "))"]
                 + [nowView.stateForTesting].filter { !$0.isEmpty }
                 + (outlineView.isHidden ? [] : outlineView.stateForTesting.split(separator: "\n").map { "outline \($0)" }))
            .joined(separator: "\n")
    }
    var nowRebuildsForTesting: Int { nowView.rebuildsForTesting }
}

/// Agent's top row: the conversation's title.
final class AgentHeaderView: NSView, TopRowFilling {
    private weak var title: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(title: NSView) {
        guard self.title !== title else { return }
        title.removeFromSuperview()
        title.translatesAutoresizingMaskIntoConstraints = false
        addSubview(title)
        self.title = title
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -DS.Spacing.l),
            title.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            title.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
    }
}

extension ThinkWorkspaceViewController: StageChromeProviding {
    var scrollViewUnderTopRow: NSScrollView? { loadViewIfNeeded(); return transcriptScroll }
    var topRowContent: NSView? {
        loadViewIfNeeded()
        conversationTitle.font = DS.Text.caption()
        conversationTitle.textColor = .secondaryLabelColor
        conversationTitle.lineBreakMode = .byTruncatingTail
        conversationTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshConversationTitle()
        header.install(title: conversationTitle)
        return header
    }

    var barAccessories: (leading: NSView?, trailing: NSView?) {
        loadViewIfNeeded()
        return (changesGroup, sessionGroup)
    }

    /// The pills' type: the bar's own 13 pt medium when they sit in it, so every piece of the
    /// bar reads at one size; composer-caption size above the composer.
    private var pillFont: NSFont { pillsDocked ? DS.Text.body(.medium) : DS.Text.caption(.medium) }

    /// Docked: the pills live in the window's bar row and the editing chip takes the composer's
    /// leading corner. Undocked: back above the composer, where they were.
    func setAccessoriesDocked(_ docked: Bool) {
        loadViewIfNeeded()
        pillsDocked = docked
        // In the bar they are bar pieces: 40 pt glass capsules (36 pt chip + the glass's 2 pt
        // rim), the same height as the track pill and the stage control beside them.
        let chipHeight: CGFloat = docked ? ChromeHost.barHeight - 4 : 24
        for chip in [changesPill, sessionPill] { chip.setHeight(chipHeight); chip.font = pillFont }
        for glass in [changesPillGlass, sessionPillGlass] { DS.setGlassCornerRadius(glass, (chipHeight + 4) / 2) }
        pillModeTint.layer?.cornerRadius = (chipHeight + 4) / 2
        refreshChangesPill()
        refreshSessionPill()
        if !docked {
            for group in [changesGroup, sessionGroup] where group.superview !== view {
                group.removeFromSuperview()
                view.addSubview(group, positioned: .below, relativeTo: queueStrip)
            }
        }
        NSLayoutConstraint.deactivate(undockedPillConstraints + [editingChipLeading])
        editingChipLeading = docked
            ? editingChip.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: DS.Spacing.xs)
            : editingChip.leadingAnchor.constraint(equalTo: changesPill.trailingAnchor, constant: DS.Spacing.xl + DS.Spacing.s * 2)
        if !docked { NSLayoutConstraint.activate(undockedPillConstraints) }
        editingChipLeading.isActive = true
        view.needsLayout = true
    }

    func setBottomObstruction(_ height: CGFloat) {
        loadViewIfNeeded()
        bottomObstruction = height
        composerBottom.constant = -composerGap
        view.needsLayout = true
    }
}

/// A checkpoint's place in the transcript: nothing to see, no height (its changes are in the
/// outline).
private final class CheckpointPlaceholder: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 0).isActive = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// "Conversation compacted…", and Undo beside it.
/// An outside agent's compaction: a rule across the column, "Compacting conversation…" with a
/// ring while it runs, then what the context went from and to.
final class CompactionDividerView: NSStackView {
    private let label = NSTextField(labelWithString: "")
    private let ring = ProgressRing()

    init(compaction: CompactionPresentation) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = DS.Spacing.s
        translatesAutoresizingMaskIntoConstraints = false
        let rules = (0..<2).map { _ -> NSView in
            let rule = NSView()
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.bindLayerBackground(DS.Color.hairline)
            rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
            rule.setContentHuggingPriority(.init(1), for: .horizontal)
            return rule
        }
        label.font = DS.Text.caption(.medium)
        label.textColor = .secondaryLabelColor
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [rules[0], ring, label, rules[1]] as [NSView] { addArrangedSubview(view) }
        rules[0].widthAnchor.constraint(equalTo: rules[1].widthAnchor).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update(compaction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ compaction: CompactionPresentation) {
        ring.isHidden = !compaction.isRunning
        if compaction.isRunning {
            label.stringValue = "Compacting conversation\u{2026}"
        } else {
            var text = compaction.automatic ? "Compacted automatically" : "Compacted"
            if let before = compaction.tokensBefore, let after = compaction.tokensAfter {
                text += " \u{00B7} \(UsageFormatting.tokens(before)) \u{2192} \(UsageFormatting.tokens(after)) tokens"
            }
            label.stringValue = text
            toolTip = "The agent works from a summary of the conversation above."
        }
        setAccessibilityLabel(label.stringValue)
    }

    var textForTesting: String { label.stringValue }
}

private final class CompactionLineView: NSStackView {
    var onUndo: (() -> Void)?

    init(text: String, canUndo: Bool) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .firstBaseline
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = DS.Text.body()
        label.textColor = .tertiaryLabelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addArrangedSubview(label)
        if canUndo {
            let undo = NSButton(title: "Undo", target: self, action: #selector(undo))
            undo.bezelStyle = .inline
            undo.controlSize = .small
            undo.setAccessibilityHelp("Brings back the full conversation for the next message")
            undo.setContentHuggingPriority(.required, for: .horizontal)
            addArrangedSubview(undo)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func undo() { onUndo?() }
}

/// An outside agent's permission prompt: what it wants to do, and its own options as buttons —
/// the allow options first and emphasised. Once answered, the choice replaces the buttons.
private final class PermissionRequestView: NSView {
    var onChoose: ((String) -> Void)?
    private let buttonRow = NSStackView()
    private let choiceLabel = NSTextField(labelWithString: "")
    private let keyHint = NSTextField(labelWithString: "")

    init(presentation: PermissionPresentation) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.surface
        bindLayerBackground(DS.Color.raised)
        let title = NSTextField(wrappingLabelWithString: presentation.title)
        title.font = DS.Text.body(.semibold)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = DS.Spacing.m
        let ordered = presentation.options.sorted { lhs, rhs in
            func rank(_ option: PermissionPresentation.Option) -> Int {
                switch option.kind { case .allowOnce: 0; case .allowAlways: 1; case .rejectOnce: 2; case .rejectAlways: 3; case nil: 4 }
            }
            return rank(lhs) < rank(rhs)
        }
        for (index, option) in ordered.enumerated() {
            let button = NSButton(title: option.name, target: self, action: #selector(chose(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.identifier = NSUserInterfaceItemIdentifier(option.id)
            buttonRow.addArrangedSubview(button)
        }
        choiceLabel.font = DS.Text.caption(.medium)
        choiceLabel.textColor = .secondaryLabelColor
        choiceLabel.isHidden = true
        buttonRow.addArrangedSubview(choiceLabel)
        // What the keys do, from the composer: Return and Escape answer the prompt waiting.
        let hints = [presentation.keyAllow.map { "\u{21A9} \($0.name)" }, presentation.keyDeny.map { "esc \($0.name)" }].compactMap { $0 }
        keyHint.stringValue = hints.joined(separator: "   ")
        keyHint.font = DS.Text.caption()
        keyHint.textColor = .tertiaryLabelColor
        keyHint.isHidden = hints.isEmpty
        buttonRow.addArrangedSubview(keyHint)
        let stack = NSStackView(views: [title, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.m
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            title.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -24),
        ])
        if let chosen = presentation.chosenOptionName { showChoice(chosen) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Permission request: \(presentation.title)")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showChoice(_ name: String) {
        for view in buttonRow.arrangedSubviews where view is NSButton { view.isHidden = true }
        keyHint.isHidden = true
        choiceLabel.stringValue = name
        choiceLabel.isHidden = false
    }

    @objc private func chose(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        onChoose?(id)
    }
}

