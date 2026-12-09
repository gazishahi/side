import Foundation

private final class WeakHarness: @unchecked Sendable {
    weak var value: ACPHarness?
    init(_ value: ACPHarness) { self.value = value }
}

/// A track's conversation run by an outside agent over the Agent Client Protocol
/// (`SIDE_RFC_BYO_HARNESS.md`). The agent's replies, reasoning and tool activity stream into the
/// same transcript Heron fills; its permission prompts become cards (step 2).
///
/// Step 3 offers the agent Side's files and terminals:
/// - **Reads** (`fs/read_text_file`) are contained to the worktree and see unsaved buffers; what
///   was served is remembered as that file's base.
/// - **Writes** (`fs/write_text_file`) go through `ProposedEditApplier`. One approval per edit
///   (D9): a write the user already allowed through the agent's permission card applies without
///   a second card; an unannounced write follows the track's autonomy exactly as Heron's edits
///   do — Full applies, Manual and Guarded show a card. A write whose base moved is refused.
/// - **Terminals** (`terminal/*`) are their own Run tabs (`ACPTerminalHost`).
/// - **Every turn that changed files ends in a checkpoint**, however the files were written —
///   staging what the agent touched plus what newly became dirty, minus what the user saved
///   during the turn (`UserSaveLog`).
@MainActor
public final class ACPHarness: Harness {
    public let trackKey: String
    public let agent: ACPAgent
    public var harnessName: String? { agent.displayName }

    public private(set) var entries: [RunTranscriptEntry] = []
    public private(set) var phase: AgentRunPhase = .idle
    public private(set) var needsYouSince: Date?
    public var activity: AgentActivity { AgentActivity(phase: phase, hasUnseenCompletion: hasUnseenCompletion) }
    public var hasCommandAwaitingApproval: Bool { !pendingPermissions.isEmpty || !pendingWrites.isEmpty || !pendingSpawnApprovals.isEmpty }
    public var appliedEditCounts: [(path: String, added: Int, removed: Int)] {
        appliedCounts.map { (path: $0.key, added: $0.value.added, removed: $0.value.removed) }.sorted { $0.path < $1.path }
    }
    /// Past conversations with this agent on this track (filed by New Conversation).
    public var archivedConversations: [ArchivedConversation] {
        sessionStore?.outsideArchives(trackKey: trackKey, agentId: agent.id) ?? []
    }
    public var runningUserTaskName: String? { nil }
    public var pendingUserTaskProposalId: UUID? { nil }

    /// Readiness is only known once the agent has been looked for, which takes a login-shell
    /// spawn; until a launch fails, sending is allowed and a missing agent is reported inline.
    public var isReadyToSend: Bool { true }
    public var notReadyReason: String { "" }

    private let launchProvider: @Sendable () -> ACPLaunch?
    private let rootProvider: () -> URL
    private let bridgeProvider: () -> WorkspaceBridge
    private let modeProvider: () -> AgentMode
    private let sessionStore: AgentSessionStore?
    private let terminalHostProvider: () -> ACPTerminalHost?
    /// Identifies this harness's terminals to the host, so Stop ends exactly these.
    private let ownerId = UUID()
    /// Files a checkpoint under this conversation — an outside session has no `AgentSession`.
    private var conversationId = UUID()
    private var observers: [UUID: (AgentRunEvent) -> Void] = [:]
    private var hasUnseenCompletion = false
    private var connection: ACPConnection?
    /// The agent's process: the servers it starts for the project run under it (RunningServers).
    public var agentProcessID: pid_t? { connection?.processID }
    private var sessionId: String?
    private var streamingIndex: Int?
    /// The line saying the agent is retrying its provider, updated in place; one per turn.
    private var retryIndex: Int?
    private var thinkingIndex: Int?
    private var toolEntryIndex: [String: Int] = [:]
    /// Subagents by their Agent tool call's id, and their steps' places by the steps' ids.
    private var subagentEntryIndex: [String: Int] = [:]
    private var subagentStepIndex: [String: Int] = [:]
    /// A compaction in progress, by its tool call's id.
    private var compactionIndex: [String: Int] = [:]
    /// Command cards whose output changed since the last redraw.
    private var pendingCommandRedraws: Set<Int> = []
    /// Permission cards waiting for an answer: entry id → the agent's request, and the files its
    /// tool call names (a write to one of them, once allowed, needs no second card — D9).
    private struct PendingPermission { let requestId: Any; let paths: Set<String> }
    private var pendingPermissions: [UUID: PendingPermission] = [:]
    /// The agent's message being streamed, by its id (ACP `messageId`), and one not shown because
    /// it repeats the one before it.
    private var agentMessageId: String?
    private var repeatedMessageId: String?

    /// The agent's last message since the user's last one.
    private var lastAgentMessageThisTurn: String? {
        for entry in entries.reversed() {
            switch entry.kind {
            case .assistantText(let text): return text
            case .userText: return nil
            default: continue
            }
        }
        return nil
    }

    /// Questions waiting on the user: their entry, and the request to answer.
    private var pendingQuestions: [UUID: Any] = [:]
    /// Edit cards for unannounced writes, waiting on Apply/Reject: entry id → request and edit.
    private var pendingWrites: [UUID: (requestId: Any, edit: ProposedEdit)] = [:]
    /// Absolute paths the user allowed the agent to change, through its own permission card.
    private var grantedPaths: Set<String> = []
    /// Absolute path → the content the agent was last shown (a read, or a diff's `oldText`) —
    /// the base a later write must still match.
    private var bases: [String: String] = [:]
    /// Tool call id → its kind and the absolute paths it names.
    private var toolCalls: [String: (kind: String?, paths: Set<String>)] = [:]
    // The turn in flight, for its checkpoint.
    private var turnBaseline: Set<String>?
    /// The turn's baseline couldn't be read (git status failed): see `stageAndCommit`.
    private var turnBaselineUnknown = false
    /// When the running turn began: the Agent stage's margin counts from it.
    public private(set) var turnStartedAt = Date()
    /// Worktree-relative paths the agent is known to have changed this turn.
    private var turnTouched: Set<String> = []
    private var turnCommands: [String] = []
    private var turnPrompt = ""
    private var appliedCounts: [String: (added: Int, removed: Int)] = [:]
    private var usage: (used: Int, size: Int)?
    /// The agent's own settings — model, effort, mode — from its session (plan step 4, D6).
    public private(set) var agentOptions: [HarnessOption] = []
    /// How each option is changed: ACP `configOptions` are set with `session/set_config_option`;
    /// agents that predate them use `session/set_mode` / `session/set_model`.
    enum OptionBacking: Equatable { case config, mode, model }
    private var optionBacking: [String: OptionBacking] = [:]
    /// The account the agent reports (`_auth/status_update`) — which one pays matters.
    public private(set) var accountLabel: String?
    /// The track's remembered choices (option id → value), re-applied to each new session.
    private let preferredOptions: () -> [String: String]
    private let onOptionChanged: (String, String) -> Void
    // Durability (plan step 5): Side's own record, and the agent's session to reopen.
    private var logURL: URL? { sessionStore?.outsideLogURL(trackKey: trackKey, agentId: agent.id) }
    /// Entries already in the record; everything after is written when it's final.
    private var persistedCount = 0
    private var headerWritten = false
    /// The agent's session this conversation last ran in, to reopen with `session/load`.
    private var storedAgentSessionId: String?
    /// The agent said it can reopen a session (`agentCapabilities.loadSession`).
    private var agentCanLoadSession = false
    /// The agent takes instructions from its client, added to its own (`sessionCapabilities.systemPrompt`).
    private var agentTakesSystemPrompt = false

    /// What Side adds to such an agent's instructions: what its transcript draws. Asked for a
    /// diagram, Claude Code drew one in text characters, not knowing Side draws Mermaid (2026-12-07).
    static let clientInstructions = """
        You're working inside Side, a Mac app that shows your replies as rendered Markdown. When a \
        diagram would help, write it as a ```mermaid code block: Side draws it. Don't draw diagrams \
        or tables with text characters; use Mermaid for diagrams and Markdown tables for tables.
        """

    /// `systemPrompt` for opening a session, when the agent takes one.
    private var systemPromptParams: [String: Any] {
        guard agentTakesSystemPrompt else { return [:] }
        return ["systemPrompt": ["mode": "append", "content": [["type": "text", "text": Self.clientInstructions]]]]
    }
    /// While the agent replays a reopened session's history: Side's record already shows it.
    private var replaying = false
    /// The replay is drawn after all: a session Side has no record of, opened from the agent's
    /// list (SIDE_RFC_SHARED_CLAUDE_SESSIONS.md).
    private var drawingReplay = false
    /// A chat picked from the list is being read back in: the stage says so meanwhile.
    public var isOpeningChat: Bool { drawingReplay }
    /// The replayed user message still arriving, in chunks.
    private var replayUserIndex: Int?
    /// The agent can list its sessions for a folder (`sessionCapabilities.list`).
    private var agentCanListSessions = false
    /// The agent copies a conversation up to a position into a new session (`session/fork`).
    private var agentCanFork = false
    /// The position before each user message the agent announced (`cursor_update`), by the
    /// message's `sourceTurnId`: where `session/fork` starts an edit of it.
    private var cursors: [UUID: String] = [:]
    /// The agent's todo list for this conversation, as it last reported it (ACP `plan`).
    public private(set) var plan: [AgentPlanItem] = []
    /// The agent's slash commands, as it last listed them (ACP `available_commands_update`). Kept
    /// across a new conversation until the new session lists its own, so `/` doesn't go empty.
    public private(set) var availableCommands: [AgentCommand] = []
    // Side's tools for the agent over MCP (multi-agent RFC step 1).
    private let toolServer: SideToolServer?
    private let trackContext: @MainActor @Sendable () -> [AgentTrackSummary]
    private var toolServerRegistration: (url: URL, token: String)?
    private let coordinatorProvider: () -> (any TrackCoordinating)?
    /// The project this conversation's tokens are filed under (Settings › Usage).
    private let usageProjectPath: String?
    /// Side's own approval cards for a coordinator's spawns (M1), by entry id.
    private var pendingSpawnApprovals: [UUID: @Sendable (Bool) -> Void] = [:]
    /// When the user last allowed a coordinator tool call (`create_subtrack`,
    /// `promote_subtrack`) on the agent's own permission card: that approval covers Side's too
    /// (D9, one approval per action).
    private var coordinatorGrants: [String: Date] = [:]
    /// The agent accepts MCP servers over HTTP (`agentCapabilities.mcpCapabilities.http`).
    private var agentTakesHTTPTools = false
    /// The PATH the agent runs with, to resolve the user's MCP server commands against.
    private var launchSearchPath: String?
    /// How the agent was asked to sign in (Settings › Agents), for agents that ask.
    private var signIn: ACPAgent.SignIn = .subscription
    /// Sends waiting for the session that's being opened (by a send, or by `prepareSession`);
    /// called with nil when it couldn't be.
    private var sessionWaiters: [(String?) -> Void] = []
    /// Fires when a turn has gone silent too long (`stallInterval`).
    private lazy var stallWatchdog = Watchdog(interval: { [weak self] in self?.stallInterval ?? 180 }, fire: { [weak self] in self?.stallFired() })
    /// `terminal/wait_for_exit` calls still waiting on a command — silence then is a command
    /// running, not a hang.
    private var waitingOnTerminals = 0
    /// Longer than Heron's 90 s: an outside agent can think or run its own tools without
    /// streaming anything for a while.
    var stallInterval: TimeInterval = 180
    /// The agent is being found and launched; a second send waits for that to finish.
    private var starting = false

    public init(trackKey: String, agent: ACPAgent, launchProvider: @escaping @Sendable () -> ACPLaunch?, rootProvider: @escaping () -> URL,
                bridgeProvider: @escaping () -> WorkspaceBridge = { .none }, modeProvider: @escaping () -> AgentMode = { .default },
                sessionStore: AgentSessionStore? = nil, terminalHost: @escaping () -> ACPTerminalHost? = { nil },
                preferredOptions: @escaping () -> [String: String] = { [:] }, onOptionChanged: @escaping (String, String) -> Void = { _, _ in },
                toolServer: SideToolServer? = nil, trackContext: @escaping @MainActor @Sendable () -> [AgentTrackSummary] = { [] },
                coordinatorProvider: @escaping () -> (any TrackCoordinating)? = { nil }, usageProjectPath: String? = nil) {
        self.trackKey = trackKey
        self.agent = agent
        self.launchProvider = launchProvider
        self.rootProvider = rootProvider
        self.bridgeProvider = bridgeProvider
        self.modeProvider = modeProvider
        self.sessionStore = sessionStore
        self.terminalHostProvider = terminalHost
        self.preferredOptions = preferredOptions
        self.onOptionChanged = onOptionChanged
        self.toolServer = toolServer
        self.trackContext = trackContext
        self.coordinatorProvider = coordinatorProvider
        self.usageProjectPath = usageProjectPath
        agentOptions = seededOptions()
        restoreFromLog()
    }

    // MARK: The record (plan step 5)

    /// The conversation as Side last showed it, so a relaunch (or the track being shown again)
    /// brings it back rather than an empty Think.
    private func restoreFromLog() {
        guard let url = logURL else { return }
        let contents = OutsideSessionLog.read(url)
        guard contents.conversationId != nil || !contents.entries.isEmpty else { return }
        // Each message gets its handle again, and its position where the record kept one.
        cursors.removeAll()
        entries = contents.entries.enumerated().map { index, entry in
            guard case .userText(let text) = entry.kind, !text.hasPrefix("/") else { return entry }
            let handle = UUID()
            if let cursor = contents.cursors[index] { cursors[handle] = cursor }
            return RunTranscriptEntry(kind: entry.kind, createdAt: entry.createdAt, sourceTurnId: handle)
        }
        persistedCount = entries.count
        headerWritten = true
        if let id = contents.conversationId { conversationId = id }
        storedAgentSessionId = contents.agentSessionId
        recountApplied()
    }

    /// The changes pill: what the checkpoints in this conversation changed. Those whose line is
    /// in it, not those made under its id: an edit keeps the earlier part of a conversation under
    /// a new id, and its checkpoints were left out of the count (2026-12-06).
    private func recountApplied() {
        appliedCounts.removeAll()
        let shown = Set(entries.compactMap { entry -> UUID? in if case .checkpoint(let id, _) = entry.kind { return id } else { return nil } })
        for checkpoint in sessionStore?.checkpoints(forTrackKey: trackKey) ?? [] where shown.contains(checkpoint.id) || checkpoint.agentSessionId == conversationId {
            for change in checkpoint.fileChanges {
                let existing = appliedCounts[change.path] ?? (0, 0)
                appliedCounts[change.path] = (existing.added + change.added, existing.removed + change.removed)
            }
        }
    }

    /// Appends every finished entry not yet in the record. Stops at a card still waiting for an
    /// answer: it's written once decided.
    private func persistNewEntries() {
        guard let url = logURL else { return }
        var records: [OutsideSessionLog.Record] = []
        if !headerWritten {
            records.append(.init(kind: .header, conversationId: conversationId, agentId: agent.id, agentSessionId: sessionId))
            headerWritten = true
        }
        while persistedCount < entries.count {
            let entry = entries[persistedCount]
            switch entry.kind {
            case .permissionRequest(let p) where p.chosenOptionName == nil: break
            case .question(let q) where q.outcome == nil: break
            case .proposal(let p) where p.resolution == nil: break
            case .agentCommand(let c) where c.isRunning: break
            case .subagent(let s) where s.isRunning: break
            case .agentCompaction(let c) where c.isRunning: break
            default:
                if let record = OutsideSessionLog.record(for: entry) { records.append(record) }
                if let handle = entry.sourceTurnId, let cursor = cursors[handle] { records.append(.init(kind: .cursor, text: cursor)) }
                persistedCount += 1
                continue
            }
            break
        }
        OutsideSessionLog.append(records, to: url)
    }

    /// The agent's session id, recorded so the next launch can reopen it.
    private func recordAgentSession(_ id: String) {
        guard id != storedAgentSessionId else { return }
        storedAgentSessionId = id
        guard let url = logURL else { return }
        persistNewEntries() // the header first, if this is a new record
        OutsideSessionLog.append([.init(kind: .header, conversationId: conversationId, agentSessionId: id)], to: url)
    }

    // MARK: Last-known settings

    /// The agent's settings as last seen (any track), with this track's remembered choices on
    /// top — so the pill can say "Claude Code · Opus 5.5" the moment a track is shown, before the
    /// agent has started. Replaced by the real list as soon as a session opens.
    private var knownOptionsKey: String { "SideACPKnownOptions.\(agent.id)" }

    private func seededOptions() -> [HarnessOption] {
        guard let data = HeronDefaults.store.data(forKey: knownOptionsKey),
              var options = try? JSONDecoder().decode([HarnessOption].self, from: data) else { return [] }
        let preferred = preferredOptions()
        for index in options.indices {
            if let value = preferred[options[index].id], options[index].choices.contains(where: { $0.value == value }) {
                options[index].current = value
            }
        }
        return options
    }

    private func rememberKnownOptions() {
        guard !agentOptions.isEmpty, let data = try? JSONEncoder().encode(agentOptions) else { return }
        HeronDefaults.store.set(data, forKey: knownOptionsKey)
    }

    // MARK: Observation

    @discardableResult
    public func addObserver(_ observer: @escaping (AgentRunEvent) -> Void) -> UUID {
        let token = UUID()
        observers[token] = observer
        return token
    }

    public func removeObserver(_ token: UUID) { observers.removeValue(forKey: token) }

    private func notify(_ event: AgentRunEvent) { for observer in observers.values { observer(event) } }

    private func setPhase(_ newPhase: AgentRunPhase) {
        guard phase != newPhase else { return }
        let wasNeedsYou = activity == .needsYou
        phase = newPhase
        // Waiting on the user isn't the agent hanging.
        if newPhase == .awaitingApproval { disarmStallTimer() } else if newPhase == .streaming || newPhase == .runningTools { armStallTimer() }
        let isNeedsYou = activity == .needsYou
        if isNeedsYou, !wasNeedsYou { needsYouSince = Date() } else if !isNeedsYou { needsYouSince = nil }
        notify(.phaseChanged)
    }

    @discardableResult
    private func append(_ kind: RunTranscriptEntry.Kind) -> Int {
        // A message the user wrote gets a handle an edit names it by; a slash command is no
        // message to the agent's history (Claude Code keeps no user message for it).
        var handle: UUID?
        if case .userText(let text) = kind, !text.hasPrefix("/") { handle = UUID() }
        entries.append(RunTranscriptEntry(kind: kind, sourceTurnId: handle))
        let index = entries.count - 1
        notify(.appended(index))
        return index
    }

    private func replace(_ index: Int, _ kind: RunTranscriptEntry.Kind) {
        guard entries.indices.contains(index) else { return }
        entries[index].kind = kind
        notify(.updated(index))
    }

    // MARK: Sending

    public func send(_ text: String, attachments: [AgentImageAttachment]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A picture on its own is a message too.
        guard !trimmed.isEmpty || !attachments.isEmpty, !phase.isBusy else { return }
        // The monthly budget stops outside agents too (2026-09-30 audit, H11: they kept spending
        // after Heron stopped). Their own spend can't be priced, which the message says.
        if case .exceeded(let spent, let limit) = UsageBudget.status() {
            append(.userText(trimmed))
            append(.failure(UsageBudget.blockedMessageForOutsideAgent(spent: spent, limit: limit)))
            persistNewEntries()
            setPhase(.blocked(.budgetReached))
            return
        }
        if !trimmed.isEmpty { append(.userText(trimmed)) }
        for image in attachments { if let data = Data(base64Encoded: image.base64) { append(.userImage(data)) } }
        retryIndex = nil
        persistNewEntries()
        streamingIndex = nil
        thinkingIndex = nil
        setPhase(.streaming)
        turnPrompt = trimmed.isEmpty ? "Image" : trimmed
        turnTouched = []
        turnCommands = []
        turnStartedAt = Date()
        grantedPaths = []
        // What was already dirty before the agent starts — the checkpoint won't claim it. One
        // git spawn, off the main thread, before the prompt goes out.
        let root = rootProvider().path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let baseline = GitPaths.dirtyPaths(cwd: root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.turnBaseline = baseline ?? []
                    self.turnBaselineUnknown = baseline == nil
                    self.withSession { [weak self] sessionId in
                        self?.prompt(trimmed, images: attachments, sessionId: sessionId)
                    }
                }
            }
        }
    }

    /// The agent takes a message into its running turn (`_session/steering`): it reads it at
    /// once, cutting short what it's writing; a command it's running moves to the background.
    public private(set) var canSteer = false

    /// A message into the running turn (SIDE_RFC_AGENT_STAGE_POLISH.md, step 5). With no turn
    /// running it's sent as a message of its own. Only for an agent that `canSteer`: one that
    /// can't has nothing to take it, and the caller stops the turn first.
    public func steer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard canSteer, phase.isBusy || phase == .awaitingApproval, let sessionId else { return send(trimmed, attachments: []) }
        connection?.request("_session/steering", params: [
            "sessionId": sessionId,
            "prompt": [["type": "text", "text": trimmed]],
            // Nothing running after all: say so, and it's sent as a prompt, whose turn Side follows.
            "_meta": ["steering": ["idleBehavior": "promptRequired"]],
        ]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value) where (value as? [String: Any])?["outcome"] as? String == "injected":
                // What the agent says next answers this: a bubble of its own, under it.
                self.streamingIndex = nil
                self.thinkingIndex = nil
                self.append(.userText(trimmed))
                self.persistNewEntries()
            case .success:
                self.send(trimmed, attachments: [])
            case .failure(let error):
                self.append(.failure("Couldn't add that to the running turn: \(error.localizedDescription)"))
            }
        }
    }

    /// The agent takes pictures in a prompt (`agentCapabilities.promptCapabilities.image`).
    public private(set) var takesImages = false

    /// Claude Code said Remote Control is on for this session: it can be continued from
    /// claude.ai/code or the Claude app.
    public private(set) var remoteControl = false

    /// The prompt's content blocks: ACP image blocks (base64 and its type), then the text.
    static func promptBlocks(_ text: String, images: [AgentImageAttachment]) -> [[String: Any]] {
        images.map { ["type": "image", "data": $0.base64, "mimeType": $0.mediaType] }
            + (text.isEmpty ? [] : [["type": "text", "text": text]])
    }

    private func prompt(_ text: String, images: [AgentImageAttachment] = [], sessionId: String) {
        // An agent that can't take pictures gets the text, and the transcript says what was left out.
        var images = images
        if !images.isEmpty, !takesImages {
            append(.meta("\(agent.displayName) doesn't take images: sent without \(images.count == 1 ? "the image" : "the \(images.count) images")."))
            images = []
            guard !text.isEmpty else { return finishTurn(stopReason: "end_turn") }
        }
        // Claude Code keeps a session only once something is sent in it, so it becomes the
        // conversation's now: an empty one, kept at session/new, couldn't be reopened and took the
        // place of the one that remembered (2026-12-07).
        recordAgentSession(sessionId)
        armStallTimer()
        connection?.request("session/prompt", params: [
            "sessionId": sessionId,
            "prompt": Self.promptBlocks(text, images: images),
        ]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                let stopReason = (value as? [String: Any])?["stopReason"] as? String ?? "end_turn"
                self.recordUsage((value as? [String: Any])?["usage"] as? [String: Any])
                self.finishTurn(stopReason: stopReason)
            case .failure(let error):
                self.fail(error.localizedDescription)
            }
        }
    }

    /// The turn's tokens, filed like Heron's so a track's (and a coordinator's) spend adds up
    /// across agents. Model is the agent's own id for it ("opus[1m]"); Side has no price for
    /// those, so spend shows as tokens.
    private func recordUsage(_ usage: [String: Any]?) {
        guard let usage, let projectPath = usageProjectPath else { return }
        func int(_ key: String) -> Int { (usage[key] as? NSNumber)?.intValue ?? 0 }
        let input = int("inputTokens"), output = int("outputTokens"), cached = int("cachedReadTokens")
        guard input + output + cached > 0 else { return }
        let model = agentOptions.first { $0.category == .model }?.current ?? agent.id
        UsageStore.shared.record(projectPath: projectPath, trackKey: trackKey, providerId: "acp:\(agent.id)", modelId: model,
                                 usage: TokenUsage(inputTokens: input, outputTokens: output, cachedInputTokens: cached))
    }

    private func finishTurn(stopReason: String) {
        disarmStallTimer()
        settleRunningCommands()
        streamingIndex = nil
        thinkingIndex = nil
        answerPendingPermissions(with: nil)
        settlePendingWrites(reason: "The turn ended before this edit was decided. The file is unchanged.")
        // Whatever the turn changed is checkpointed, cancelled or not — Stop doesn't undo writes
        // that already landed, and they stay reviewable and reversible (D1).
        checkpointTurn()
        defer { persistNewEntries() }
        switch stopReason {
        case "cancelled":
            setPhase(.idle)
            return
        case "refusal": append(.meta("\(agent.displayName) declined to continue."))
        case "max_tokens": append(.meta("\(agent.displayName) stopped at its output limit. Send another message to continue."))
        case "max_turn_requests": append(.meta("\(agent.displayName) reached its turn limit. Send another message to continue."))
        default: break
        }
        hasUnseenCompletion = true
        setPhase(.finishedTurn)
    }

    private func fail(_ message: String) {
        disarmStallTimer()
        settleRunningCommands()
        streamingIndex = nil
        thinkingIndex = nil
        answerPendingPermissions(with: nil)
        settlePendingWrites(reason: "The agent stopped before this edit was decided. The file is unchanged.")
        checkpointTurn()
        append(.failure(message))
        persistNewEntries()
        setPhase(.blocked(.failed))
    }

    // MARK: Session

    /// Launches the agent, negotiates the protocol, and opens a session in the track's worktree
    /// — once; later messages reuse it.
    private func withSession(_ body: @escaping (String) -> Void) {
        withSessionOrFailure { id in if let id { body(id) } }
    }

    private func withSessionOrFailure(_ body: @escaping (String?) -> Void) {
        if let sessionId, connection?.isRunning == true { body(sessionId); return }
        sessionWaiters.append(body)
        // Already being opened (by `prepareSession`, or an earlier send): join it.
        guard !starting else { return }
        starting = true
        stoppedBySide = false
        if let connection, connection.isRunning {
            openSession(on: connection)
            return
        }
        let launchProvider = self.launchProvider
        let agent = self.agent
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Finding the agent asks the login shell, so it stays off the main thread.
            let launch = launchProvider()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let launch else {
                        self.sessionFailed("\(agent.displayName) isn't installed, or isn't on your shell's PATH. Install it with:\n\n\(agent.installHint)")
                        return
                    }
                    self.start(launch)
                }
            }
        }
    }

    /// Opens the session before the first message so the agent's settings show in the pill.
    public func prepareSession() {
        guard sessionId == nil || connection?.isRunning != true, !starting, !phase.isBusy else { return }
        withSession { _ in }
    }

    private func sessionReady(_ id: String) {
        starting = false
        let waiters = sessionWaiters
        sessionWaiters.removeAll()
        for waiter in waiters { waiter(id) }
    }

    /// The session couldn't be opened. With a message waiting it's that turn's failure; opened
    /// ahead of time (nothing sent) it's a note, not a failed run.
    private func sessionFailed(_ message: String) {
        starting = false
        drawingReplay = false
        let waiters = sessionWaiters
        sessionWaiters.removeAll()
        for waiter in waiters { waiter(nil) }
        // Side stopped it (the conversation closed while the agent was starting): nothing to
        // report. Its pending requests fail with "The agent was stopped." as the process goes,
        // and whether that beat the reply was a matter of timing: under load a notice was left
        // in the record (ACPFileTerminalTests, 2026-10-01).
        guard !stoppedBySide else { return }
        if phase.isBusy { fail(message) } else { append(.meta(message)) }
    }

    /// Set by `teardown`, cleared when a session starts again.
    private var stoppedBySide = false

    private func start(_ launch: ACPLaunch) {
        signIn = launch.signIn
        launchSearchPath = launch.environment["PATH"]
        let root = rootProvider()
        let connection: ACPConnection
        do {
            connection = try ACPConnection(launch: launch, cwd: root)
        } catch {
            sessionFailed("Couldn't start \(agent.displayName): \(error.localizedDescription)")
            return
        }
        self.connection = connection
        connection.onNotification = { [weak self] method, params in self?.handleNotification(method, params) }
        connection.onRequest = { [weak self] id, method, params in self?.handleRequest(id: id, method: method, params: params) }
        connection.onExit = { [weak self] message in
            guard let self else { return }
            self.sessionId = nil
            self.connection = nil
            if self.starting { self.sessionFailed(message) }
            else if self.phase.isBusy || self.phase == .awaitingApproval { self.fail(message) }
        }
        connection.request("initialize", params: [
            "protocolVersion": 1,
            // Side's files (contained, unsaved-buffer-aware, approval per D9) and — when the app
            // provides them — Side's terminals, as visible Run tabs.
            // `terminal_output_delta`: an agent that runs commands itself (Claude Code, Codex)
            // reports their output and exit on the tool call (SIDE_RFC_LIVE_COMMAND_OUTPUT.md).
            "clientCapabilities": [
                "fs": ["readTextFile": true, "writeTextFile": true],
                "terminal": terminalHostProvider() != nil,
                // Forms: Claude Code asks its questions (AskUserQuestion) only of a client that
                // can show them; without this it's told not to ask at all.
                "elicitation": ["form": [String: Any]()],
                // Positions in the conversation (ACP session cursors): the agent says where each
                // user message begins, and `session/fork` there is how a sent message is edited.
                "session": ["cursors": [String: Any]()],
                "_meta": ["terminal_output_delta": true],
            ],
            "clientInfo": ["name": "side", "title": "Side", "version": "1"],
        ]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.sessionFailed("\(self.agent.displayName) didn't start: \(error.localizedDescription)")
            case .success(let value):
                let version = ((value as? [String: Any])?["protocolVersion"] as? NSNumber)?.intValue ?? 1
                guard version == 1 else {
                    self.sessionFailed("\(self.agent.displayName) speaks ACP version \(version); Side speaks version 1.")
                    connection.terminate()
                    return
                }
                let methods = (value as? [String: Any])?["authMethods"] as? [[String: Any]] ?? []
                let capabilities = (value as? [String: Any])?["agentCapabilities"] as? [String: Any]
                self.agentCanLoadSession = (capabilities?["loadSession"] as? Bool) ?? false
                self.agentCanListSessions = (capabilities?["sessionCapabilities"] as? [String: Any])?["list"] != nil
                self.agentCanFork = (capabilities?["sessionCapabilities"] as? [String: Any])?["fork"] != nil
                self.agentTakesSystemPrompt = (capabilities?["sessionCapabilities"] as? [String: Any])?["systemPrompt"] != nil
                self.agentTakesHTTPTools = ((capabilities?["mcpCapabilities"] as? [String: Any])?["http"] as? Bool) ?? false
                self.takesImages = ((capabilities?["promptCapabilities"] as? [String: Any])?["image"] as? Bool) ?? false
                // The ACP steering extension, advertised in the top-level `_meta`.
                self.canSteer = (((value as? [String: Any])?["_meta"] as? [String: Any])?["steering"] as? [String: Any])?["supported"] as? Bool ?? false
                self.signInIfAsked(methods: methods, on: connection) { [weak self] in self?.openSession(on: connection) }
            }
        }
    }

    /// Agents that list sign-in methods (Codex: ChatGPT or an API key; Gemini: Google or an API
    /// key) are told which one the user chose, before a session opens. An agent already signed in
    /// that way answers at once; otherwise it may open a browser (ChatGPT, Google) to finish.
    /// Claude Code lists none: it uses whatever `claude` is signed into, or the key it was given.
    private func signInIfAsked(methods: [[String: Any]], on connection: ACPConnection, then next: @escaping () -> Void) {
        guard let method = Self.signInMethod(methods, for: signIn), let methodId = method["id"] as? String else { return next() }
        let how = signIn == .apiKey ? "an API key" : "your \(agent.subscriptionName)"
        // A browser sign-in can take a while; say so only if it does.
        let slow = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.append(.meta("Signing in to \(self.agent.displayName) with \(how). If a browser window opened, finish signing in there."))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: slow)
        connection.request("authenticate", params: ["methodId": methodId]) { [weak self] result in
            slow.cancel()
            guard let self else { return }
            switch result {
            case .success: next()
            case .failure(let error):
                let fix = self.signIn == .apiKey
                    ? "Check the key in Settings › Agents."
                    : "Sign in with the agent's CLI in a terminal, or choose an API key in Settings › Agents."
                self.sessionFailed("Couldn't sign in to \(self.agent.displayName) with \(how): \(error.localizedDescription). \(fix)")
            }
        }
    }

    /// The agent's method for a sign-in choice: one that takes an API key (`_meta["api-key"]`),
    /// or its own account login (not a gateway, Vertex, or device-code variant).
    static func signInMethod(_ methods: [[String: Any]], for signIn: ACPAgent.SignIn) -> [String: Any]? {
        func takesKey(_ method: [String: Any]) -> Bool { (method["_meta"] as? [String: Any])?["api-key"] != nil }
        switch signIn {
        case .apiKey:
            return methods.first(where: takesKey)
        case .subscription:
            return methods.first { method in
                let id = (method["id"] as? String ?? "").lowercased()
                return !takesKey(method) && !id.contains("gateway") && !id.contains("vertex") && !id.contains("device")
            }
        }
    }

    /// `session/new` in the track's worktree, on a running agent — the first session, or a
    /// fresh one after "New Conversation", which reuses the process rather than starting another.
    /// The MCP servers handed to the agent with a session: Side's own tools, when the agent can
    /// take an HTTP server. One URL per conversation, valid until it ends.
    private func sideToolServers() -> [Any] {
        guard agentTakesHTTPTools, let toolServer else { return [] }
        if toolServerRegistration == nil {
            let coordinator = coordinatorProvider()
            let bridge = coordinator.map { CoordinationBridge(parentKey: trackKey, coordinator: $0) }
            let box = WeakHarness(self)
            toolServerRegistration = toolServer.register(.init(
                trackKey: trackKey, root: rootProvider(), tracks: trackContext, coordination: bridge, agentChoices: coordinator?.agentChoices ?? [],
                authorize: { tool, title, fullMaySkip, decided in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let harness = box.value else { return decided(false) }
                            harness.authorizeCoordinatorAction(tool: tool, title: title, fullMaySkip: fullMaySkip, decided: decided)
                        }
                    }
                }
            ))
        }
        guard let url = toolServerRegistration?.url else { return [] }
        return [["type": "http", "name": "side", "url": url.absoluteString, "headers": [Any]()]]
    }

    /// M1 and M2 for an outside coordinator: Full skips the card when the rule allows it; a
    /// call the user just allowed on the agent's own card needs no second card (D9); otherwise a
    /// Side card asks.
    private func authorizeCoordinatorAction(tool: String, title: String, fullMaySkip: Bool, decided: @escaping @Sendable (Bool) -> Void) {
        if fullMaySkip, modeProvider().autonomy.autoAppliesEdits { return decided(true) }
        if let granted = coordinatorGrants[tool], Date().timeIntervalSince(granted) < 120 {
            coordinatorGrants.removeValue(forKey: tool)
            return decided(true)
        }
        streamingIndex = nil
        thinkingIndex = nil
        let verb = tool == "promote_subtrack" ? "Promote" : "Create"
        let presentation = PermissionPresentation(
            title: title,
            options: [.init(id: "side-allow", name: verb, kind: .allowOnce), .init(id: "side-reject", name: "Don't \(verb.lowercased())", kind: .rejectOnce)]
        )
        let index = append(.permissionRequest(presentation))
        pendingSpawnApprovals[entries[index].id] = decided
        setPhase(.awaitingApproval)
    }

    private func openSession(on connection: ACPConnection) {
        let root = rootProvider()
        // Side's own tools, then the user's servers switched on for this project (Library).
        let mcpServers = sideToolServers() + (usageProjectPath.map { MCPServerStore.acpDescriptors(forProject: $0, searchPath: launchSearchPath) as [Any] } ?? [])
        // Reopen the agent's own session when this conversation had one and the agent can:
        // then it remembers what was said. Its replay of that history isn't drawn again; Side's
        // record already shows it.
        if let stored = storedAgentSessionId, agentCanLoadSession {
            replaying = true
            connection.request("session/load", params: ["sessionId": stored, "cwd": root.path, "mcpServers": mcpServers].merging(systemPromptParams) { a, _ in a }) { [weak self] result in
                guard let self else { return }
                self.replaying = false
                switch result {
                case .success(let value):
                    self.sessionId = stored
                    if self.drawingReplay { self.finishDrawnReplay() }
                    let (options, backing) = Self.options(from: value)
                    if !options.isEmpty { (self.agentOptions, self.optionBacking) = (options, backing) }
                    self.applyPreferredOptions()
                    self.rememberKnownOptions()
                    self.notify(.phaseChanged)
                    self.sessionReady(stored)
                case .failure:
                    // The agent stopped (Side closed it, or it crashed): nothing to fall back
                    // on. A crash is reported once, with its own output, by `onExit`.
                    guard !self.ended(connection) else { return }
                    self.storedAgentSessionId = nil
                    if self.drawingReplay {
                        self.drawingReplay = false
                        self.append(.meta("\(self.agent.displayName) couldn't open that chat, so this is a new one."))
                        self.openSession(on: connection)
                        return
                    }
                    self.append(.meta("\(self.agent.displayName) couldn't reopen its earlier session, so it starts a new one. The conversation above stays here, but the agent won't remember it."))
                    self.openSession(on: connection)
                }
            }
            return
        }
        connection.request("session/new", params: ["cwd": root.path, "mcpServers": mcpServers].merging(systemPromptParams) { a, _ in a }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                guard !self.ended(connection) else { return }
                self.sessionFailed(Self.explain(error, agent: self.agent))
            case .success(let value):
                guard let id = (value as? [String: Any])?["sessionId"] as? String else {
                    self.sessionFailed("\(self.agent.displayName) didn't open a session.")
                    return
                }
                self.sessionId = id
                (self.agentOptions, self.optionBacking) = Self.options(from: value)
                self.applyPreferredOptions()
                self.rememberKnownOptions()
                self.notify(.phaseChanged)
                self.sessionReady(id)
            }
        }
    }

    /// The connection a reply belongs to is gone: stopped by `teardown` (a window closing, an
    /// agent restarting) or exited on its own. Its pending requests fail as it goes, and those
    /// failures aren't the agent's answer, so they mustn't read as one. They used to: a reopen cut
    /// short left "couldn't reopen its earlier session" and "The agent isn't running" in the
    /// record, again on every launch.
    private func ended(_ connection: ACPConnection) -> Bool {
        self.connection !== connection || !connection.isRunning
    }

    /// Agents that need a login say so when a session is requested; point at the CLI's own login.
    private static func explain(_ error: Error, agent: ACPAgent) -> String {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("auth") || text.localizedCaseInsensitiveContains("login") {
            return "\(agent.displayName) needs you to sign in. Run its CLI once in a terminal to log in, then try again.\n\n(\(text))"
        }
        return "\(agent.displayName) couldn't open a session: \(text)"
    }

    // MARK: Updates from the agent

    private func handleNotification(_ method: String, _ params: [String: Any]) {
        armStallTimerIfRunning()
        if method == "$/cancel_request" { return requestCancelled(params) }
        if method == "_auth/status_update", let status = params["authStatus"] as? [String: Any] {
            // "Claude Team", or "Anthropic API key" — which one pays matters to the user.
            accountLabel = status["label"] as? String
            notify(.phaseChanged)
            return
        }
        guard method == "session/update", let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String else { return }
        if replaying, !drawingReplay, !["config_option_update", "current_mode_update", "usage_update", "plan", "available_commands_update"].contains(kind) { return }
        if kind != "user_message_chunk" { replayUserIndex = nil }
        switch kind {
        case "user_message_chunk":
            // Only a replay says what the user said; live, Side drew it when it was sent.
            guard drawingReplay, let text = Self.text(update["content"]) else { return }
            streamingIndex = nil
            thinkingIndex = nil
            if let index = replayUserIndex, case .userText(let existing) = entries[index].kind {
                replace(index, .userText(existing + text))
            } else {
                replayUserIndex = append(.userText(text))
            }
        case "cursor_update":
            noteCursor(update)
        case "plan":
            plan = Self.planItems(update["entries"])
            notify(.phaseChanged)
        case "available_commands_update":
            // The whole list each time: the agent may add, drop or redescribe commands at will.
            availableCommands = Self.commands(update["availableCommands"])
        case "agent_message_chunk":
            guard let text = Self.text(update["content"]) else { return }
            // Claude Code with Remote Control on says so as each session opens: the session's
            // state, shown in its popover, not a reply (the owner, 2026-12-07). One chunk of
            // Markdown with no message id ("> **Remote Control connected:** …"), which can land
            // after the first message went out, in its turn (claude-agent-acp 0.114.0).
            if update["messageId"] == nil, Self.isRemoteControlNotice(text) {
                remoteControl = true
                notify(.phaseChanged)
                return
            }
            thinkingIndex = nil
            // The agent's message id, when it gives one: a new id is a message of its own, in a
            // bubble of its own; chunks of one message join.
            if let id = update["messageId"] as? String, id != agentMessageId {
                if agentMessageId != nil { streamingIndex = nil }
                agentMessageId = id
                // Claude Code's `/context` comes twice, as two messages (its local command output
                // and a copy; claude-agent-acp passes both on, 0.114.0): a message repeating the
                // turn's previous one word for word isn't shown again.
                if let previous = lastAgentMessageThisTurn,
                   previous.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) {
                    repeatedMessageId = id
                    return
                }
            }
            if let id = update["messageId"] as? String, id == repeatedMessageId { return }
            if let index = streamingIndex, case .assistantText(var existing) = entries[index].kind {
                // Let go of the entry's copy first, so the append doesn't copy the whole message
                // per chunk (SIDE_RFC_HERON_EFFICIENCY.md, D6).
                entries[index].kind = .assistantText("")
                existing += text
                replace(index, .assistantText(existing))
            } else {
                streamingIndex = append(.assistantText(text))
            }
        case "agent_thought_chunk":
            guard let text = Self.text(update["content"]) else { return }
            if let index = thinkingIndex, case .thinking(var existing) = entries[index].kind {
                entries[index].kind = .thinking("")
                existing += text
                replace(index, .thinking(existing))
            } else {
                thinkingIndex = append(.thinking(text))
            }
        case "tool_call":
            if handleCompactionUpdate(update, isNew: true) { return }
            // A subagent's step is its own, and leaves the reply streaming alone.
            if handleSubagentUpdate(update, isNew: true) { return }
            streamingIndex = nil
            thinkingIndex = nil
            let id = update["toolCallId"] as? String ?? UUID().uuidString
            let title = update["title"] as? String ?? "Working"
            noteToolCall(id: id, update)
            if update["status"] as? String == "completed" { markTouched(byToolCall: id) }
            if update["kind"] as? String == "execute" {
                var command = AgentCommandPresentation(command: Self.commandLine(update["rawInput"]) ?? title)
                Self.apply(update, to: &command)
                toolEntryIndex[id] = append(.agentCommand(command))
            } else {
                var tool = AgentToolPresentation(kind: Self.toolKind(update["kind"]), title: title, locations: toolLocations(update), diffs: toolDiffs(update))
                if let status = (update["status"] as? String).flatMap(AgentToolPresentation.Status.init(rawValue:)) { tool.status = status }
                if tool.isFinished { tool.result = Self.resultSummary(update["content"]) }
                toolEntryIndex[id] = append(.agentTool(tool))
            }
            if phase == .streaming { setPhase(.runningTools) }
        case "tool_call_update":
            if handleCompactionUpdate(update, isNew: false) { return }
            if handleSubagentUpdate(update, isNew: false) { return }
            let id = update["toolCallId"] as? String ?? ""
            noteToolCall(id: id, update)
            if update["status"] as? String == "completed" { markTouched(byToolCall: id) }
            if let index = toolEntryIndex[id], case .agentCommand(var command) = entries[index].kind {
                if let line = Self.commandLine(update["rawInput"]) { command.command = line }
                Self.apply(update, to: &command)
                entries[index].kind = .agentCommand(command)
                scheduleCommandRedraw(index)
                if !command.isRunning, phase == .runningTools { setPhase(.streaming) }
                return
            }
            guard let index = toolEntryIndex[id], case .agentTool(let before) = entries[index].kind else { return }
            // The result folds into its own tool line — a permission card can sit between the
            // call and its completion, and a separate result line then landed in a new, empty
            // "Worked for…" group of its own.
            var tool = before
            if let title = update["title"] as? String { tool.title = title }
            if update["kind"] != nil { tool.kind = Self.toolKind(update["kind"]) }
            if update["locations"] != nil || update["content"] != nil {
                let locations = toolLocations(update)
                if !locations.isEmpty || update["locations"] != nil { tool.locations = locations }
            }
            if let status = (update["status"] as? String).flatMap(AgentToolPresentation.Status.init(rawValue:)) { tool.status = status }
            if tool.isFinished, update["content"] != nil || tool.result.isEmpty { tool.result = Self.resultSummary(update["content"]) }
            let diffs = toolDiffs(update)
            if !diffs.isEmpty { tool.diffs = diffs }
            if tool != before { replace(index, .agentTool(tool)) }
            if tool.isFinished, !before.isFinished, phase == .runningTools { setPhase(.streaming) }
        case "config_option_update":
            let (options, backing) = Self.options(from: ["configOptions": update["configOptions"] ?? []])
            guard !options.isEmpty else { return }
            agentOptions = options
            optionBacking = backing
            rememberKnownOptions()
            notify(.phaseChanged)
        case "current_mode_update":
            guard let mode = update["currentModeId"] as? String,
                  let index = agentOptions.firstIndex(where: { optionBacking[$0.id] == .mode }) else { return }
            agentOptions[index].current = mode
            notify(.phaseChanged)
        case "usage_update":
            if let used = (update["used"] as? NSNumber)?.intValue, let size = (update["size"] as? NSNumber)?.intValue, size > 0 {
                usage = (used, size)
                notify(.phaseChanged) // the pill's context %
            }
        case "session_info_update":
            // OpenCode retries a failing provider itself (a spent balance, a rate limit) and says
            // so only here: the turn looked dead for a minute and a half (the owner, 2026-12-02).
            guard let retry = (update["_meta"] as? [String: Any])?["opencode/retry"] as? [String: Any] else { return }
            let attempt = (retry["attempt"] as? NSNumber)?.intValue
            let message = (retry["error"] as? [String: Any])?["message"] as? String
            let text = "\(agent.displayName) is retrying" + (attempt.map { " (attempt \($0))" } ?? "") + (message.map { ": \($0)" } ?? "")
            if let index = retryIndex, entries.indices.contains(index), case .meta = entries[index].kind {
                replace(index, .meta(text))
            } else {
                retryIndex = append(.meta(text))
            }
        default:
            break
        }
    }

    private func handleRequest(id: Any, method: String, params: [String: Any]) {
        armStallTimerIfRunning()
        switch method {
        case "session/request_permission": requestPermission(id: id, params: params)
        case "elicitation/create": askQuestion(id: id, params: params)
        case "fs/read_text_file": readTextFile(id: id, params: params)
        case "fs/write_text_file": writeTextFile(id: id, params: params)
        case "terminal/create", "terminal/output", "terminal/wait_for_exit", "terminal/kill", "terminal/release":
            handleTerminal(id: id, method: method, params: params)
        default:
            connection?.respondError(id: id, code: -32601, message: "Side doesn't offer \(method).")
        }
    }

    private func requestPermission(id: Any, params: [String: Any]) {
        let toolCall = params["toolCall"] as? [String: Any]
        let toolCallId = toolCall?["toolCallId"] as? String
        if let toolCall, let toolCallId { noteToolCall(id: toolCallId, toolCall) }
        let paths = toolCallId.flatMap { toolCalls[$0]?.paths } ?? []
        let title = (toolCall?["title"] as? String) ?? toolCall.flatMap { ($0["toolCallId"] as? String).flatMap { toolEntryIndex[$0] } }.flatMap { index -> String? in
            if case .agentTool(let tool) = entries[index].kind { return tool.title }
            return nil
        } ?? "\(agent.displayName) wants to continue"
        let options = (params["options"] as? [[String: Any]] ?? []).compactMap { option -> PermissionPresentation.Option? in
            guard let optionId = option["optionId"] as? String else { return nil }
            return PermissionPresentation.Option(id: optionId, name: option["name"] as? String ?? optionId,
                                                 kind: (option["kind"] as? String).flatMap(PermissionPresentation.Option.Kind.init(rawValue:)))
        }
        let index = append(.permissionRequest(PermissionPresentation(title: title, options: options)))
        pendingPermissions[entries[index].id] = PendingPermission(requestId: id, paths: paths)
        setPhase(.awaitingApproval)
    }

    public func answerPermission(proposalId: UUID, optionId: String?) {
        if let decided = pendingSpawnApprovals.removeValue(forKey: proposalId) {
            if let index = entries.firstIndex(where: { $0.id == proposalId }), case .permissionRequest(var presentation) = entries[index].kind {
                let promote = presentation.title.hasPrefix("Promote")
                presentation.chosenOptionName = optionId == "side-allow" ? (promote ? "Promoted" : "Created") : (promote ? "Not promoted" : "Not created")
                replace(index, .permissionRequest(presentation))
            }
            decided(optionId == "side-allow")
            resumeIfNothingPending()
            return
        }
        guard let pending = pendingPermissions.removeValue(forKey: proposalId),
              let index = entries.firstIndex(where: { $0.id == proposalId }),
              case .permissionRequest(var presentation) = entries[index].kind else { return }
        let requestId = pending.requestId
        if let optionId {
            connection?.respond(id: requestId, result: ["outcome": ["outcome": "selected", "optionId": optionId]])
            let chosen = presentation.options.first { $0.id == optionId }
            presentation.chosenOptionName = chosen?.name ?? optionId
            // Allowed: the diff was on this card, so a write it leads to needs no second one.
            if chosen?.kind == .allowOnce || chosen?.kind == .allowAlways {
                grantedPaths.formUnion(pending.paths)
                for tool in ["create_subtrack", "promote_subtrack"] where presentation.title.contains(tool) { coordinatorGrants[tool] = Date() }
            }
        } else {
            connection?.respond(id: requestId, result: ["outcome": ["outcome": "cancelled"]])
            presentation.chosenOptionName = "Cancelled"
        }
        replace(index, .permissionRequest(presentation))
        resumeIfNothingPending()
    }

    /// A question from the agent (ACP form elicitation). One Side can't show is refused, which
    /// claude-agent-acp reads as the user not answering.
    private func askQuestion(id: Any, params: [String: Any]) {
        guard params["mode"] as? String ?? "form" == "form",
              let schema = params["requestedSchema"] as? [String: Any],
              let question = QuestionPresentation(message: params["message"] as? String ?? "", schema: schema) else {
            connection?.respondError(id: id, code: -32602, message: "Side can't show that form.")
            return
        }
        // What the agent says after the answer is a message of its own, below the card.
        streamingIndex = nil
        thinkingIndex = nil
        let index = append(.question(question))
        pendingQuestions[entries[index].id] = id
        setPhase(.awaitingApproval)
    }

    /// The user's answer to a question: the form's values by field (a pick's value, a list of
    /// them, or text), or nil to skip it, which the agent is told as declined.
    public func answerQuestion(entryId: UUID, answers: [String: Any]?) {
        guard let index = entries.firstIndex(where: { $0.id == entryId }), case .question(let question) = entries[index].kind else { return }
        if let answers {
            settleQuestion(entryId, outcome: .answered(question.summary(of: answers)), response: ["action": "accept", "content": answers])
        } else {
            settleQuestion(entryId, outcome: .skipped, response: ["action": "decline"])
        }
    }

    /// Answers the request (when there's one to answer) and shows how the question ended.
    private func settleQuestion(_ entryId: UUID, outcome: QuestionPresentation.Outcome, response: [String: Any]?) {
        guard let requestId = pendingQuestions.removeValue(forKey: entryId) else { return }
        if let response { connection?.respond(id: requestId, result: response) }
        if let index = entries.firstIndex(where: { $0.id == entryId }), case .question(var question) = entries[index].kind {
            question.outcome = outcome
            replace(index, .question(question))
        }
        persistNewEntries()
        resumeIfNothingPending()
    }

    /// The agent took a request back (`$/cancel_request`): a question it withdrew is no longer
    /// waiting, and needs no answer.
    private func requestCancelled(_ params: [String: Any]) {
        guard let cancelled = params["requestId"] else { return }
        let key = "\(cancelled)"
        guard let entryId = pendingQuestions.first(where: { "\($0.value)" == key })?.key else { return }
        settleQuestion(entryId, outcome: .withdrawn, response: nil)
    }

    private func resumeIfNothingPending() {
        if pendingPermissions.isEmpty, pendingQuestions.isEmpty, pendingWrites.isEmpty, pendingSpawnApprovals.isEmpty, phase == .awaitingApproval { setPhase(.streaming) }
    }

    private func declinePendingSpawns() {
        for (id, decided) in pendingSpawnApprovals {
            if let index = entries.firstIndex(where: { $0.id == id }), case .permissionRequest(var presentation) = entries[index].kind {
                presentation.chosenOptionName = "Cancelled"
                replace(index, .permissionRequest(presentation))
            }
            decided(false)
        }
        pendingSpawnApprovals.removeAll()
    }

    private func answerPendingPermissions(with optionId: String?) {
        for id in Array(pendingPermissions.keys) { answerPermission(proposalId: id, optionId: optionId) }
        declinePendingSpawns()
        // Stopped, or the turn ended under them: a question waiting is cancelled too.
        for id in Array(pendingQuestions.keys) { settleQuestion(id, outcome: .cancelled, response: ["action": "cancel"]) }
    }

    // MARK: Editing a sent message (forking at its position)

    /// A position the agent announced: one that can be forked at lies before the newest user
    /// message without one. Claude Code announces it as it takes the message in (live), or right
    /// after replaying it; the first message of a session has none (nothing is before it).
    private func noteCursor(_ update: [String: Any]) {
        guard let cursor = update["cursorId"] as? String,
              (update["capabilities"] as? [String: Any])?["fork"] != nil,
              let index = entries.lastIndex(where: { if case .userText = $0.kind { return $0.sourceTurnId != nil } else { return false } }),
              let handle = entries[index].sourceTurnId, cursors[handle] == nil else { return }
        cursors[handle] = cursor
        // Its message is in the record already (it's written as it's sent): the position follows it.
        if index < persistedCount, let url = logURL { OutsideSessionLog.append([.init(kind: .cursor, text: cursor)], to: url) }
    }

    /// Whether a sent message can be edited: the first of the conversation (nothing comes before
    /// it, so it starts afresh), or one the agent can fork just before.
    private func canEdit(_ index: Int) -> Bool {
        guard let handle = entries[index].sourceTurnId else { return false }
        if cursors[handle] != nil { return agentCanFork || connection == nil }
        return index == entries.firstIndex { if case .userText = $0.kind { return true } else { return false } }
    }

    /// The message to put back in the composer, when it can be edited.
    public func editableMessage(turnId: UUID) -> (text: String, attachments: [AgentImageAttachment])? {
        guard !phase.isBusy, phase != .awaitingApproval,
              let index = entries.firstIndex(where: { $0.sourceTurnId == turnId }), canEdit(index),
              case .userText(let text) = entries[index].kind else { return nil }
        return (text, [])
    }

    /// Every checkpoint of the conversation's track, from the ledger (in memory).
    public var trackCheckpoints: [Checkpoint] { sessionStore?.checkpoints(forTrackKey: trackKey) ?? [] }

    /// The checkpoints made from a sent message on (oldest first), and every checkpoint of the
    /// track: what an edit of that message can undo, and what undoing needs to order the reverts.
    public func checkpoints(fromMessage turnId: UUID) -> (since: [Checkpoint], all: [Checkpoint]) {
        let all = sessionStore?.checkpoints(forTrackKey: trackKey) ?? []
        guard let index = entries.firstIndex(where: { $0.sourceTurnId == turnId }) else { return ([], all) }
        let ids = entries[index...].compactMap { entry -> UUID? in if case .checkpoint(let id, _) = entry.kind { return id } else { return nil } }
        let since = all.filter { ids.contains($0.id) && $0.gitCommitSHA != nil }.sorted { $0.createdAt < $1.createdAt }
        return (since, all)
    }

    /// Edits a sent message: the conversation goes on from just before it, in a fork of the
    /// agent's session (`session/fork` at its position), with the edited text in its place. The
    /// original, uncut, is filed in History, where it reopens with the agent's original session.
    /// The first message has no position: a new session starts with the edit.
    public func editAndResend(turnId: UUID, text: String, attachments: [AgentImageAttachment]) {
        guard !phase.isBusy, let index = entries.firstIndex(where: { $0.sourceTurnId == turnId }), canEdit(index) else { return }
        guard let cursor = cursors[turnId] else {
            cut(before: index, sessionId: nil)
            return send(text, attachments: attachments)
        }
        setPhase(.streaming)
        withSessionOrFailure { [weak self] current in
            guard let self else { return }
            guard let current, let connection = self.connection, self.agentCanFork else {
                self.setPhase(.idle)
                self.append(.failure("\(self.agent.displayName) can't go back to that message, so nothing was changed."))
                return
            }
            let root = self.rootProvider()
            let mcpServers = self.sideToolServers() + (self.usageProjectPath.map { MCPServerStore.acpDescriptors(forProject: $0, searchPath: self.launchSearchPath) as [Any] } ?? [])
            connection.request("session/fork", params: ["sessionId": current, "cursorId": cursor, "cwd": root.path, "mcpServers": mcpServers].merging(systemPromptParams) { a, _ in a }) { [weak self] result in
                guard let self else { return }
                self.setPhase(.idle)
                switch result {
                case .success(let value):
                    guard let forked = (value as? [String: Any])?["sessionId"] as? String else {
                        self.append(.failure("\(self.agent.displayName) didn't open a copy of the conversation, so nothing was changed."))
                        return
                    }
                    self.cut(before: index, sessionId: forked)
                    let (options, backing) = Self.options(from: value)
                    if !options.isEmpty { (self.agentOptions, self.optionBacking) = (options, backing) }
                    self.send(text, attachments: attachments)
                case .failure(let error):
                    self.append(.failure("Couldn't go back to that message: \(error.localizedDescription) Nothing was changed."))
                }
            }
        }
    }

    /// The conversation from here on is the one before `index`: the current one is filed in
    /// History whole, and a new record holds what came before, on `sessionId` (a fork), or on a
    /// session not yet opened.
    private func cut(before index: Int, sessionId forked: String?) {
        let kept = Array(entries[..<index])
        persistNewEntries()
        sessionStore?.archiveOutsideLog(trackKey: trackKey, agentId: agent.id)
        clearEntries()
        toolCalls.removeAll()
        bases.removeAll()
        appliedCounts.removeAll()
        plan = []
        usage = nil
        conversationId = UUID()
        persistedCount = 0
        headerWritten = false
        storedAgentSessionId = nil
        sessionId = forked
        cursors = cursors.filter { handle, _ in kept.contains { $0.sourceTurnId == handle } }
        entries = kept
        recountApplied()
        notify(.reset)
        persistNewEntries()
        if let forked { recordAgentSession(forked) }
    }

    // MARK: Other actions

    public func stop() {
        answerPendingPermissions(with: nil)
        settlePendingWrites(reason: "Stopped before this edit was decided. The file is unchanged.")
        // The commands stop too; their tabs stay so the output can still be read.
        terminalHostProvider()?.endAll(owner: ownerId, closeTabs: false)
        if let sessionId { connection?.notify("session/cancel", params: ["sessionId": sessionId]) }
        // The prompt's own response arrives with stopReason "cancelled" and settles the phase;
        // if the agent is gone, settle it here.
        if connection?.isRunning != true { setPhase(.idle) }
    }

    /// Apply or Reject on the card an unannounced write produced (D9, Manual and Guarded).
    public func resolve(proposalId: UUID, decision: ProposalDecision) {
        guard let pending = pendingWrites.removeValue(forKey: proposalId) else { return }
        switch decision {
        case .apply:
            let outcome = apply(pending.edit, requestId: pending.requestId)
            setResolution(proposalId, ProposalPresentation.Resolution(outcome))
        case .reject:
            connection?.respondError(id: pending.requestId, code: -32000, message: ProposedEditOutcome.rejected.toolResultText)
            setResolution(proposalId, .rejected)
        }
        resumeIfNothingPending()
    }

    public func acknowledgeCompletion() {
        guard hasUnseenCompletion else { return }
        hasUnseenCompletion = false
        notify(.phaseChanged)
    }


    public var canUndoCompaction: Bool { false }
    public func undoCompaction() -> Bool { false }

    public func compact(completion: @escaping (Result<Void, Error>) -> Void) {
        completion(.failure(ACPConnection.RemoteError(code: -32601, message: "\(agent.displayName) manages its own context.")))
    }

    /// Empties the conversation and everything that points into it. An index left behind outlives
    /// its entry: a message the agent sent as its session opened (Claude Code's "Remote Control
    /// connected") kept `streamingIndex`, and the next session's first message indexed the
    /// emptied list and trapped (0.8.6, on /new).
    private func clearEntries() {
        entries.removeAll()
        toolEntryIndex.removeAll()
        subagentEntryIndex.removeAll()
        subagentStepIndex.removeAll()
        compactionIndex.removeAll()
        streamingIndex = nil
        thinkingIndex = nil
        retryIndex = nil
        replayUserIndex = nil
        pendingCommandRedraws.removeAll()
    }

    /// A fresh conversation is a fresh session: the next message opens a new one.
    public func startNewConversation() {
        guard !phase.isBusy else { return }
        sessionStore?.archiveOutsideLog(trackKey: trackKey, agentId: agent.id)
        persistedCount = 0
        headerWritten = false
        storedAgentSessionId = nil
        sessionId = nil
        clearEntries()
        toolCalls.removeAll()
        bases.removeAll()
        appliedCounts.removeAll()
        plan = []
        conversationId = UUID()
        usage = nil
        agentOptions = seededOptions()
        notify(.reset)
        setPhase(.idle)
        prepareSession()
    }

    /// Reopens a past conversation: its record becomes current (the current one is filed away),
    /// and the agent's own session for it is reopened on the next open, so it remembers.
    public func openArchivedConversation(id: UUID) -> Bool {
        guard !phase.isBusy, phase != .awaitingApproval else { return false }
        persistNewEntries() // the current conversation is filed complete
        guard sessionStore?.openOutsideArchive(id: id, trackKey: trackKey, agentId: agent.id) == true else { return false }
        clearEntries()
        toolCalls.removeAll()
        bases.removeAll()
        appliedCounts.removeAll()
        plan = []
        usage = nil
        sessionId = nil
        storedAgentSessionId = nil
        persistedCount = 0
        headerWritten = false
        conversationId = UUID()
        restoreFromLog()
        notify(.reset)
        setPhase(.idle)
        prepareSession()
        return true
    }

    // MARK: Claude Code's other chats (SIDE_RFC_SHARED_CLAUDE_SESSIONS.md)

    /// One of the agent's own sessions for this folder: started in a terminal, or here earlier.
    public struct ListedSession: Equatable, Sendable {
        public let id: String
        public let title: String
        public let updatedAt: Date?
        public init(id: String, title: String, updatedAt: Date?) {
            self.id = id
            self.title = title
            self.updatedAt = updatedAt
        }
    }

    /// The agent's session this conversation runs in: for Claude Code, the id `claude --resume`
    /// takes. Nil before the first one opens.
    public var agentSessionId: String? { storedAgentSessionId ?? sessionId }

    /// Every session the agent keeps for this track's folder, most recent first; nil when the
    /// agent couldn't be asked or can't list them. Starts the agent if it isn't running.
    public func listSessions(completion: @escaping ([ListedSession]?) -> Void) {
        withSessionOrFailure { [weak self] id in
            guard let self, id != nil, let connection = self.connection, self.agentCanListSessions else { return completion(nil) }
            connection.request("session/list", params: ["cwd": self.rootProvider().path]) { result in
                guard case .success(let value) = result else { return completion(nil) }
                completion(Self.listedSessions(from: value))
            }
        }
    }

    nonisolated static func listedSessions(from result: Any) -> [ListedSession] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let sessions = ((result as? [String: Any])?["sessions"] as? [[String: Any]] ?? []).compactMap { raw -> ListedSession? in
            guard let id = raw["sessionId"] as? String, !id.isEmpty else { return nil }
            let stamp = raw["updatedAt"] as? String
            let title = (raw["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ListedSession(id: id, title: title, updatedAt: stamp.flatMap { iso.date(from: $0) ?? plain.date(from: $0) })
        }
        return sessions.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    /// Opens one of the agent's sessions here: its history drawn from the agent's replay, then
    /// the composer, ready to continue. The current conversation is filed in History. A session
    /// this track already has a record of reopens from that record instead.
    public func openListedSession(id: String) -> Bool {
        guard !phase.isBusy, phase != .awaitingApproval else { return false }
        guard id != agentSessionId else { return true }
        persistNewEntries()
        if let archived = sessionStore?.outsideArchive(agentSessionId: id, trackKey: trackKey, agentId: agent.id) {
            return openArchivedConversation(id: archived)
        }
        if let url = logURL {
            if entries.isEmpty { try? FileManager.default.removeItem(at: url) } else { sessionStore?.archiveOutsideLog(trackKey: trackKey, agentId: agent.id) }
        }
        clearEntries()
        toolCalls.removeAll()
        bases.removeAll()
        appliedCounts.removeAll()
        plan = []
        usage = nil
        conversationId = UUID()
        persistedCount = 0
        headerWritten = false
        sessionId = nil
        storedAgentSessionId = id
        drawingReplay = true
        if let url = logURL {
            OutsideSessionLog.append([.init(kind: .header, conversationId: conversationId, agentId: agent.id, agentSessionId: id)], to: url)
            headerWritten = true
        }
        notify(.reset)
        setPhase(.idle)
        withSession { _ in }
        return true
    }

    /// The replay is in: what it drew is the record now, and nothing in it is live.
    private func finishDrawnReplay() {
        drawingReplay = false
        replayUserIndex = nil
        streamingIndex = nil
        thinkingIndex = nil
        settleRunningCommands()
        // Its diffs' old texts aren't what the files hold now.
        bases.removeAll()
        toolCalls.removeAll()
        toolEntryIndex.removeAll()
        subagentEntryIndex.removeAll()
        subagentStepIndex.removeAll()
        compactionIndex.removeAll()
        turnTouched = []
        persistNewEntries()
        notify(.phaseChanged)
    }

    /// The conversation goes on in a terminal (`claude --resume`): Side lets go of the agent's
    /// session so the two don't both write to it. The next message here reopens it.
    public func handOffSession() {
        guard !phase.isBusy, phase != .awaitingApproval, let id = agentSessionId else { return }
        append(.meta("Continued in Terminal."))
        persistNewEntries()
        storedAgentSessionId = id
        if let sessionId { connection?.request("session/close", params: ["sessionId": sessionId]) { _ in } }
        sessionId = nil
        notify(.phaseChanged)
    }

    nonisolated static func planItems(_ raw: Any?) -> [AgentPlanItem] {
        (raw as? [[String: Any]] ?? []).compactMap { entry in
            guard let content = entry["content"] as? String, !content.isEmpty else { return nil }
            return AgentPlanItem(content: content, status: AgentPlanItem.Status(rawValue: entry["status"] as? String ?? "") ?? .pending)
        }
    }

    /// ACP's `availableCommands`: a name and description each, and an optional `input.hint`.
    /// Nameless entries and repeats of a name are dropped; the first wins.
    nonisolated static func commands(_ raw: Any?) -> [AgentCommand] {
        var seen: Set<String> = []
        return (raw as? [[String: Any]] ?? []).compactMap { entry in
            guard let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
                  seen.insert(name).inserted else { return nil }
            let hint = ((entry["input"] as? [String: Any])?["hint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return AgentCommand(name: name, description: entry["description"] as? String ?? "", hint: hint)
        }
    }

    public func contextUsage() -> (usedTokens: Int, windowTokens: Int, fraction: Double, status: ContextBudget.Status) {
        guard let usage else { return (0, 0, 0, .comfortable) }
        let fraction = Double(usage.used) / Double(usage.size)
        let status: ContextBudget.Status = fraction >= 0.9 ? .critical : (fraction >= 0.7 ? .approaching : .comfortable)
        return (usage.used, usage.size, fraction, status)
    }

    /// Run's task chips stay with Heron for now (RFC D8 is plan step 4).
    public func proposeUserTask(_ task: ProjectTask) -> UUID? { nil }

    public func teardown() {
        stoppedBySide = true
        disarmStallTimer()
        if let token = toolServerRegistration?.token { toolServer?.unregister(token: token) }
        toolServerRegistration = nil
        sessionWaiters.removeAll()
        defer { persistNewEntries() }
        answerPendingPermissions(with: nil)
        settlePendingWrites(reason: "The conversation closed before this edit was decided. The file is unchanged.")
        terminalHostProvider()?.endAll(owner: ownerId, closeTabs: true)
        connection?.terminate()
        connection = nil
        sessionId = nil
    }


    // MARK: Files (plan step 3a/3b)

    /// Worktree-relative, the shape `GitPaths.dirtyPaths` uses. Both sides symlink-resolved
    /// (`/var` is `/private/var`).
    nonisolated static func relative(_ url: URL, root: URL) -> String {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    /// A path the agent named, resolved and contained to the track's worktree — or nil.
    private func contained(_ path: String) -> URL? {
        ProjectFileAccess.resolveInsideProject(path: path, root: rootProvider())
    }

    /// What the file holds right now: the open buffer (unsaved edits included), else disk. Nil
    /// when the file doesn't exist; `.binary` when it isn't text.
    private enum Current { case missing, binary, text(String) }
    private func currentContent(_ url: URL) -> Current {
        if let live = bridgeProvider().liveBufferProvider(url) { return .text(live) }
        guard let data = try? Data(contentsOf: url) else { return .missing }
        if TextFileCodec.looksBinary(data) { return .binary }
        return TextFileCodec.decode(data).map { .text($0.text) } ?? .binary
    }

    private func readTextFile(id: Any, params: [String: Any]) {
        guard let path = params["path"] as? String, let url = contained(path) else {
            connection?.respondError(id: id, code: -32602, message: "Refused: that path is outside this track's working copy.")
            return
        }
        guard ProjectFileAccess.isReadable(url, root: rootProvider()) else {
            connection?.respondError(id: id, code: -32602, message: "Refused: Side's own state isn't readable.")
            return
        }
        switch currentContent(url) {
        case .missing:
            connection?.respondError(id: id, code: -32002, message: "No such file: \(path)")
        case .binary:
            connection?.respondError(id: id, code: -32000, message: "\(url.lastPathComponent) isn't a text file.")
        case .text(let text):
            bases[url.path] = text
            connection?.respond(id: id, result: ["content": Self.slice(text, line: (params["line"] as? NSNumber)?.intValue, limit: (params["limit"] as? NSNumber)?.intValue)])
        }
    }

    /// `line` is 1-based; `limit` is a line count.
    static func slice(_ text: String, line: Int?, limit: Int?) -> String {
        guard line != nil || limit != nil else { return text }
        let lines = text.components(separatedBy: "\n")
        let start = max(0, (line ?? 1) - 1)
        guard start < lines.count else { return "" }
        let end = limit.map { min(lines.count, start + max(0, $0)) } ?? lines.count
        return lines[start..<end].joined(separator: "\n")
    }

    private func writeTextFile(id: Any, params: [String: Any]) {
        guard let path = params["path"] as? String, let content = params["content"] as? String, let url = contained(path) else {
            connection?.respondError(id: id, code: -32602, message: "Refused: that path is outside this track's working copy.")
            return
        }
        let root = rootProvider()
        guard ProjectFileAccess.isWritable(url, root: root) else {
            connection?.respondError(id: id, code: -32602, message: "Refused: \(url.lastPathComponent) is in a location Side doesn't let agents write (.git, .side).")
            return
        }
        // The base: what the agent was shown. A write computed against anything else would
        // overwrite whatever happened since — unsaved typing included.
        let base: String?
        switch currentContent(url) {
        case .binary:
            connection?.respondError(id: id, code: -32000, message: "Refused: \(url.lastPathComponent) isn't a text file.")
            return
        case .missing:
            base = nil
        case .text(let now):
            guard let seen = bases[url.path] else {
                connection?.respondError(id: id, code: -32000, message: "Refused: \(url.lastPathComponent) already exists and hasn't been read. Read it with fs/read_text_file first, then write.")
                return
            }
            guard seen == now else {
                connection?.respondError(id: id, code: -32000, message: "Refused: \(url.lastPathComponent) changed since you read it. Read it again, then write.")
                return
            }
            base = now
        }
        let relative = Self.relative(url, root: root)
        let edit = ProposedEdit(toolUseId: "acp", url: url, relativePath: relative,
                                baseContent: base ?? "", proposedContent: content, isNewFile: base == nil)
        // D9: allowed on the agent's own card, or Full autonomy → no second card.
        if grantedPaths.contains(url.path) || modeProvider().autonomy.autoAppliesEdits {
            _ = apply(edit, requestId: id)
            return
        }
        // Unannounced, and the track asks first: a card, like Heron's. The diff is computed off
        // the main thread (a `git diff` spawn), then the card appears.
        let original = base ?? ""
        // The request's JSON-RPC id (a string or number, never mutated): passed through the diff's
        // background hop untouched, and answered on the main actor.
        nonisolated(unsafe) let id = id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let diff = GitDiffComputer.unifiedDiffText(original: original, proposed: content, projectRoot: root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.streamingIndex = nil
                    self.thinkingIndex = nil
                    let index = self.append(.proposal(ProposalPresentation(edit: edit, diffText: diff, resolution: nil)))
                    self.pendingWrites[self.entries[index].id] = (id, edit)
                    self.setPhase(.awaitingApproval)
                }
            }
        }
    }

    /// The one way an outside agent's write reaches disk: disk first, then the open buffer,
    /// refusing if the base moved in the meantime.
    @discardableResult
    private func apply(_ edit: ProposedEdit, requestId: Any) -> ProposedEditOutcome {
        let bridge = bridgeProvider()
        let applier = ProposedEditApplier(applyIntoOpenTab: bridge.applyEditIntoOpenTab) { [weak self] url in
            guard let self, case .text(let text) = self.currentContent(url) else { return nil }
            return text
        }
        let outcome = applier.apply(edit)
        if case .applied = outcome {
            bases[edit.url.path] = edit.proposedContent
            turnTouched.insert(edit.relativePath)
            connection?.respond(id: requestId, result: [:])
        } else {
            connection?.respondError(id: requestId, code: -32000, message: outcome.toolResultText)
        }
        return outcome
    }

    private func setResolution(_ entryId: UUID, _ resolution: ProposalPresentation.Resolution) {
        guard let index = entries.firstIndex(where: { $0.id == entryId }), case .proposal(var presentation) = entries[index].kind else { return }
        presentation.resolution = resolution
        presentation.edit.stripContent()
        replace(index, .proposal(presentation))
    }

    private func settlePendingWrites(reason: String) {
        for (entryId, pending) in pendingWrites {
            connection?.respondError(id: pending.requestId, code: -32000, message: reason)
            setResolution(entryId, .rejected)
        }
        pendingWrites.removeAll()
    }

    /// Paths and diff bases from a tool call or its update.
    private func noteToolCall(id: String, _ update: [String: Any]) {
        var entry = toolCalls[id] ?? (kind: nil, paths: [])
        if let kind = update["kind"] as? String { entry.kind = kind }
        for location in update["locations"] as? [[String: Any]] ?? [] {
            if let path = location["path"] as? String, let url = contained(path) { entry.paths.insert(url.path) }
        }
        for item in update["content"] as? [[String: Any]] ?? [] where item["type"] as? String == "diff" {
            guard let path = item["path"] as? String, let url = contained(path) else { continue }
            entry.paths.insert(url.path)
            // The agent's own view of the file before its change — a base for a write that
            // follows, when it read the file with its own tools rather than Side's.
            if let old = item["oldText"] as? String, bases[url.path] == nil { bases[url.path] = old }
        }
        toolCalls[id] = entry
    }

    /// A completed tool call that changes files: its paths are the agent's in this turn's
    /// checkpoint. Reads and searches don't count — a file the user already had dirty mustn't be
    /// committed just because the agent looked at it.
    private func markTouched(byToolCall id: String) {
        guard let call = toolCalls[id], ["edit", "delete", "move"].contains(call.kind ?? "") || call.kind == nil && !call.paths.isEmpty else { return }
        let root = rootProvider()
        for path in call.paths { turnTouched.insert(Self.relative(URL(fileURLWithPath: path), root: root)) }
    }

    // MARK: Terminals (plan step 3a/3c)

    private func handleTerminal(id: Any, method: String, params: [String: Any]) {
        guard let host = terminalHostProvider() else {
            connection?.respondError(id: id, code: -32601, message: "Side doesn't offer terminals here.")
            return
        }
        let terminalId = params["terminalId"] as? String ?? ""
        switch method {
        case "terminal/create":
            guard let command = params["command"] as? String, !command.isEmpty else {
                connection?.respondError(id: id, code: -32602, message: "terminal/create needs a command.")
                return
            }
            let root = rootProvider()
            let cwd: URL
            if let requested = params["cwd"] as? String {
                guard let inside = contained(requested) else {
                    connection?.respondError(id: id, code: -32602, message: "Refused: \(requested) is outside this track's working copy.")
                    return
                }
                cwd = inside
            } else {
                cwd = root
            }
            let arguments = params["args"] as? [String] ?? []
            var environment: [String: String] = [:]
            for variable in params["env"] as? [[String: Any]] ?? [] {
                if let name = variable["name"] as? String, let value = variable["value"] as? String { environment[name] = value }
            }
            let limit = (params["outputByteLimit"] as? NSNumber)?.intValue ?? 1_000_000
            do {
                let terminalId = try host.createTerminal(trackKey: trackKey, command: command, arguments: arguments, environment: environment,
                                                         cwd: cwd, outputByteLimit: limit, owner: ownerId)
                turnCommands.append(([command] + arguments).joined(separator: " "))
                connection?.respond(id: id, result: ["terminalId": terminalId])
            } catch {
                connection?.respondError(id: id, code: -32000, message: "Couldn't start \(command): \(error.localizedDescription)")
            }
        case "terminal/output":
            guard let output = host.output(of: terminalId) else { return unknownTerminal(id) }
            var result: [String: Any] = ["output": output.output, "truncated": output.truncated]
            if let exit = output.exit { result["exitStatus"] = exit.json }
            connection?.respond(id: id, result: result)
        case "terminal/wait_for_exit":
            waitingOnTerminals += 1
            disarmStallTimer()
            let known = host.waitForExit(terminalId) { [weak self] exit in
                guard let self else { return }
                self.waitingOnTerminals = max(0, self.waitingOnTerminals - 1)
                self.connection?.respond(id: id, result: exit.json)
                self.armStallTimerIfRunning()
            }
            if !known {
                waitingOnTerminals = max(0, waitingOnTerminals - 1)
                unknownTerminal(id)
            }
        case "terminal/kill":
            host.kill(terminalId) ? connection?.respond(id: id, result: [:]) : unknownTerminal(id)
        default: // terminal/release
            host.release(terminalId) ? connection?.respond(id: id, result: [:]) : unknownTerminal(id)
        }
    }

    private func unknownTerminal(_ id: Any) {
        connection?.respondError(id: id, code: -32602, message: "No such terminal.")
    }

    // MARK: Stalls

    private func armStallTimerIfRunning() {
        if phase == .streaming || phase == .runningTools { armStallTimer() }
    }

    /// A turn that goes silent for `stallInterval` says so, instead of looking busy forever —
    /// the same promise Heron's watchdog keeps (constitution: attention is explicit).
    private func armStallTimer() {
        guard waitingOnTerminals == 0 else { stallWatchdog.stop(); return }
        stallWatchdog.feed()
    }

    /// The turn went silent for `stallInterval`.
    private func stallFired() {
        guard phase == .streaming || phase == .runningTools, waitingOnTerminals == 0 else { return }
        if let sessionId { connection?.notify("session/cancel", params: ["sessionId": sessionId]) }
        streamingIndex = nil
        thinkingIndex = nil
        answerPendingPermissions(with: nil)
        settlePendingWrites(reason: "The turn stalled before this edit was decided. The file is unchanged.")
        checkpointTurn()
        let seconds = Int(stallInterval)
        let span = seconds >= 120 ? "\(seconds / 60) minutes" : "\(seconds) seconds"
        append(.failure("No response from \(agent.displayName) for \(span), so Side stopped waiting. Send the message again. If it keeps happening, run the agent's CLI in a terminal to check it works and is signed in."))
        persistNewEntries()
        setPhase(.blocked(.stalled))
    }

    private func disarmStallTimer() { stallWatchdog.stop() }

    // MARK: The agent's own settings (plan step 4, D6)

    /// Options from a session result or a `config_option_update`: `configOptions` when the agent
    /// has them, else its older `modes` and `models`.
    static func options(from sessionResult: Any) -> ([HarnessOption], [String: OptionBacking]) {
        let result = sessionResult as? [String: Any] ?? [:]
        var options: [HarnessOption] = []
        var backing: [String: OptionBacking] = [:]
        func choice(_ raw: [String: Any], valueKey: String) -> HarnessOption.Choice? {
            guard let value = raw[valueKey] as? String else { return nil }
            return HarnessOption.Choice(value: value, name: raw["name"] as? String ?? value, detail: raw["description"] as? String,
                                        kind: (raw["_meta"] as? [String: Any])?["kind"] as? String)
        }
        for raw in result["configOptions"] as? [[String: Any]] ?? [] {
            guard let id = raw["id"] as? String, let current = raw["currentValue"] as? String,
                  (raw["type"] as? String ?? "select") == "select" else { continue }
            let category: HarnessOption.Category
            switch raw["category"] as? String {
            case "model": category = .model
            case "thought_level": category = .effort
            case "mode": category = .mode
            default: category = .other
            }
            let choices = (raw["options"] as? [[String: Any]] ?? []).compactMap { choice($0, valueKey: "value") }
            options.append(HarnessOption(id: id, name: raw["name"] as? String ?? id, category: category, current: current, choices: choices))
            backing[id] = .config
        }
        guard options.isEmpty else { return (options, backing) }
        if let modes = result["modes"] as? [String: Any], let current = modes["currentModeId"] as? String {
            let choices = (modes["availableModes"] as? [[String: Any]] ?? []).compactMap { choice($0, valueKey: "id") }
            options.append(HarnessOption(id: "mode", name: "Mode", category: .mode, current: current, choices: choices))
            backing["mode"] = .mode
        }
        if let models = result["models"] as? [String: Any], let current = models["currentModelId"] as? String {
            let choices = (models["availableModels"] as? [[String: Any]] ?? []).compactMap { choice($0, valueKey: "modelId") }
            options.insert(HarnessOption(id: "model", name: "Model", category: .model, current: current, choices: choices), at: 0)
            backing["model"] = .model
        }
        return (options, backing)
    }

    /// (id, current choice's name) — the session line's parts.
    static func settings(from sessionResult: Any) -> [(id: String, value: String)] {
        options(from: sessionResult).0.map { ($0.id, $0.currentChoice?.name ?? $0.current) }
    }

    /// Changes one of the agent's settings. Remembered on the track either way; sent now if a
    /// session is open, else applied when one opens.
    public func setAgentOption(id: String, value: String) {
        setAgentOption(id: id, value: value, remember: true)
    }

    private func setAgentOption(id: String, value: String, remember: Bool) {
        if remember { onOptionChanged(id, value) }
        guard let index = agentOptions.firstIndex(where: { $0.id == id }),
              agentOptions[index].choices.contains(where: { $0.value == value }),
              agentOptions[index].current != value else { return }
        guard let sessionId, let connection else {
            // No session yet: shown now, sent when one opens (`applyPreferredOptions`).
            agentOptions[index].current = value
            notify(.phaseChanged)
            return
        }
        let previous = agentOptions[index].current
        agentOptions[index].current = value
        notify(.phaseChanged)
        let name = agentOptions[index].name
        let (method, params): (String, [String: Any])
        switch optionBacking[id] ?? .config {
        case .config: (method, params) = ("session/set_config_option", ["sessionId": sessionId, "configId": id, "value": value])
        case .mode: (method, params) = ("session/set_mode", ["sessionId": sessionId, "modeId": value])
        case .model: (method, params) = ("session/set_model", ["sessionId": sessionId, "modelId": value])
        }
        connection.request(method, params: params) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value):
                // Setting one option can change others (a model has its own effort levels).
                let (options, backing) = Self.options(from: value)
                if !options.isEmpty {
                    self.agentOptions = options
                    self.optionBacking = backing
                    self.notify(.phaseChanged)
                }
            case .failure(let error):
                if let index = self.agentOptions.firstIndex(where: { $0.id == id }) { self.agentOptions[index].current = previous }
                self.append(.meta("Couldn't change \(self.agent.displayName)'s \(name.lowercased()): \(error.localizedDescription)"))
                self.notify(.phaseChanged)
            }
        }
    }

    /// The track's remembered choices, applied to a freshly opened session. Sent before the
    /// first prompt on the same stream, so the prompt runs with them.
    private func applyPreferredOptions() {
        for (id, value) in preferredOptions() { setAgentOption(id: id, value: value, remember: false) }
    }

    // MARK: The turn's checkpoint

    /// Commits what the turn changed, however it was written (D1): paths the agent is known to
    /// have changed, plus paths that became dirty during the turn — minus paths the user saved
    /// in Make meanwhile, which are theirs. Runs once per turn.
    private func checkpointTurn() {
        guard let known = turnBaseline, let sessionStore else { turnBaseline = nil; return }
        let baseline: Set<String>? = turnBaselineUnknown ? nil : known
        turnBaseline = nil
        let root = rootProvider().path
        let touched = turnTouched
        let userSaved = UserSaveLog.shared.paths(savedSince: turnStartedAt, under: root)
        let shared = touched.intersection(userSaved)
        let firstLine = turnPrompt.split(separator: "\n").first.map(String.init) ?? ""
        let intent = firstLine.count > 72 ? String(firstLine.prefix(71)) + "…" : firstLine
        let commands = turnCommands
        let (trackKey, conversationId, agent) = (self.trackKey, self.conversationId, self.agent)
        let logURL = self.logURL
        // Only used back on the main actor, after the commit: it's carried through the background
        // hop, never touched there.
        nonisolated(unsafe) let ledger = sessionStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // A checkpoint is a commit: a folder that isn't a git repository (Agent works in any
            // folder, SIDE_RFC_AGENTS_ANYWHERE.md) has none, and nothing to report about it. Its
            // turns are Side's own history's (ShadowHistory) instead.
            guard GitPaths.runGit(["rev-parse", "--is-inside-work-tree"], cwd: root).output == "true" else { return }
            // Only touched paths that actually differ now: a path the agent changed and changed
            // back has nothing to commit, and `git add` of a vanished untracked path would fail.
            // A failed status here fails the commit's own status too, which is reported.
            let dirty = GitPaths.dirtyPaths(cwd: root) ?? []
            let (outcome, submodules) = CheckpointCommit.stageAndCommitReporting(root: root, baseline: baseline, knownChanged: touched.intersection(dirty),
                                                     userSaved: userSaved, message: intent.isEmpty ? "\(agent.displayName) checkpoint" : intent)
            var fileChanges: [CheckpointFileChange] = []
            if let sha = outcome?.commit?.sha {
                fileChanges = Self.numstat(sha: sha, cwd: root)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // The ledger entry is written even if this conversation has been put away in
                    // the meantime (the app quitting right after a turn): a commit with no
                    // checkpoint record can't be found in Review or undone from it.
                    var lines: [RunTranscriptEntry.Kind] = []
                    // Said whatever else happened (GIT-6).
                    if let note = CheckpointCommit.uncommittedSubmoduleNote(submodules) { lines.append(.failure(note)) }
                    switch outcome {
                    case .none, .nothingToCommit?:
                        break
                    case .failed(let step, let message)?:
                        lines.append(.failure("Couldn't create a checkpoint: git \(step) failed\(message.isEmpty ? "" : ": \(message)").\nThe changes are still in your working copy, uncommitted."))
                    case .committed(let sha, let paths)?, .committedIndexStale(let sha, let paths)?:
                        if let warning = outcome?.staleIndexWarning { lines.append(.failure(warning)) }
                        let names = paths.map { ($0 as NSString).lastPathComponent }
                        let described = intent.isEmpty
                            ? (names.count == 1 ? "Edited \(names[0])" : "Edited \(names.first ?? "files") and \(max(0, names.count - 1)) other files")
                            : intent
                        let checkpoint = Checkpoint(
                            trackKey: trackKey, agentSessionId: conversationId, declaredIntent: described,
                            changedFilePaths: paths, commandsRun: commands,
                            provenance: AgentProvenance(providerId: "acp:\(agent.id)", modelId: agent.displayName, instructionSourceSummary: "\(agent.displayName) conversation"),
                            gitCommitSHA: sha, fileChanges: fileChanges)
                        ledger.appendCheckpoint(checkpoint)
                        lines.append(.checkpoint(id: checkpoint.id, text: CheckpointCommit.checkpointMarker(checkpoint)))
                        let sharedNames = shared.sorted().map { ($0 as NSString).lastPathComponent }
                        if !sharedNames.isEmpty {
                            lines.append(.meta("Also has your own saved edits, committed with the agent's: \(sharedNames.joined(separator: ", "))."))
                        }
                        if let self {
                            for change in fileChanges {
                                let existing = self.appliedCounts[change.path] ?? (0, 0)
                                self.appliedCounts[change.path] = (existing.added + change.added, existing.removed + change.removed)
                            }
                        }
                    }
                    if let self {
                        for line in lines { self.append(line) }
                        self.persistNewEntries()
                    } else if let logURL {
                        OutsideSessionLog.append(lines.compactMap { OutsideSessionLog.record(for: RunTranscriptEntry(kind: $0)) }, to: logURL)
                    }
                }
            }
        }
    }

    /// Per-file line counts of one commit.
    private nonisolated static func numstat(sha: String, cwd: String) -> [CheckpointFileChange] {
        let result = GitPaths.runGitRaw(["show", "--numstat", "--format=", sha], cwd: cwd)
        guard result.success else { return [] }
        return result.output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { return nil }
            return CheckpointFileChange(path: parts[2], added: Int(parts[0]) ?? 0, removed: Int(parts[1]) ?? 0)
        }
    }

    // MARK: Content helpers

    /// A content block's text (`{"type":"text","text":…}`), or nil for images and the like.
    private static func text(_ content: Any?) -> String? {
        guard let block = content as? [String: Any], block["type"] as? String == "text" else { return nil }
        return block["text"] as? String
    }

    private static func toolKind(_ raw: Any?) -> AgentToolPresentation.Kind {
        (raw as? String).flatMap(AgentToolPresentation.Kind.init(rawValue:)) ?? .other
    }

    /// A tool call's diffs (`content` items of type `diff`), each file relative to the track.
    private func toolDiffs(_ update: [String: Any]) -> [AgentToolPresentation.Diff] {
        (update["content"] as? [[String: Any]] ?? []).compactMap { item in
            guard item["type"] as? String == "diff", let path = item["path"] as? String, let new = item["newText"] as? String else { return nil }
            let shown = contained(path).map { Self.relative($0, root: rootProvider()) } ?? path
            return AgentToolPresentation.Diff(path: shown, oldText: item["oldText"] as? String, newText: new)
        }
    }

    /// A tool call's files, each relative to the track when inside it: its `locations`, then
    /// the files its diffs change (an edit names its file only in its diff).
    private func toolLocations(_ update: [String: Any]) -> [AgentToolPresentation.Location] {
        var raw = (update["locations"] as? [[String: Any]] ?? []).map { ($0["path"] as? String, $0["line"] as? Int) }
        raw += (update["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "diff" }.map { ($0["path"] as? String, nil) }
        var seen = Set<String>()
        return raw.compactMap { path, line in
            guard let path else { return nil }
            let shown = contained(path).map { Self.relative($0, root: rootProvider()) } ?? path
            guard seen.insert(shown).inserted else { return nil }
            return AgentToolPresentation.Location(path: shown, line: line)
        }
    }

    /// One short line about what a finished tool produced: the files it changed, or its text.
    // MARK: Commands the agent runs itself

    /// Output, exit and status from a `tool_call` or `tool_call_update` for a command. Output
    /// comes as `_meta.terminal_output_delta` (new text) or `_meta.terminal_output` (all of it so
    /// far), the end as `_meta.terminal_exit`. An agent that sends none of it still reports the
    /// result as text content, which stands in for the output when the call completes.
    static func apply(_ update: [String: Any], to command: inout AgentCommandPresentation) {
        let meta = update["_meta"] as? [String: Any] ?? [:]
        if (update["rawInput"] as? [String: Any])?["run_in_background"] as? Bool == true { command.runsInBackground = true }
        var streamed = false
        if let delta = (meta["terminal_output_delta"] as? [String: Any])?["data"] as? String {
            command.appendOutput(delta)
            streamed = true
        }
        if let whole = (meta["terminal_output"] as? [String: Any])?["data"] as? String {
            command.replaceOutput(whole)
            streamed = true
        }
        var exitCode: Int?
        let exit = meta["terminal_exit"] as? [String: Any]
        if let exit { exitCode = (exit["exit_code"] as? NSNumber)?.intValue }
        let status = update["status"] as? String
        // Started in the background, its output is only where it went ("Command running in
        // background with ID: …"): not what it printed.
        if !streamed, status == "completed" || status == "failed", command.output.isEmpty, !command.runsInBackground {
            // Claude Code's output plain in rawOutput, and as Markdown (a fenced block) in content.
            var text = update["rawOutput"] as? String ?? (update["content"] as? [[String: Any]] ?? []).compactMap { item -> String? in
                guard item["type"] as? String == "content" else { return nil }
                return Self.text(item["content"]).map(Self.unfenced)
            }.joined(separator: "\n")
            // A failure's output leads with "Exit code N" (claude-agent-acp 0.114.0): the card says it.
            let firstLine = text.prefix { $0 != "\n" }
            if exitCode == nil, firstLine.hasPrefix("Exit code "), let code = Int(firstLine.dropFirst(10)) {
                exitCode = code
                text = String(text.dropFirst(firstLine.count + 1))
            }
            if !text.isEmpty { command.replaceOutput(text) }
        }
        if status == "failed" || (exitCode ?? 0) != 0 || (exit != nil && exitCode == nil && exit?["signal"] is String) {
            command.state = .failed(exitCode: exitCode)
        } else if status == "completed" || exit != nil {
            command.state = .finished(exitCode: exitCode)
        }
    }

    /// Text inside one Markdown fence (```console … ```), without it; any other text as it is.
    static func unfenced(_ text: String) -> String {
        var lines = text.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        guard lines.count >= 2, lines[0].hasPrefix("```"), lines[lines.count - 1] == "```" else { return text }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n")
    }

    /// Claude Code's Remote Control notice, its Markdown (quote, bold) set aside.
    static func isRemoteControlNotice(_ text: String) -> Bool {
        text.drop { $0.isWhitespace || $0 == ">" || $0 == "*" }.hasPrefix("Remote Control connected")
    }

    /// The command a tool call runs, from its raw input: a string, or an argument list whose
    /// shell wrapper (`bash -lc "…"`) is dropped.
    static func commandLine(_ rawInput: Any?) -> String? {
        guard let input = rawInput as? [String: Any] else { return nil }
        if let line = input["command"] as? String, !line.isEmpty { return line }
        guard let parts = input["command"] as? [String], !parts.isEmpty else { return nil }
        if parts.count >= 3, ["bash", "sh", "zsh", "/bin/bash", "/bin/sh", "/bin/zsh"].contains(parts[0]), parts[1].hasPrefix("-"), parts[1].contains("c") {
            return parts[2]
        }
        return parts.joined(separator: " ")
    }

    /// One redraw per frame for a command's card, however fast its output arrives.
    private func scheduleCommandRedraw(_ index: Int) {
        guard pendingCommandRedraws.insert(index).inserted, pendingCommandRedraws.count == 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            guard let self else { return }
            let indices = self.pendingCommandRedraws.sorted()
            self.pendingCommandRedraws.removeAll()
            for index in indices where self.entries.indices.contains(index) { self.notify(.updated(index)) }
            self.persistNewEntries()
        }
    }

    /// A turn that ends with commands still reported running: the agent won't report them now.
    private func settleRunningCommands() {
        for index in entries.indices {
            switch entries[index].kind {
            case .agentCommand(var command) where command.isRunning:
                command.state = .stopped
                replace(index, .agentCommand(command))
            case .agentCompaction(var compaction) where compaction.isRunning:
                compaction.isRunning = false
                replace(index, .agentCompaction(compaction))
            case .subagent(var subagent) where subagent.isRunning:
                subagent.state = .stopped
                subagent.steps = subagent.steps.map { step in
                    guard case .command(var command) = step, command.isRunning else { return step }
                    command.state = .stopped
                    return .command(command)
                }
                replace(index, .subagent(subagent))
            default: continue
            }
        }
    }

    // MARK: Compaction

    /// Claude Code's compaction (toolName "compact"): an entry of its own, compacting until its
    /// counts arrive (`rawOutput`, in an update after the one saying "completed").
    private func handleCompactionUpdate(_ update: [String: Any], isNew: Bool) -> Bool {
        let id = update["toolCallId"] as? String ?? ""
        let claude = (update["_meta"] as? [String: Any])?["claudeCode"] as? [String: Any]
        if isNew, claude?["toolName"] as? String == "compact" {
            streamingIndex = nil
            thinkingIndex = nil
            compactionIndex[id] = append(.agentCompaction(CompactionPresentation(isRunning: true)))
            return true
        }
        guard let index = compactionIndex[id], case .agentCompaction(var compaction) = entries[index].kind else { return false }
        if let output = update["rawOutput"] as? [String: Any] {
            compaction.automatic = output["trigger"] as? String == "auto"
            compaction.tokensBefore = (output["preTokens"] as? NSNumber)?.intValue
            compaction.tokensAfter = (output["postTokens"] as? NSNumber)?.intValue
            compaction.isRunning = false
        }
        if update["status"] as? String == "failed" { compaction.isRunning = false }
        replace(index, .agentCompaction(compaction))
        return true
    }

    // MARK: Subagents

    /// A subagent's own tool call (Claude Code's Agent), or a step of one (a tool call whose
    /// `parentToolUseId` names it), or its report (SubagentHandback): kept on its entry. False
    /// for anything else, which is the agent's own.
    private func handleSubagentUpdate(_ update: [String: Any], isNew: Bool) -> Bool {
        let id = update["toolCallId"] as? String ?? ""
        let claude = (update["_meta"] as? [String: Any])?["claudeCode"] as? [String: Any]
        let toolName = claude?["toolName"] as? String
        if let index = subagentEntryIndex[id], case .subagent(var subagent) = entries[index].kind {
            Self.apply(update, claude: claude, to: &subagent)
            replace(index, .subagent(subagent))
            return true
        }
        if isNew, toolName == "Agent" || toolName == "Task" {
            streamingIndex = nil
            thinkingIndex = nil
            var subagent = SubagentPresentation(title: "")
            Self.apply(update, claude: claude, to: &subagent)
            subagentEntryIndex[id] = append(.subagent(subagent))
            return true
        }
        guard let parent = claude?["parentToolUseId"] as? String, let index = subagentEntryIndex[parent],
              case .subagent(var subagent) = entries[index].kind else { return false }
        noteToolCall(id: id, update)
        if update["status"] as? String == "completed" { markTouched(byToolCall: id) }
        let input = update["rawInput"] as? [String: Any]
        if toolName == "SubagentHandback" {
            if let message = input?["message"] as? String, !message.isEmpty { subagent.report = message }
            if update["status"] as? String == "completed", subagent.isRunning { subagent.state = .finished }
            replace(index, .subagent(subagent))
            return true
        }
        let title = update["title"] as? String
        if let step = subagentStepIndex[id], subagent.steps.indices.contains(step) {
            switch subagent.steps[step] {
            case .command(var command):
                if let line = Self.commandLine(input) { command.command = line }
                Self.apply(update, to: &command)
                subagent.steps[step] = .command(command)
            case .tool(var tool):
                if let title { tool.title = title }
                if update["kind"] != nil { tool.kind = Self.toolKind(update["kind"]) }
                let locations = toolLocations(update)
                if !locations.isEmpty { tool.locations = locations }
                if let status = (update["status"] as? String).flatMap(AgentToolPresentation.Status.init(rawValue:)) { tool.status = status }
                if tool.isFinished, update["content"] != nil || tool.result.isEmpty { tool.result = Self.resultSummary(update["content"]) }
                subagent.steps[step] = .tool(tool)
            }
        } else if update["kind"] as? String == "execute" {
            var command = AgentCommandPresentation(command: Self.commandLine(input) ?? title ?? "Command")
            Self.apply(update, to: &command)
            subagentStepIndex[id] = subagent.steps.count
            subagent.steps.append(.command(command))
        } else {
            var tool = AgentToolPresentation(kind: Self.toolKind(update["kind"]), title: title ?? "Working", locations: toolLocations(update), diffs: toolDiffs(update))
            if let status = (update["status"] as? String).flatMap(AgentToolPresentation.Status.init(rawValue:)) { tool.status = status }
            if tool.isFinished { tool.result = Self.resultSummary(update["content"]) }
            subagentStepIndex[id] = subagent.steps.count
            subagent.steps.append(.tool(tool))
        }
        replace(index, .subagent(subagent))
        return true
    }

    /// The Agent call's own updates: its task, prompt and type as they arrive, and how it ended.
    /// Claude Code launches a subagent asynchronously and reports the call completed at once
    /// (`toolResponse.isAsync`): it's running until it hands back.
    static func apply(_ update: [String: Any], claude: [String: Any]?, to subagent: inout SubagentPresentation) {
        let input = update["rawInput"] as? [String: Any]
        if let description = input?["description"] as? String, !description.isEmpty {
            subagent.title = description
        } else if let title = update["title"] as? String, title != "Task", title != "Agent" {
            subagent.title = title
        }
        if let prompt = input?["prompt"] as? String { subagent.prompt = prompt }
        if let type = input?["subagent_type"] as? String { subagent.agentType = type }
        // Said in an update of its own, before the one saying "completed" (claude-agent-acp 0.114.0).
        if (claude?["toolResponse"] as? [String: Any])?["isAsync"] as? Bool == true { subagent.isAsync = true }
        switch update["status"] as? String {
        case "failed":
            subagent.state = .failed
        case "completed":
            guard !subagent.isAsync else { break }
            subagent.state = .finished
            if subagent.report.isEmpty {
                let raw = update["rawOutput"]
                subagent.report = (raw as? String) ?? (raw as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
        default: break
        }
    }

    private static func resultSummary(_ content: Any?) -> String {
        let items = content as? [[String: Any]] ?? []
        let changed = items.filter { $0["type"] as? String == "diff" }.compactMap { $0["path"] as? String }
        if !changed.isEmpty {
            return "Changed " + changed.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        }
        for item in items where item["type"] as? String == "content" {
            if let text = text(item["content"])?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let line = text.split(separator: "\n").first.map(String.init) ?? text
                return line.count > 120 ? String(line.prefix(120)) + "…" : line
            }
        }
        return "Done"
    }
}
