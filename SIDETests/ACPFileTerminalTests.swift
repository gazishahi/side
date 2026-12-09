import XCTest
@testable import Side
@testable import SideAgents

/// Harness RFC step 3 (D9): an outside agent reads and writes through Side, runs commands in
/// Run tabs of its own, and every turn that changed files ends in a checkpoint that doesn't
/// claim the user's own saves (audit F4).
@MainActor
final class ACPFileTerminalTests: XCTestCase {
    private var root: URL!
    private var live: [String: String] = [:]
    private var terminals: TerminalSessionManager!
    private var broker: ACPTerminalBroker!
    private var store: AgentSessionStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("acp3-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, text) in ["a.txt": "alpha\n", "b.txt": "bravo\n", "c.txt": "charlie\n", "d.txt": "delta\n"] {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        git(["init", "-q", "-b", "main"]); git(["config", "user.email", "t@t"]); git(["config", "user.name", "T"])
        git(["add", "."]); git(["commit", "-q", "-m", "base"])
        terminals = TerminalSessionManager(projectRoot: root) { [root] _ in root! }
        broker = ACPTerminalBroker(terminals: terminals)
        store = AgentSessionStore(stateDirectory: root.appendingPathComponent(".git/side-test", isDirectory: true))
        UserSaveLog.shared.removeAll()
        // Last-known agent settings are app-wide per agent id; tests start without any.
        UserDefaults.standard.removeObject(forKey: "SideACPKnownOptions.mock")
    }

    override func tearDown() async throws {
        terminals.teardownAll()
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func git(_ args: [String]) -> String {
        let result = GitPaths.runGit(args, cwd: root.path)
        XCTAssertTrue(result.success, "git \(args): \(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var remembered: [String: String] = [:]

    private func harness(autonomy: AgentAutonomy = .manual, takesImages: Bool = true) throws -> ACPHarness {
        let python = URL(fileURLWithPath: "/usr/bin/python3")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: python.path), "needs python3 for the mock agent")
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("mock-acp3-\(UUID().uuidString).py")
        try Self.mockAgent.write(to: script, atomically: true, encoding: .utf8)
        let agent = ACPAgent(id: "mock", displayName: "Mock", binary: "mock", installHint: "")
        let root = self.root!
        let bridge = WorkspaceBridge(liveBufferProvider: { [unowned self] url in self.live[url.lastPathComponent] },
                                     applyEditIntoOpenTab: { _, _ in false }, onRevealFileRequested: { _ in },
                                     runShellCommand: { _, _, done in done("") }, interruptShellCommand: {})
        var mode = AgentMode.default
        mode.autonomy = autonomy
        return ACPHarness(trackKey: "t", agent: agent,
                          launchProvider: { ACPLaunch(executable: python, arguments: [script.path], environment: ProcessInfo.processInfo.environment.merging(takesImages ? [:] : ["MOCK_NO_IMAGES": "1"]) { $1 }) },
                          rootProvider: { root }, bridgeProvider: { bridge }, modeProvider: { mode },
                          sessionStore: store, terminalHost: { [unowned self] in self.broker },
                          preferredOptions: { [unowned self] in self.remembered },
                          onOptionChanged: { [unowned self] id, value in self.remembered[id] = value })
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    /// Step 4: the session opens before any message, its settings show, a choice is sent to
    /// the agent and remembered, and a remembered choice is re-applied to the next session.
    func testAgentSettingsOpenEarlyChangeAndAreRemembered() throws {
        let h = try harness()
        defer { h.teardown() }
        h.prepareSession()
        XCTAssertTrue(waitFor { h.agentOptions.map(\.id) == ["model", "mode"] }, "the session opened without a message")
        XCTAssertEqual(h.phase, .idle)
        XCTAssertEqual(h.agentOptions.map(\.id), ["model", "mode"])
        XCTAssertEqual(h.agentOptions.first?.currentChoice?.name, "Big")
        XCTAssertFalse(h.agentOptions[1].actsWithoutAsking)

        h.setAgentOption(id: "mode", value: "auto")
        XCTAssertEqual(remembered, ["mode": "auto"])
        XCTAssertTrue(waitFor { h.agentOptions[1].current == "auto" })
        XCTAssertTrue(h.agentOptions[1].actsWithoutAsking, "Auto is a mode where edits land directly")

        // A fresh conversation is a fresh session: the remembered choice goes with it.
        remembered = ["model": "small"]
        h.startNewConversation()
        h.prepareSession()
        XCTAssertTrue(waitFor { h.agentOptions.first?.current == "small" }, "\(h.agentOptions)")
    }

    /// A message the agent sends as its session opens, outside any turn, leaves nothing pointing
    /// into the conversation: /new after it, and the new session's same message, used to index
    /// the emptied entry list and trap (0.8.6, the owner, 2026-12-04).
    func testANewConversationAfterAnOpeningMessageTakesTheNextOne() throws {
        try "Welcome back.".write(to: root.appendingPathComponent("note-on-open"), atomically: true, encoding: .utf8)
        let h = try harness()
        defer { h.teardown() }
        let said = { h.entries.compactMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } } }
        h.prepareSession()
        XCTAssertTrue(waitFor { said() == ["Welcome back."] }, "\(h.entries.map(\.kind))")
        h.startNewConversation()
        XCTAssertTrue(waitFor { said() == ["Welcome back."] }, "\(h.entries.map(\.kind))")
    }

    /// Claude Code with Remote Control on says so as each session opens, every launch: that's the
    /// session's state, not something said to the person, so it's not in the conversation; the
    /// session popover says Remote Control is on (the owner, 2026-12-07).
    func testRemoteControlsNoticeIsTheSessionsStateNotAMessage() throws {
        try "".write(to: root.appendingPathComponent("note-on-open"), atomically: true, encoding: .utf8)
        let h = try harness()
        defer { h.teardown() }
        XCTAssertFalse(h.remoteControl)
        h.prepareSession()
        XCTAssertTrue(waitFor { h.remoteControl })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(h.entries.isEmpty, "\(h.entries.map(\.kind))")
    }

    /// Claude Code reports a command's output twice: as Markdown in `content` (a ```console
    /// fence, which a card showed as text) and plain in `rawOutput`, a failure's led by "Exit
    /// code N" (claude-agent-acp 0.114.0). The card takes the plain one, the code as the exit.
    func testACommandsOutputIsClaudeCodesPlainTextAndItsExitCode() {
        var ran = AgentCommandPresentation(command: "echo done")
        ACPHarness.apply(["status": "completed", "rawOutput": "done",
                          "content": [["type": "content", "content": ["type": "text", "text": "```console\ndone\n```"]]]], to: &ran)
        XCTAssertEqual(ran.output, "done")
        XCTAssertEqual(ran.state, .finished(exitCode: nil))
        var failed = AgentCommandPresentation(command: "ls /nonexistent")
        ACPHarness.apply(["status": "failed", "rawOutput": "Exit code 1\nls: /nonexistent: No such file or directory",
                          "content": [["type": "content", "content": ["type": "text", "text": "```\nExit code 1\nls: /nonexistent: No such file or directory\n```"]]]], to: &failed)
        XCTAssertEqual(failed.output, "ls: /nonexistent: No such file or directory")
        XCTAssertEqual(failed.state, .failed(exitCode: 1))
        // Without rawOutput, the fence is still not the output.
        var fenced = AgentCommandPresentation(command: "date")
        ACPHarness.apply(["status": "completed", "content": [["type": "content", "content": ["type": "text", "text": "```console\nTue Dec  8\n```"]]]], to: &fenced)
        XCTAssertEqual(fenced.output, "Tue Dec  8")
    }

    /// A subagent's steps go in its card, not among the agent's: a step arriving mid-reply cut
    /// the reply in two, its rest in a new bubble after the step (the owner, 2026-12-08).
    func testASubagentsStepsAreItsOwnAndDontCutTheReply() throws {
        let h = try harness()
        defer { h.teardown() }
        XCTAssertEqual(run(h, "subagent"), "The subagent is looking around.")
        let subagents = h.entries.compactMap { if case .subagent(let s) = $0.kind { return s } else { return nil } }
        XCTAssertEqual(subagents.count, 1, "\(h.entries.map(\.kind))")
        let subagent = try XCTUnwrap(subagents.first)
        XCTAssertEqual(subagent.title, "Look around")
        XCTAssertEqual(subagent.agentType, "general-purpose")
        XCTAssertEqual(subagent.prompt, "List the files.")
        XCTAssertEqual(subagent.state, .finished, "launched isn't done; its handback is")
        XCTAssertEqual(subagent.report, "Found a.txt.")
        XCTAssertEqual(subagent.steps.count, 1, "the handback is its report, not a step")
        guard case .command(let ls)? = subagent.steps.first else { return XCTFail("\(subagent.steps)") }
        XCTAssertEqual(ls.command, "ls")
        XCTAssertEqual(ls.output, "a.txt")
        XCTAssertFalse(h.entries.contains { if case .agentCommand = $0.kind { return true } else { return false } }, "no step among the agent's own")
    }

    /// Launched isn't done: a subagent that never hands back before the turn ends was stopped,
    /// not finished, and "Async agent launched" is no report.
    func testALaunchedSubagentIsntDoneUntilItReportsBack() throws {
        let h = try harness()
        defer { h.teardown() }
        _ = run(h, "subagent-launched")
        let subagent = try XCTUnwrap(h.entries.lazy.compactMap { if case .subagent(let s) = $0.kind { return s } else { return nil } }.first)
        XCTAssertEqual(subagent.state, .stopped)
        XCTAssertEqual(subagent.report, "")
    }

    /// Claude Code's compaction is the conversation's, not a tool: an entry of its own that is
    /// compacting until its counts arrive, then says what it went from and to.
    func testCompactionIsItsOwnEntryWithItsCounts() throws {
        let h = try harness()
        defer { h.teardown() }
        _ = run(h, "compact")
        let compactions = h.entries.compactMap { if case .agentCompaction(let c) = $0.kind { return c } else { return nil } }
        XCTAssertEqual(compactions, [CompactionPresentation(isRunning: false, automatic: false, tokensBefore: 33075, tokensAfter: 14026)], "\(h.entries.map(\.kind))")
        XCTAssertFalse(h.entries.contains { if case .agentTool = $0.kind { return true } else { return false } }, "not a tool line")
    }

    /// The notice can come after the first message has gone out (seen at claude-agent-acp
    /// 0.114.0, 1.8 s into the turn): it still isn't the reply.
    func testRemoteControlsNoticeInTheFirstTurnIsntTheReply() throws {
        let h = try harness()
        defer { h.teardown() }
        XCTAssertEqual(run(h, "late-remote-control"), "The reply.")
        XCTAssertTrue(h.remoteControl)
    }

    /// The agent's own commands are read as its session opens, and replaced whole when it lists
    /// them again; a new conversation keeps the old list until the new session sends its own.
    func testTheAgentsCommandsAreReadAndKeptCurrent() throws {
        let h = try harness()
        defer { h.teardown() }
        h.prepareSession()
        XCTAssertTrue(waitFor { !h.availableCommands.isEmpty })
        XCTAssertEqual(h.availableCommands, [
            AgentCommand(name: "compact", description: "Clear history but keep a summary", hint: "<optional custom summarization instructions>"),
            AgentCommand(name: "review", description: "Review a pull request", hint: nil),
            AgentCommand(name: "mcp:github:pr", description: "An MCP prompt", hint: nil),
        ])
        _ = run(h, "recommands")
        XCTAssertEqual(h.availableCommands.map(\.name), ["compact", "deploy"])
        XCTAssertEqual(h.availableCommands.last?.hint, "environment")
        h.startNewConversation()
        XCTAssertEqual(h.availableCommands.map(\.name), ["compact", "deploy"], "kept until the new session lists its own")
        XCTAssertTrue(waitFor { h.availableCommands.count == 3 })
    }

    /// Opening a session ahead of time for an agent that isn't there is a note, not a failed run.
    func testPreparingAMissingAgentIsANoteNotAFailure() {
        let agent = ACPAgent(id: "mock", displayName: "Mock", binary: "mock", installHint: "install mock")
        let h = ACPHarness(trackKey: "t", agent: agent, launchProvider: { nil }, rootProvider: { FileManager.default.temporaryDirectory })
        h.prepareSession()
        XCTAssertTrue(waitFor { !h.entries.isEmpty })
        guard case .meta(let note)? = h.entries.last?.kind else { return XCTFail("\(h.entries.map(\.kind))") }
        XCTAssertTrue(note.contains("install mock"), note)
        XCTAssertEqual(h.phase, .idle)
    }

    /// Agents that predate `configOptions` describe modes and models separately.
    func testLegacyModesAndModelsBecomeOptions() {
        let result: [String: Any] = [
            "modes": ["currentModeId": "code", "availableModes": [["id": "code", "name": "Code"], ["id": "yolo", "name": "Yolo", "_meta": ["kind": "full_access"]]]],
            "models": ["currentModelId": "m1", "availableModels": [["modelId": "m1", "name": "Model One"]]],
        ]
        let (options, _) = ACPHarness.options(from: result)
        XCTAssertEqual(options.map(\.id), ["model", "mode"])
        XCTAssertEqual(options[0].currentChoice?.name, "Model One")
        var mode = options[1]
        mode.current = "yolo"
        XCTAssertTrue(mode.actsWithoutAsking)
    }

    /// Runs one scenario; `whileAsked` runs when the harness is waiting on the user.
    /// Everything the agent said, joined — consecutive message chunks merge into one line.
    private func run(_ harness: ACPHarness, _ scenario: String, whileAsked: ((ACPHarness) -> Void)? = nil) -> String {
        let done = expectation(description: "turn finished")
        done.assertForOverFulfill = false
        var handled = false
        // Finished once this turn has started: a turn before it leaves its end standing.
        var started = false
        harness.addObserver { _ in
            if harness.phase.isBusy || harness.phase == .awaitingApproval { started = true }
            if harness.phase == .awaitingApproval, !handled {
                handled = true
                DispatchQueue.main.async { whileAsked?(harness) }
            }
            if started, harness.phase == .finishedTurn || harness.phase == .blocked(.failed) { done.fulfill() }
        }
        harness.send("\(scenario) \(root.path)")
        wait(for: [done], timeout: 30)
        return harness.entries.compactMap { if case .assistantText(let text) = $0.kind { return text } else { return nil } }.joined(separator: "|")
    }

    private func waitForCheckpoint(_ harness: ACPHarness) -> Checkpoint? {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let checkpoint = store.checkpoints(forTrackKey: "t").last { return checkpoint }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        return nil
    }

    func testReadsAreContainedAndSeeUnsavedBuffers() throws {
        live["a.txt"] = "unsaved alpha"
        let h = try harness()
        defer { h.teardown() }
        let said = run(h, "read")
        XCTAssertTrue(said.contains("R1:unsaved alphaR2"), said)
        XCTAssertTrue(said.contains("R2:bravoR3"), "one line via line/limit: \(said)")
        XCTAssertTrue(said.contains("R3:ERR Refused: that path is outside"), said)
        XCTAssertTrue(said.contains("R4:ERR Refused: Side's own state"), said)
    }

    /// Editing a sent message (SIDE_RFC_AGENT_STAGE_POLISH.md, after step 6): Side asks for the
    /// agent's positions (`session.cursors`), keeps the one before each message, and an edit forks
    /// the agent's session there (`session/fork`) and sends the new text on the fork. The original
    /// is filed in History whole. The first message has no position: its edit is a new session.
    /// A message's position is kept in the record, so a reopened conversation can be edited too.
    func testEditingASentMessageForksTheConversationBeforeIt() throws {
        func turn(_ h: ACPHarness, _ go: () -> Void) {
            let done = expectation(description: "turn")
            done.assertForOverFulfill = false
            var started = false
            h.addObserver { _ in
                if h.phase.isBusy { started = true }
                if started, h.phase == .finishedTurn || h.phase == .blocked(.failed) { done.fulfill() }
            }
            go()
            wait(for: [done], timeout: 30)
        }
        func messages(_ h: ACPHarness) -> [String] { h.entries.compactMap { if case .userText(let t) = $0.kind { return t } else { return nil } } }
        func handle(_ h: ACPHarness, _ text: String) -> UUID? { h.entries.first { if case .userText(let t) = $0.kind { return t == text } else { return false } }?.sourceTurnId }
        func lastReply(_ h: ACPHarness) -> String? { h.entries.last { if case .assistantText = $0.kind { return true } else { return false } }.flatMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } } }

        let h = try harness()
        for text in ["echo first", "echo second", "echo third"] { turn(h) { h.send(text) } }
        XCTAssertEqual(lastReply(h), "on s: third")
        let second = try XCTUnwrap(handle(h, "echo second"))
        XCTAssertEqual(h.editableMessage(turnId: second)?.text, "echo second")
        XCTAssertNil(h.editableMessage(turnId: UUID()), "no such message")

        turn(h) { h.editAndResend(turnId: second, text: "echo second, edited", attachments: []) }
        XCTAssertEqual(messages(h), ["echo first", "echo second, edited"], "cut before the edited message, the new text in its place")
        XCTAssertEqual(lastReply(h), "on fork-s#1: second, edited", "on a fork made just before it")
        XCTAssertEqual(h.agentSessionId, "fork-s#1")
        let filed = store.outsideArchives(trackKey: "t", agentId: "mock")
        XCTAssertEqual(filed.count, 1, "the original is kept in History")

        // The first message: nothing before it, so a new session with the edit.
        let first = try XCTUnwrap(handle(h, "echo first"))
        XCTAssertNotNil(h.editableMessage(turnId: first))
        turn(h) { h.editAndResend(turnId: first, text: "echo again", attachments: []) }
        XCTAssertEqual(messages(h), ["echo again"])
        XCTAssertEqual(lastReply(h), "on s: again")
        turn(h) { h.send("echo more") }
        let more = try XCTUnwrap(handle(h, "echo more"))
        h.teardown()

        // Reopened from the record: the positions came back with their messages.
        let reopened = try harness()
        defer { reopened.teardown() }
        let kept = try XCTUnwrap(handle(reopened, "echo more"))
        XCTAssertNotEqual(kept, more, "a new handle, the same message")
        XCTAssertNotNil(reopened.editableMessage(turnId: kept), "editable after a relaunch")
        turn(reopened) { reopened.editAndResend(turnId: kept, text: "echo more, edited", attachments: []) }
        XCTAssertEqual(messages(reopened), ["echo again", "echo more, edited"])
        XCTAssertEqual(lastReply(reopened), "on fork-s#1: more, edited")
    }

    /// The agent's message ids are kept: a new id is a bubble of its own, and a message that
    /// repeats the turn's previous one word for word (Claude Code's /context, sent twice) isn't
    /// shown again.
    func testMessagesAreKeptApartByIdAndARepeatIsNotShownTwice() throws {
        let h = try harness()
        defer { h.teardown() }
        func replies() -> [String] { h.entries.compactMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } } }
        _ = run(h, "context")
        XCTAssertEqual(replies(), ["## Context Usage\n\n**Tokens:** 46.8k / 1m (5%)"], "the copy isn't shown")
        _ = run(h, "twomessages")
        XCTAssertEqual(Array(replies().suffix(2)), ["First part", "Second"], "one bubble a message")
    }

    /// What an edit can put back: the checkpoints made from its message on, none from a later one.
    func testAnEditKnowsTheCheckpointsFromItsMessageOn() throws {
        let h = try harness(autonomy: .full)
        defer { h.teardown() }
        _ = run(h, "unannounced")
        XCTAssertTrue(waitFor({ h.entries.contains { if case .checkpoint = $0.kind { return true } else { return false } } }), "a checkpoint line")
        _ = run(h, "echo")
        let handles = h.entries.compactMap(\.sourceTurnId)
        XCTAssertEqual(handles.count, 2)
        let (since, all) = h.checkpoints(fromMessage: handles[0])
        XCTAssertEqual(since.count, 1, "the first message's turn made one")
        XCTAssertEqual(all.count, 1)
        XCTAssertTrue(h.checkpoints(fromMessage: handles[1]).since.isEmpty, "none from the later message on")

        // Editing the later message keeps the first turn, so the pill still counts its checkpoint.
        let before = h.appliedEditCounts.map(\.path)
        XCTAssertFalse(before.isEmpty)
        let done = expectation(description: "edited turn")
        done.assertForOverFulfill = false
        var started = false
        h.addObserver { _ in
            if h.phase.isBusy { started = true }
            if started, h.phase == .finishedTurn { done.fulfill() }
        }
        h.editAndResend(turnId: handles[1], text: "echo again", attachments: [])
        wait(for: [done], timeout: 30)
        XCTAssertEqual(h.appliedEditCounts.map(\.path), before, "the kept part's checkpoint is still counted")
    }

    /// Claude Code's questions (AskUserQuestion, an ACP form) are asked on a card and answered
    /// there; Side says it can show forms, or Claude Code isn't allowed to ask. Skip is an
    /// answer (declined); Stop cancels; a question the agent takes back is withdrawn. Settled,
    /// each is kept in the record with how it ended.
    func testTheAgentsQuestionsAreAskedAndAnswered() throws {
        func waiting(_ h: ACPHarness) -> (UUID, QuestionPresentation)? {
            for entry in h.entries.reversed() { if case .question(let q) = entry.kind, q.outcome == nil { return (entry.id, q) } }
            return nil
        }
        func outcomes(_ h: ACPHarness) -> [QuestionPresentation.Outcome?] {
            h.entries.compactMap { if case .question(let q) = $0.kind { return q.outcome } else { return nil } }
        }
        let h = try harness()
        var seen: QuestionPresentation?
        let answered = run(h, "ask") { h in
            guard let (id, question) = waiting(h) else { return XCTFail("no question waiting") }
            seen = question
            h.answerQuestion(entryId: id, answers: ["question_0": "Postgres", "question_1": ["Auth", "Logs"], "question_1_custom": "Billing"])
        }
        XCTAssertTrue(answered.hasPrefix("forms:True |{"), "what it says after the answer is a message of its own: \(answered)")
        XCTAssertTrue(answered.hasSuffix(#"{"action": "accept", "content": {"question_0": "Postgres", "question_1": ["Auth", "Logs"], "question_1_custom": "Billing"}}"#), answered)
        let question = try XCTUnwrap(seen)
        XCTAssertEqual(question.fields.map(\.key), ["question_0", "question_0_custom", "question_1", "question_1_custom"])
        XCTAssertEqual(question.fields[0].kind, .pick([.init(value: "Postgres", title: "Postgres", detail: "Relational"), .init(value: "SQLite", title: "SQLite")]))
        XCTAssertEqual(question.fields[2].prompt, "Which extras?")
        XCTAssertTrue(question.isCompanion(question.fields[1]))
        XCTAssertEqual(outcomes(h).last, .answered("Which database?\tPostgres\nWhich extras?\tAuth, Logs, Billing"), "kept with each question, not its short title")

        let skipped = run(h, "ask") { h in if let (id, _) = waiting(h) { h.answerQuestion(entryId: id, answers: nil) } }
        XCTAssertTrue(skipped.hasSuffix(#"{"action": "decline"}"#), skipped)
        XCTAssertEqual(outcomes(h).last, .skipped)

        let stopped = run(h, "ask") { h in h.stop() }
        XCTAssertTrue(stopped.hasSuffix(#"{"action": "cancel"}"#), stopped)
        XCTAssertEqual(outcomes(h).last, .cancelled)

        _ = run(h, "askwithdraw")
        XCTAssertEqual(outcomes(h).last, .withdrawn, "taken back: no longer waiting")
        XCTAssertNil(waiting(h))
        h.teardown()

        let reopened = try harness()
        defer { reopened.teardown() }
        let kept = reopened.entries.compactMap { if case .question(let q) = $0.kind { return q.outcomeText } else { return nil } }
        XCTAssertEqual(kept, ["Which database?\tPostgres\nWhich extras?\tAuth, Logs, Billing", "Skipped", "Cancelled", "Withdrawn"], "each kept, with how it ended")
    }

    /// A picture attached in the composer reaches the agent as an ACP image block, ahead of the
    /// text, and shows in the transcript; one sent alone is a message too. An agent that can't
    /// take pictures gets the text, and the transcript says what was left out.
    func testAttachedImagesReachTheAgent() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
        let image = AgentImageAttachment(mediaType: "image/png", base64: png.base64EncodedString())
        func turn(_ h: ACPHarness, _ text: String, _ images: [AgentImageAttachment]) -> [RunTranscriptEntry.Kind] {
            let before = h.entries.count
            let done = expectation(description: "turn")
            done.assertForOverFulfill = false
            // Finished once it has started: the last turn's end still stands as this one's message goes in.
            var started = false
            h.addObserver { _ in
                if h.phase.isBusy { started = true }
                if started, h.phase == .finishedTurn || h.phase == .blocked(.failed) { done.fulfill() }
            }
            h.send(text, attachments: images)
            wait(for: [done], timeout: 30)
            return h.entries.dropFirst(before).map(\.kind)
        }
        func said(_ kinds: [RunTranscriptEntry.Kind]) -> String { kinds.compactMap { if case .assistantText(let t) = $0 { return t } else { return nil } }.joined() }
        func images(_ kinds: [RunTranscriptEntry.Kind]) -> [Data] { kinds.compactMap { if case .userImage(let d) = $0 { return d } else { return nil } } }

        let h = try harness()
        let both = turn(h, "images \(root.path)", [image, image])
        XCTAssertEqual(said(both), "image:image/png:12,image:image/png:12,text")
        XCTAssertEqual(images(both), [png, png], "shown in the transcript")
        let alone = turn(h, "", [image])
        XCTAssertEqual(said(alone), "image:image/png:12", "a picture alone is sent")
        h.teardown()

        // Kept in Side's record: reopened, each picture is back after its message.
        let reopened = try harness()
        let kinds = reopened.entries.map(\.kind)
        XCTAssertEqual(images(kinds), [png, png, png], "the pictures come back")
        let order = kinds.compactMap { kind -> String? in
            switch kind {
            case .userText: return "user"
            case .userImage: return "image"
            case .assistantText: return "text"
            default: return nil
            }
        }
        XCTAssertEqual(order, ["user", "image", "image", "text", "image", "text"])
        reopened.teardown()

        let blind = try harness(takesImages: false)
        defer { blind.teardown() }
        let dropped = turn(blind, "images \(root.path)", [image])
        XCTAssertEqual(said(dropped), "text")
        XCTAssertTrue(dropped.contains { if case .meta(let t) = $0 { return t == "Mock doesn't take images: sent without the image." } else { return false } }, "\(dropped)")
    }

    /// D9: allowed on the agent's own card → no second card. The turn's checkpoint holds the
    /// agent's writes (through Side and direct) and not the file the user saved meanwhile.
    func testAGrantedWriteAppliesOnceAndTheCheckpointLeavesTheUsersSaveOut() throws {
        let h = try harness()
        defer { h.teardown() }
        let said = run(h, "granted") { [root] harness in
            // The user saves their own file while the agent waits.
            try? "delta, mine\n".write(to: root!.appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)
            UserSaveLog.shared.record(root!.appendingPathComponent("d.txt"))
            guard let card = harness.entries.first(where: { if case .permissionRequest = $0.kind { return true }; return false }) else { return }
            harness.answerPermission(proposalId: card.id, optionId: "yes")
        }
        XCTAssertTrue(said.contains("W:ok"), said)
        XCTAssertFalse(h.entries.contains { if case .proposal = $0.kind { return true }; return false }, "no second card")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "alpha, agent\n")

        let checkpoint = try XCTUnwrap(waitForCheckpoint(h))
        let committed = Set(git(["show", "--name-only", "--format=", checkpoint.gitCommitSHA ?? "HEAD"]).split(separator: "\n").map(String.init))
        XCTAssertEqual(committed, ["a.txt", "e.txt"], "agent's writes in; the user's save out")
        XCTAssertEqual(git(["status", "--porcelain", "d.txt"]), "M d.txt", "the user's save is still theirs, uncommitted")
        XCTAssertEqual(checkpoint.provenance.providerId, "acp:mock")
    }

    /// D9: an unannounced write under Manual is a card; Apply writes it.
    func testAnUnannouncedWriteIsACardUnderManual() throws {
        let h = try harness(autonomy: .manual)
        defer { h.teardown() }
        let said = run(h, "unannounced") { harness in
            guard let card = harness.entries.first(where: { if case .proposal = $0.kind { return true }; return false }) else { return XCTFail("no card") }
            harness.resolve(proposalId: card.id, decision: .apply)
        }
        XCTAssertTrue(said.contains("W:ok"), said)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.txt"), encoding: .utf8), "bravo, agent\n")
    }

    /// …and Full applies it without asking.
    func testAnUnannouncedWriteAppliesUnderFull() throws {
        let h = try harness(autonomy: .full)
        defer { h.teardown() }
        let said = run(h, "unannounced")
        XCTAssertTrue(said.contains("W:ok"), said)
        XCTAssertFalse(h.entries.contains { if case .proposal = $0.kind { return true }; return false })
    }

    func testAWriteWhoseBaseMovedIsRefused() throws {
        let h = try harness(autonomy: .full)
        defer { h.teardown() }
        let said = run(h, "stale")
        XCTAssertTrue(said.contains("W:ERR Refused: c.txt changed since you read it"), said)
        XCTAssertTrue(said.contains("N:ERR Refused: d.txt already exists and hasn't been read"), said)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("c.txt"), encoding: .utf8), "charlie, elsewhere\n")
    }

    /// Terminals are Run tabs of their own running the command directly; a cwd outside the
    /// worktree is refused; release closes the tab.
    func testTerminalsRunInTheirOwnTabs() throws {
        let h = try harness()
        defer { h.teardown() }
        let said = run(h, "term")
        XCTAssertTrue(said.contains("T:exit=0"), said)
        XCTAssertTrue(said.contains("T:out=hello-acp"), said)
        XCTAssertTrue(said.contains("T2:ERR Refused: / is outside"), said)
        XCTAssertTrue(terminals.sessions(forTrackKey: "t").isEmpty, "released tab is closed")
    }

    /// A turn that goes silent says so instead of looking busy forever.
    func testASilentTurnStallsVisibly() throws {
        let h = try harness()
        defer { h.teardown() }
        h.stallInterval = 1.5
        let stalled = expectation(description: "stalled")
        stalled.assertForOverFulfill = false
        h.addObserver { _ in if h.phase == .blocked(.stalled) { stalled.fulfill() } }
        h.send("silent \(root.path)")
        wait(for: [stalled], timeout: 20)
        guard case .failure(let message)? = h.entries.last(where: { if case .failure = $0.kind { return true }; return false })?.kind else { return XCTFail("no failure") }
        XCTAssertTrue(message.contains("No response from Mock"), message)
    }

    /// The session line says which model, effort, mode and account the agent runs as.
    func testSessionSettingsNameTheCurrentChoices() {
        let result: [String: Any] = ["configOptions": [
            ["id": "model", "currentValue": "opus[1m]", "options": [["value": "opus[1m]", "name": "Opus 5.5"], ["value": "sonnet", "name": "Sonnet 5"]]],
            ["id": "effort", "currentValue": "medium", "options": [["value": "medium", "name": "Medium"]]],
            ["id": "mode", "currentValue": "auto", "options": [["value": "auto", "name": "Auto"]]],
        ]]
        let settings = ACPHarness.settings(from: result)
        XCTAssertEqual(settings.map(\.id), ["model", "effort", "mode"])
        XCTAssertEqual(settings.map(\.value), ["Opus 5.5", "Medium", "Auto"])
        XCTAssertEqual(ACPAgent.agent(id: "claude-code")?.apiKeyVariables, ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"])
    }

    /// Opt-in (`TEST_RUNNER_SIDE_LIVE_ACP=1`): the real Claude Code adapter, launched the way the
    /// app launches it — API keys hidden, so it runs on the user's subscription — answers a
    /// prompt and names its model and account.
    func testLiveClaudeCodeAnswers() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIDE_LIVE_ACP"] == "1", "live agent test is opt-in")
        let adapter = URL(fileURLWithPath: "/opt/homebrew/bin/claude-agent-acp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: adapter.path), "claude-agent-acp not installed")
        let agent = try XCTUnwrap(ACPAgent.agent(id: "claude-code"))
        let environment = agent.launchEnvironment(from: LanguageServerRegistry.environmentForSpawning())
        let root = self.root!
        let h = ACPHarness(trackKey: "t", agent: agent, launchProvider: { ACPLaunch(executable: adapter, arguments: [], environment: environment) },
                           rootProvider: { root }, sessionStore: store, terminalHost: { [unowned self] in self.broker })
        defer { h.teardown() }
        let done = expectation(description: "answered")
        done.assertForOverFulfill = false
        h.addObserver { _ in if h.phase == .finishedTurn || h.phase == .blocked(.failed) || h.phase == .blocked(.stalled) { done.fulfill() } }
        h.send("Reply with exactly the word: ok")
        wait(for: [done], timeout: 120)
        XCTAssertEqual(h.phase, .finishedTurn, "\(h.entries.map(\.kind))")
        let said = h.entries.compactMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } }.joined()
        XCTAssertTrue(said.lowercased().contains("ok"), said)
        XCTAssertTrue(h.agentOptions.contains { $0.category == .model && !$0.choices.isEmpty }, "\(h.agentOptions)")
        XCTAssertTrue(h.agentOptions.contains { $0.category == .effort }, "\(h.agentOptions)")
        XCTAssertNotNil(h.accountLabel)
    }

    /// Subscription: every key variable removed. API key: the stored key (else one already in
    /// the environment) in the first variable.
    func testSignInShapesTheAgentsEnvironment() {
        let agent = ACPAgent(id: "test-signin-\(UUID().uuidString)", displayName: "T", binary: "t", installHint: "",
                             apiKeyVariables: ["PRIMARY_KEY", "OTHER_KEY"])
        defer { agent.setAPIKey(nil); UserDefaults.standard.removeObject(forKey: "SideACPSignIn.\(agent.id)") }
        let base = ["PATH": "/bin", "OTHER_KEY": "from-env"]
        agent.signIn = .subscription
        XCTAssertEqual(agent.launchEnvironment(from: base), ["PATH": "/bin"])
        agent.signIn = .apiKey
        XCTAssertEqual(agent.launchEnvironment(from: base), ["PATH": "/bin", "PRIMARY_KEY": "from-env"], "no stored key: the environment's")
        agent.setAPIKey("stored")
        XCTAssertEqual(agent.launchEnvironment(from: base), ["PATH": "/bin", "PRIMARY_KEY": "stored"])
    }

    /// Settings › Agents › "Let Claude control Chrome": Claude Code started with the Claude in
    /// Chrome tools (CLAUDE_CODE_ENABLE_CFC, checked at claude-agent-acp 0.114.0), off unless chosen.
    func testClaudeCodeControlsChromeOnlyWhenChosen() throws {
        let agent = try XCTUnwrap(ACPAgent.agent(id: "claude-code"))
        let saved = agent.controlsChrome
        defer { agent.controlsChrome = saved }
        agent.controlsChrome = false
        XCTAssertNil(agent.launchEnvironment(from: ["PATH": "/bin"])["CLAUDE_CODE_ENABLE_CFC"])
        agent.controlsChrome = true
        XCTAssertEqual(agent.launchEnvironment(from: ["PATH": "/bin"])["CLAUDE_CODE_ENABLE_CFC"], "1")
        XCTAssertFalse(try XCTUnwrap(ACPAgent.agent(id: "codex")).offersChrome, "Claude Code's alone")
    }

    /// Codex's and Gemini's real method lists (read from their packages, 2026-09-23).
    func testTheRightSignInMethodIsChosen() {
        let codex: [[String: Any]] = [
            ["id": "api-key", "name": "API Key", "_meta": ["api-key": ["provider": "openai"]]],
            ["id": "chat-gpt", "name": "ChatGPT"], ["id": "chat-gpt-device-code", "name": "ChatGPT (device code)"], ["id": "gateway", "name": "Gateway"],
        ]
        let gemini: [[String: Any]] = [
            ["id": "oauth-personal", "name": "Log in with Google"], ["id": "gemini-api-key", "name": "Gemini API key", "_meta": ["api-key": ["provider": "google"]]],
            ["id": "vertex-ai", "name": "Vertex AI"], ["id": "gateway", "name": "AI API Gateway"],
        ]
        XCTAssertEqual(ACPHarness.signInMethod(codex, for: .subscription)?["id"] as? String, "chat-gpt")
        XCTAssertEqual(ACPHarness.signInMethod(codex, for: .apiKey)?["id"] as? String, "api-key")
        XCTAssertEqual(ACPHarness.signInMethod(gemini, for: .subscription)?["id"] as? String, "oauth-personal")
        XCTAssertEqual(ACPHarness.signInMethod(gemini, for: .apiKey)?["id"] as? String, "gemini-api-key")
        XCTAssertNil(ACPHarness.signInMethod([], for: .subscription), "Claude Code lists none")
    }

    /// An agent that lists sign-in methods is told the chosen one before a session opens.
    func testTheAgentIsSignedInBeforeTheSessionOpens() throws {
        let python = URL(fileURLWithPath: "/usr/bin/python3")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: python.path))
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("mock-auth-\(UUID().uuidString).py")
        try #"""
import json, sys
def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
authed = None
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method")
    if meth == "initialize": send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1, "authMethods": [
        {"id": "key", "name": "Key", "_meta": {"api-key": {}}}, {"id": "login", "name": "Login"}]}})
    elif meth == "authenticate": authed = m["params"]["methodId"]; send({"jsonrpc": "2.0", "id": m["id"], "result": {}})
    elif meth == "session/new":
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "s", "configOptions": [{"id": "who", "name": "Who", "type": "select", "currentValue": str(authed), "options": [{"value": str(authed), "name": str(authed)}]}]}})
"""#.write(to: script, atomically: true, encoding: .utf8)
        let agent = ACPAgent(id: "mock-auth", displayName: "Mock", binary: "mock", installHint: "")
        defer { UserDefaults.standard.removeObject(forKey: "SideACPKnownOptions.mock-auth") }
        for (choice, expected) in [(ACPAgent.SignIn.apiKey, "key"), (.subscription, "login")] {
            let h = ACPHarness(trackKey: "t", agent: agent,
                               launchProvider: { ACPLaunch(executable: python, arguments: [script.path], environment: ProcessInfo.processInfo.environment, signIn: choice) },
                               rootProvider: { FileManager.default.temporaryDirectory })
            h.prepareSession()
            // The pill may show last-known settings first; wait for this session's own answer.
            XCTAssertTrue(waitFor { h.agentOptions.first { $0.id == "who" }?.current == expected }, "\(choice): \(h.agentOptions)")
            h.teardown()
        }
    }

    func testCustomAgentsAreAddedAndRemoved() {
        let added = ACPAgent.addCustom(name: "OpenCode", command: "opencode", arguments: ["acp"], apiKeyVariable: " ")
        defer { ACPAgent.removeCustom(id: added.id) }
        XCTAssertTrue(added.isCustom)
        XCTAssertEqual(ACPAgent.agent(id: added.id)?.arguments, ["acp"])
        XCTAssertFalse(added.acceptsAPIKey, "a blank variable means no key")
        ACPAgent.removeCustom(id: added.id)
        XCTAssertNil(ACPAgent.agent(id: added.id))
    }

    /// Step 5: the conversation is Side's to keep. A relaunch shows it again, nothing twice, and
    /// the agent's own session is reopened (so it remembers) without its replay being drawn.
    func testTheConversationSurvivesARelaunchAndTheAgentsSessionIsReopened() throws {
        var h = try harness(autonomy: .full)
        _ = run(h, "unannounced")
        let before = h.entries.compactMap { entry -> String? in
            switch entry.kind {
            case .userText(let t), .assistantText(let t): return t
            default: return nil
            }
        }
        XCTAssertEqual(before.count, 2)
        XCTAssertNotNil(waitForCheckpoint(h))
        h.teardown()

        // "Relaunch": a new harness for the same track and agent.
        h = try harness(autonomy: .full)
        defer { h.teardown() }
        let after = h.entries.compactMap { entry -> String? in
            switch entry.kind {
            case .userText(let t), .assistantText(let t): return t
            default: return nil
            }
        }
        XCTAssertEqual(after, before, "the record brings the conversation back")
        XCTAssertTrue(h.entries.contains { if case .checkpoint = $0.kind { return true }; return false }, "with its checkpoint line")

        h.prepareSession()
        XCTAssertTrue(waitFor { h.agentOptions.first?.current == "small" }, "session/load reopened the agent's session: \(h.agentOptions)")
        let text = h.entries.compactMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } }.joined()
        XCTAssertFalse(text.contains("REPLAYED"), "the agent's replay isn't drawn a second time")

        // A second turn appends; a third launch shows both turns once.
        _ = run(h, "unannounced")
        h.teardown()
        h = try harness(autonomy: .full)
        let users = h.entries.filter { if case .userText = $0.kind { return true }; return false }
        XCTAssertEqual(users.count, 2)
    }

    /// New Conversation files the old one in History; opening it brings it back and files the
    /// current one in its place.
    func testPastOutsideConversationsAreInHistoryAndReopen() throws {
        let h = try harness(autonomy: .full)
        defer { h.teardown() }
        _ = run(h, "read")
        h.startNewConversation()
        XCTAssertTrue(h.entries.isEmpty)
        _ = run(h, "unannounced")
        let history = h.archivedConversations
        XCTAssertEqual(history.count, 1)
        XCTAssertTrue(history[0].title.hasPrefix("read "), history[0].title)

        XCTAssertTrue(h.openArchivedConversation(id: history[0].id))
        let users = h.entries.compactMap { if case .userText(let t) = $0.kind { return t } else { return nil } }
        XCTAssertEqual(users.count, 1)
        XCTAssertTrue(users[0].hasPrefix("read "))
        XCTAssertEqual(h.archivedConversations.count, 1, "the other conversation took its place in History")
        XCTAssertTrue(h.archivedConversations[0].title.hasPrefix("unannounced "))
    }

    /// Shared chats (SIDE_RFC_SHARED_CLAUDE_SESSIONS.md): the agent's own sessions for the
    /// folder are listed newest first; opening one Side has no record of draws its replay (the
    /// user's words included), files the current conversation in History, settles what the
    /// replay left running, and keeps the result, so a relaunch shows it without a replay.
    func testAChatFromTerminalOpensWithItsHistoryDrawn() throws {
        var h = try harness(autonomy: .full)
        _ = run(h, "read")
        var listed: [ACPHarness.ListedSession]?
        h.listSessions { listed = $0 }
        XCTAssertTrue(waitFor { listed != nil })
        XCTAssertEqual(listed?.map(\.id), ["terminal-chat", "s", "older"], "newest first")
        XCTAssertEqual(listed?.first?.title, "Fix the pill")
        XCTAssertNotNil(listed?.first?.updatedAt)

        XCTAssertTrue(h.openListedSession(id: "terminal-chat"))
        XCTAssertTrue(waitFor { h.entries.contains { if case .assistantText(let t) = $0.kind { return t == "Fixed it." }; return false } })
        XCTAssertTrue(waitFor { h.agentSessionId == "terminal-chat" && h.agentOptions.first?.current == "big" })
        let users = h.entries.compactMap { if case .userText(let t) = $0.kind { return t } else { return nil } }
        XCTAssertEqual(users, ["Fix the pill"], "the chunks are one message")
        XCTAssertTrue(h.entries.contains { if case .agentCommand(let c) = $0.kind { return !c.isRunning }; return false }, "nothing replayed is left running")
        XCTAssertEqual(h.plan.map(\.content), ["Read the pill", "Fix its width"])
        XCTAssertEqual(h.plan.last?.status, .inProgress)
        XCTAssertEqual(h.archivedConversations.count, 1, "the conversation before is in History")
        XCTAssertEqual(h.phase, .idle)

        // Relaunch: Side's record shows it; the reopen doesn't draw the replay twice.
        h.teardown()
        h = try harness(autonomy: .full)
        defer { h.teardown() }
        XCTAssertEqual(h.entries.compactMap { if case .userText(let t) = $0.kind { return t } else { return nil } }, ["Fix the pill"])
        let count = h.entries.count
        h.prepareSession()
        XCTAssertTrue(waitFor { h.agentOptions.first?.current == "big" })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(h.entries.count, count, "no second copy")

        // Opening the conversation History holds by its session reopens Side's record of it.
        XCTAssertTrue(h.openListedSession(id: "s"))
        XCTAssertTrue(h.entries.contains { if case .userText(let t) = $0.kind { return t.hasPrefix("read ") }; return false }, "\(h.entries.map(\.kind))")
    }

    /// Continue in Terminal: Agent says so, lets go of the session, and keeps its id so the
    /// next message here reopens it.
    func testHandingASessionOffKeepsItsId() throws {
        let h = try harness(autonomy: .full)
        defer { h.teardown() }
        _ = run(h, "read")
        XCTAssertEqual(h.agentSessionId, "s")
        h.handOffSession()
        XCTAssertEqual(h.agentSessionId, "s")
        guard case .meta(let note)? = h.entries.last?.kind else { return XCTFail("\(h.entries.map(\.kind))") }
        XCTAssertEqual(note, "Continued in Terminal.")
    }

    func testPlanEntriesAreRead() {
        let items = ACPHarness.planItems([["content": "A", "status": "completed"], ["content": "", "status": "pending"], ["content": "B", "status": "odd"]])
        XCTAssertEqual(items, [AgentPlanItem(content: "A", status: .completed), AgentPlanItem(content: "B", status: .pending)])
    }

    /// A reopen cut short by Side itself (a window closing mid-load) isn't the agent refusing:
    /// nothing is said, and nothing is left in the record for the next launch.
    func testAReopenStoppedBySideLeavesNoNotice() throws {
        let url = store.outsideLogURL(trackKey: "t", agentId: "mock")
        OutsideSessionLog.append([.init(kind: .header, conversationId: UUID(), agentId: "mock", agentSessionId: "slow"),
                                  .init(kind: .user, text: "earlier")], to: url)
        var h = try harness()
        h.prepareSession()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        h.teardown()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(h.entries.contains { if case .meta = $0.kind { return true }; return false }, "\(h.entries.map(\.kind))")
        h = try harness()
        defer { h.teardown() }
        XCTAssertEqual(h.entries.count, 1, "the record has only the conversation: \(h.entries.map(\.kind))")
    }

    /// An agent that dies while reopening is reported once, with what it said, not as a refusal
    /// followed by "The agent isn't running".
    func testAnAgentThatDiesReopeningIsReportedOnce() throws {
        let url = store.outsideLogURL(trackKey: "t", agentId: "mock")
        OutsideSessionLog.append([.init(kind: .header, conversationId: UUID(), agentId: "mock", agentSessionId: "crash"),
                                  .init(kind: .user, text: "earlier")], to: url)
        let h = try harness()
        defer { h.teardown() }
        h.prepareSession()
        XCTAssertTrue(waitFor { h.entries.contains { if case .meta = $0.kind { return true }; return false } })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let notes = h.entries.compactMap { if case .meta(let t) = $0.kind { return t } else { return nil } }
        XCTAssertEqual(notes.count, 1, "\(notes)")
        XCTAssertTrue(notes.first?.contains("session store is corrupt") == true, "\(notes)")
        XCTAssertFalse(notes.contains { $0.contains("couldn't reopen") || $0.contains("isn't running") }, "\(notes)")
    }

    /// An agent that can't reopen the session starts a new one, and says the agent won't remember.
    func testAFailedReopenStartsANewSessionAndSaysSo() throws {
        let url = store.outsideLogURL(trackKey: "t", agentId: "mock")
        OutsideSessionLog.append([.init(kind: .header, conversationId: UUID(), agentId: "mock", agentSessionId: "gone"),
                                  .init(kind: .user, text: "earlier")], to: url)
        let h = try harness()
        defer { h.teardown() }
        XCTAssertEqual(h.entries.count, 1)
        h.prepareSession()
        XCTAssertTrue(waitFor { h.entries.contains { if case .meta(let t) = $0.kind { return t.contains("couldn't reopen") }; return false } })
        XCTAssertTrue(waitFor { h.agentOptions.first?.current == "big" }, "a new session opened")
    }

    /// Claude Code keeps a session only once a message is sent in it: one opened and left empty
    /// can't be reopened ("Resource not found", claude-agent-acp 0.114.0). Kept as the
    /// conversation's session, it took the place of the one that remembered, and each launch said
    /// "couldn't reopen" (the owner, 2026-12-07). A session is the conversation's once it's sent to.
    func testASessionNothingWasSentInIsNotKeptForTheNextLaunch() throws {
        let url = store.outsideLogURL(trackKey: "t", agentId: "mock")
        OutsideSessionLog.append([.init(kind: .header, conversationId: UUID(), agentId: "mock", agentSessionId: "gone"),
                                  .init(kind: .user, text: "earlier")], to: url)
        let h = try harness()
        defer { h.teardown() }
        h.prepareSession()
        XCTAssertTrue(waitFor { h.agentOptions.first?.current == "big" }, "a new session opened")
        XCTAssertNotEqual(OutsideSessionLog.read(url).agentSessionId, "s", "nothing was sent in it")
        _ = run(h, "read")
        XCTAssertEqual(OutsideSessionLog.read(url).agentSessionId, "s", "sent to, it's the conversation's")
    }

    /// Side draws a ```mermaid block as a diagram, and Claude Code didn't know: asked for a
    /// diagram, it drew one in text (the owner, 2026-12-07). An agent that takes instructions from
    /// its client (`sessionCapabilities.systemPrompt`) is told, appended to its own.
    func testTheAgentIsToldSideDrawsMermaid() throws {
        let h = try harness()
        defer { h.teardown() }
        let said = run(h, "system-prompt")
        let prompt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(said.utf8)) as? [String: Any], said)
        XCTAssertEqual(prompt["mode"] as? String, "append")
        let text = ((prompt["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
        XCTAssertTrue(text.contains("```mermaid"), text)
    }

    /// Opt-in live: Claude Code remembers across a relaunch, through `session/load`.
    func testLiveClaudeCodeRemembersAcrossARelaunch() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIDE_LIVE_ACP"] == "1", "live agent test is opt-in")
        let adapter = URL(fileURLWithPath: "/opt/homebrew/bin/claude-agent-acp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: adapter.path))
        let agent = try XCTUnwrap(ACPAgent.agent(id: "claude-code"))
        let environment = agent.launchEnvironment(from: LanguageServerRegistry.environmentForSpawning())
        let root = self.root!
        func make() -> ACPHarness {
            ACPHarness(trackKey: "t", agent: agent, launchProvider: { ACPLaunch(executable: adapter, arguments: [], environment: environment) },
                       rootProvider: { root }, sessionStore: store, terminalHost: { [unowned self] in self.broker })
        }
        func ask(_ h: ACPHarness, _ text: String) -> String {
            let done = expectation(description: text)
            done.assertForOverFulfill = false
            let token = h.addObserver { _ in if h.phase == .finishedTurn || h.phase == .blocked(.failed) || h.phase == .blocked(.stalled) { done.fulfill() } }
            h.send(text)
            wait(for: [done], timeout: 120)
            h.removeObserver(token)
            return h.entries.compactMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } }.last ?? ""
        }
        let first = make()
        _ = ask(first, "Remember this word for later: pelican. Reply with just: ok")
        first.teardown()
        let second = make()
        defer { second.teardown() }
        let answer = ask(second, "What word did I ask you to remember? Reply with just the word.")
        XCTAssertTrue(answer.lowercased().contains("pelican"), answer)
    }

    /// Opt-in live (multi-agent step 1): Claude Code, handed Side's MCP server, calls Side's own
    /// `list_tracks` and reports what it returned.
    func testLiveClaudeCodeCallsSidesTrackTools() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIDE_LIVE_ACP"] == "1", "live agent test is opt-in")
        let adapter = URL(fileURLWithPath: "/opt/homebrew/bin/claude-agent-acp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: adapter.path))
        let agent = try XCTUnwrap(ACPAgent.agent(id: "claude-code"))
        let environment = agent.launchEnvironment(from: LanguageServerRegistry.environmentForSpawning())
        let root = self.root!
        let tracks = [AgentTrackSummary(branchName: "pelican-billing", intent: "Teach the pelican to invoice", status: "active", baseRef: "main", isCurrent: false, gitDirectory: root.path),
                      AgentTrackSummary(branchName: "t", intent: "This one", status: "active", baseRef: "main", isCurrent: true, gitDirectory: root.path)]
        let h = ACPHarness(trackKey: "t", agent: agent, launchProvider: { ACPLaunch(executable: adapter, arguments: [], environment: environment) },
                           rootProvider: { root }, sessionStore: store, terminalHost: { [unowned self] in self.broker },
                           toolServer: SideToolServer(), trackContext: { tracks })
        defer { h.teardown() }
        let done = expectation(description: "answered")
        done.assertForOverFulfill = false
        h.addObserver { _ in
            // Claude Code may ask before using a new MCP tool: allow it.
            for entry in h.entries {
                if case .permissionRequest(let p) = entry.kind, p.chosenOptionName == nil,
                   let allow = p.options.first(where: { $0.kind == .allowOnce || $0.kind == .allowAlways }) {
                    DispatchQueue.main.async { h.answerPermission(proposalId: entry.id, optionId: allow.id) }
                }
            }
            if h.phase == .finishedTurn || h.phase == .blocked(.failed) || h.phase == .blocked(.stalled) { done.fulfill() }
        }
        h.send("Call the list_tracks tool from the \"side\" MCP server. Reply with only the intent of the track that is not the current one.")
        wait(for: [done], timeout: 180)
        let answer = h.entries.compactMap { if case .assistantText(let t) = $0.kind { return t } else { return nil } }.joined()
        XCTAssertTrue(answer.lowercased().contains("pelican to invoice"), "\(answer)\n\(h.entries.map(\.kind))")
    }

    /// A command tab is never where the agent's typed commands go.
    func testACommandTabIsNeverTheAgentsShell() {
        let launch = TerminalViewController.CommandLaunch(command: "/bin/sleep", arguments: ["5"], environment: [:])
        let command = terminals.makeCommandSession(forTrackKey: "t", launch: launch, directory: root.path)
        XCTAssertFalse(terminals.agentSession(forTrackKey: "t") === command)
    }

    /// Audit F4 for Heron: a file the user saves while a batch waits isn't the agent's.
    func testStagingLeavesAUserSaveOut() throws {
        let baseline = GitPaths.dirtyPaths(cwd: root.path)
        try "alpha, agent\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "delta, mine\n".write(to: root.appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)
        let started = Date().addingTimeInterval(-1)
        UserSaveLog.shared.record(root.appendingPathComponent("d.txt"))
        let saved = UserSaveLog.shared.paths(savedSince: started, under: root.path)
        XCTAssertEqual(saved, ["d.txt"])
        let outcome = CheckpointCommit.stageAndCommit(root: root.path, baseline: baseline, knownChanged: ["a.txt"], userSaved: saved, message: "agent")
        guard case .committed(_, let paths)? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(paths, ["a.txt"])
    }

    private static let mockAgent = #"""
import json, sys, os, time
def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
def up(u): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": u}})
def say(t): up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": t}})
def sayas(t, mid): up({"sessionUpdate": "agent_message_chunk", "messageId": mid, "content": {"type": "text", "text": t}})
nid = [1000]
def call(method, params):
    nid[0] += 1; rid = nid[0]
    send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("id") == rid and "method" not in m: return m
    sys.exit(0)
state = {"model": "big", "mode": "ask", "forms": False, "cursors": False}
prompts = {}
forks = []
def options():
    return [{"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": state["model"],
             "options": [{"value": "big", "name": "Big"}, {"value": "small", "name": "Small"}]},
            {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": state["mode"],
             "options": [{"value": "ask", "name": "Ask first", "_meta": {"kind": "standard"}}, {"value": "auto", "name": "Auto", "description": "Decides itself", "_meta": {"kind": "auto_review"}}]}]
def res(m, key):
    return ("ERR " + m["error"]["message"]) if "error" in m else m["result"].get(key, "ok")
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method"); p = m.get("params", {})
    if meth == "initialize":
        state["forms"] = "form" in p.get("clientCapabilities", {}).get("elicitation", {})
        state["cursors"] = "cursors" in p.get("clientCapabilities", {}).get("session", {})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"list": {}, "fork": {}, "systemPrompt": {"mode": {"override": {}}}},
                                       "promptCapabilities": {"image": "MOCK_NO_IMAGES" not in os.environ}}}})
    elif meth == "session/new":
        prompts["s"] = 0
        state["systemPrompt"] = p.get("systemPrompt")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "s", "configOptions": options()}})
        # Claude Code with Remote Control on says so as a message as each session opens, outside any turn.
        # Or the file's own text, any message outside a turn.
        note = os.path.join(p["cwd"], "note-on-open")
        if os.path.exists(note): say(open(note).read() or "\n\n> **Remote Control connected:** Continue this session from claude.ai/code or the Claude mobile app: https://claude.ai/code/session_x\n> Run /remote-control off to disconnect.\n\n")
        up({"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "compact", "description": "Clear history but keep a summary", "input": {"hint": "<optional custom summarization instructions>"}},
            {"name": "review", "description": "Review a pull request"},
            {"name": "review", "description": "A repeat of a name"},
            {"name": "", "description": "Nameless"},
            {"name": "mcp:github:pr", "description": "An MCP prompt", "input": {"hint": ""}}]})
    elif meth == "session/list":
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessions": [
            {"sessionId": "older", "cwd": p["cwd"], "title": "Older chat", "updatedAt": "2026-11-01T10:00:00.000Z"},
            {"sessionId": "terminal-chat", "cwd": p["cwd"], "title": "Fix the pill", "updatedAt": "2026-11-06T10:00:00.000Z"},
            {"sessionId": "s", "cwd": p["cwd"], "title": "This one", "updatedAt": "2026-11-05T10:00:00Z"}]}})
    elif meth == "session/close": send({"jsonrpc": "2.0", "id": m["id"], "result": {}})
    elif meth == "session/load":
        if p["sessionId"] == "terminal-chat":
            # A chat started in a terminal: its replay is all Side will have of it.
            up({"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "Fix the "}})
            up({"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "pill"}})
            up({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Looking"}})
            up({"sessionUpdate": "tool_call", "toolCallId": "r1", "title": "Run ls", "kind": "execute", "status": "pending", "rawInput": {"command": "ls"}})
            up({"sessionUpdate": "plan", "entries": [{"content": "Read the pill", "status": "completed", "priority": "high"},
                                                     {"content": "Fix its width", "status": "in_progress", "priority": "high"}]})
            say("Fixed it.")
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"configOptions": options()}})
        elif p["sessionId"] == "slow":
            time.sleep(3)
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"configOptions": options()}})
        elif p["sessionId"] == "crash":
            sys.stderr.write("fatal: the session store is corrupt\n"); sys.stderr.flush()
            sys.exit(3)
        elif p["sessionId"] == "s":
            # Replays history, as a real agent does; Side's record already shows it.
            up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "REPLAYED"}})
            state["model"] = "small"
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"configOptions": options()}})
        else:
            send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32002, "message": "no such session"}})
    elif meth == "session/fork":
        # Claude Code's fork: the history before the cursor, copied into a new session.
        forks.append(p["cursorId"])
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "fork-" + p["cursorId"], "configOptions": options()}})
    elif meth == "session/set_config_option":
        state[p["configId"]] = p["value"]
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"configOptions": options()}})
    elif meth == "session/prompt":
        # As Claude Code announces it: the position before each prompt but a session's first.
        sid = p["sessionId"]
        if state["cursors"] and prompts.get(sid, 0) > 0:
            up({"sessionUpdate": "cursor_update", "cursorId": "%s#%d" % (sid, prompts[sid]), "capabilities": {"fork": {}},
                "anchor": {"type": "agent_message", "messageId": "m", "position": "after"}})
        prompts[sid] = prompts.get(sid, 0) + 1
        texts = [b["text"] for b in p["prompt"] if b["type"] == "text"]
        scenario, root = (texts[0].split(" ", 1) if texts else ("images", ""))
        f = lambda n: os.path.join(root, n)
        # Claude Code's AskUserQuestion, as claude-agent-acp sends it: two questions, each with its "Other".
        form = {"mode": "form", "sessionId": "s", "toolCallId": "q1", "message": "Please answer the following questions.",
                "requestedSchema": {"type": "object", "properties": {
                    "question_0": {"type": "string", "title": "Database", "description": "Which database?",
                                   "oneOf": [{"const": "Postgres", "title": "Postgres", "description": "Relational"}, {"const": "SQLite", "title": "SQLite"}]},
                    "question_0_custom": {"type": "string", "title": "Other"},
                    "question_1": {"type": "array", "title": "Extras", "description": "Which extras?",
                                   "items": {"anyOf": [{"const": "Auth", "title": "Auth"}, {"const": "Logs", "title": "Logs"}]}},
                    "question_1_custom": {"type": "string", "title": "Other"}}}}
        if scenario == "context":
            # Claude Code's /context through claude-agent-acp 0.114.0: the same report twice, as
            # two messages (the second with a trailing newline more).
            sayas("## Context Usage\n\n**Tokens:** 46.8k / 1m (5%)", "m1")
            sayas("## Context Usage\n\n**Tokens:** 46.8k / 1m (5%)\n\n", "m2")
        elif scenario == "twomessages":
            sayas("First", "a1"); sayas(" part", "a1"); sayas("Second", "a2")
        elif scenario == "echo":
            say("on %s: %s" % (sid, root))
        elif scenario == "forks":
            say(",".join(forks))
        elif scenario == "ask":
            say("forms:%s " % state["forms"])
            answer = call("elicitation/create", form)
            say(json.dumps(answer.get("result"), sort_keys=True))
        elif scenario == "askwithdraw":
            # Asked, then taken back before anyone answers (Claude Code moved on).
            send({"jsonrpc": "2.0", "id": 777, "method": "elicitation/create", "params": form})
            time.sleep(0.3)
            send({"jsonrpc": "2.0", "method": "$/cancel_request", "params": {"requestId": 777}})
            say("moved on")
        elif scenario == "images":
            # What came: each block's type (an image's with its type and size), in order.
            say(",".join(b["type"] + (":" + b["mimeType"] + ":" + str(len(b["data"])) if b["type"] == "image" else "") for b in p["prompt"]))
        elif scenario == "subagent":
            # Claude Code's Agent tool (claude-agent-acp 0.114.0): the subagent runs beside the
            # agent, its steps naming it as their parent, while the agent's reply streams.
            def cc(extra): return {"claudeCode": extra}
            up({"sessionUpdate": "tool_call", "toolCallId": "ag1", "title": "Task", "kind": "think", "status": "pending", "rawInput": {}, "_meta": cc({"toolName": "Agent"})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "ag1", "title": "Look around", "_meta": cc({"toolName": "Agent"}),
                "rawInput": {"description": "Look around", "prompt": "List the files.", "subagent_type": "general-purpose"}})
            # Launched in the background: said in one update, "completed" in the next.
            up({"sessionUpdate": "tool_call_update", "toolCallId": "ag1", "_meta": cc({"toolName": "Agent", "toolResponse": {"isAsync": True, "status": "async_launched"}})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "ag1", "status": "completed", "_meta": cc({"toolName": "Agent"}),
                "rawOutput": [{"type": "text", "text": "Async agent launched successfully."}]})
            sayas("The subagent is ", "m1")
            up({"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "ls", "kind": "execute", "status": "pending", "rawInput": {"command": "ls"}, "_meta": cc({"toolName": "Bash", "parentToolUseId": "ag1"})})
            sayas("looking around.", "m1")
            up({"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed", "rawOutput": "a.txt", "_meta": cc({"toolName": "Bash", "parentToolUseId": "ag1"})})
            up({"sessionUpdate": "tool_call", "toolCallId": "h1", "title": "SubagentHandback", "kind": "other", "status": "pending",
                "rawInput": {"message": "Found a.txt."}, "_meta": cc({"toolName": "SubagentHandback", "parentToolUseId": "ag1"})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "h1", "status": "completed", "_meta": cc({"toolName": "SubagentHandback", "parentToolUseId": "ag1"})})
        elif scenario == "subagent-launched":
            # Launched in the background, and the turn ends before it hands back.
            def cc(extra): return {"claudeCode": extra}
            up({"sessionUpdate": "tool_call", "toolCallId": "ag2", "title": "Task", "kind": "think", "status": "pending", "rawInput": {"description": "Wander"}, "_meta": cc({"toolName": "Agent"})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "ag2", "_meta": cc({"toolName": "Agent", "toolResponse": {"isAsync": True}})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "ag2", "status": "completed", "_meta": cc({"toolName": "Agent"}),
                "rawOutput": [{"type": "text", "text": "Async agent launched successfully."}]})
            say("Started it.")
        elif scenario == "compact":
            # /compact, as claude-agent-acp 0.114.0 reports it: a tool call, "completed", then
            # the counts in an update of their own.
            def cc(extra): return {"claudeCode": extra}
            up({"sessionUpdate": "tool_call", "toolCallId": "k1", "title": "Compact conversation", "kind": "think", "status": "in_progress", "_meta": cc({"toolName": "compact"})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "k1", "status": "completed", "_meta": cc({"toolName": "compact"})})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "k1", "_meta": cc({"toolName": "compact"}),
                "rawOutput": {"trigger": "manual", "preTokens": 33075, "postTokens": 14026, "durationMs": 10010}})
        elif scenario == "late-remote-control":
            # Claude Code opens the session and takes the first message at once: Remote Control's
            # notice, sent as the session opens, can land in the turn, before the reply.
            say("\n\n> **Remote Control connected:** Continue this session from claude.ai/code\n> Run /remote-control off to disconnect.")
            sayas("The reply.", "msg_1")
        elif scenario == "system-prompt":
            # What Side added to the agent's instructions.
            say(json.dumps(state.get("systemPrompt")))
        elif scenario == "read":
            say("R1:" + res(call("fs/read_text_file", {"sessionId": "s", "path": f("a.txt")}), "content"))
            say("R2:" + res(call("fs/read_text_file", {"sessionId": "s", "path": f("b.txt"), "line": 1, "limit": 1}), "content"))
            say("R3:" + res(call("fs/read_text_file", {"sessionId": "s", "path": "/etc/hosts"}), "content"))
            say("R4:" + res(call("fs/read_text_file", {"sessionId": "s", "path": f(".git/side/x")}), "content"))
        elif scenario == "granted":
            up({"sessionUpdate": "tool_call", "toolCallId": "e1", "title": "Edit a.txt", "kind": "edit", "status": "pending",
                "locations": [{"path": f("a.txt")}], "content": [{"type": "diff", "path": f("a.txt"), "oldText": "alpha\n", "newText": "alpha, agent\n"}]})
            call("session/request_permission", {"sessionId": "s", "toolCall": {"toolCallId": "e1"},
                 "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}]})
            w = call("fs/write_text_file", {"sessionId": "s", "path": f("a.txt"), "content": "alpha, agent\n"})
            say("W:" + ("ERR " + w["error"]["message"] if "error" in w else "ok"))
            up({"sessionUpdate": "tool_call_update", "toolCallId": "e1", "status": "completed"})
            # A direct write, bypassing Side — still checkpointed.
            open(f("e.txt"), "w").write("echo\n")
            up({"sessionUpdate": "tool_call", "toolCallId": "e2", "title": "Write e.txt", "kind": "edit", "status": "completed", "locations": [{"path": f("e.txt")}]})
        elif scenario == "unannounced":
            call("fs/read_text_file", {"sessionId": "s", "path": f("b.txt")})
            w = call("fs/write_text_file", {"sessionId": "s", "path": f("b.txt"), "content": "bravo, agent\n"})
            say("W:" + ("ERR " + w["error"]["message"] if "error" in w else "ok"))
        elif scenario == "stale":
            call("fs/read_text_file", {"sessionId": "s", "path": f("c.txt")})
            open(f("c.txt"), "w").write("charlie, elsewhere\n")
            w = call("fs/write_text_file", {"sessionId": "s", "path": f("c.txt"), "content": "charlie, agent\n"})
            say("W:" + ("ERR " + w["error"]["message"] if "error" in w else "ok"))
            n = call("fs/write_text_file", {"sessionId": "s", "path": f("d.txt"), "content": "never read\n"})
            say("N:" + ("ERR " + n["error"]["message"] if "error" in n else "ok"))
        elif scenario == "silent":
            continue  # never answers the prompt
        elif scenario == "term":
            t = call("terminal/create", {"sessionId": "s", "command": "/bin/echo", "args": ["hello-acp"], "cwd": root})
            tid = t["result"]["terminalId"]
            e = call("terminal/wait_for_exit", {"sessionId": "s", "terminalId": tid})
            say("T:exit=" + str(e["result"]["exitCode"]))
            o = call("terminal/output", {"sessionId": "s", "terminalId": tid})
            say("T:out=" + o["result"]["output"])
            call("terminal/release", {"sessionId": "s", "terminalId": tid})
            t2 = call("terminal/create", {"sessionId": "s", "command": "/bin/echo", "args": ["x"], "cwd": "/"})
            say("T2:" + ("ERR " + t2["error"]["message"] if "error" in t2 else "ok"))
        elif scenario == "recommands":
            # A skill added mid-session: the agent sends its whole list again.
            up({"sessionUpdate": "available_commands_update", "availableCommands": [
                {"name": "compact", "description": "Clear history but keep a summary"},
                {"name": "deploy", "description": "Ship it", "input": {"hint": "environment"}}]})
            say("ok")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
"""#
}
