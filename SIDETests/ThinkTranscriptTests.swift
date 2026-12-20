import XCTest
@testable import SideAgents
@testable import Side

/// A window showing the Agent stage at a real window's size. Given a view controller, a window
/// takes its view's size, and the stage's was a 147 pt transcript: tests that checked layout
/// there said nothing about the code (2026-12-05).
extension XCTestCase {
    @MainActor static func stageWindow(showing think: ThinkWorkspaceViewController, size: NSSize = NSSize(width: 900, height: 700)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = think
        window.setContentSize(size)
        window.layoutIfNeeded()
        return window
    }
}

@MainActor
final class ThinkTranscriptTests: XCTestCase {
    private var root: URL!
    private var context: ProjectContext!
    private var agent: ACPAgent!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("thinktranscript-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "T"]] { _ = GitPaths.runGit(args, cwd: root.path) }
        try "hi\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = GitPaths.runGit(["add", "."], cwd: root.path); _ = GitPaths.runGit(["commit", "-q", "-m", "base"], cwd: root.path)
        context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("chatty-\(UUID().uuidString).py")
        try #"""
import json, sys
def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
def up(u): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c", "update": u}})
answer = ("Here's what I found. The **store** keeps a cache keyed by path, and `refresh()` walks it.\n\n"
          "```swift\nfunc refresh() {\n    for (path, entry) in cache where entry.isStale {\n        cache[path] = load(path)\n    }\n}\n```\n\n"
          "- First, the cache is filled on open.\n- Then each save marks an entry stale.\n- Finally refresh reloads it.\n\n") * 2
source = "".join("let value%d = compute(%d)\n" % (i, i) for i in range(40))
turn = 0
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method")
    if meth == "initialize": send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1, "_meta": {"steering": {"supported": True}}}})
    elif meth == "session/new": send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "c"}})
    elif meth == "session/prompt" and "WAIT" in "".join(b.get("text", "") for b in m["params"].get("prompt", [])):
        # A turn that runs until it's steered (it answers, then ends) or cancelled.
        waiting = m["id"]
        up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "working"}})
    elif meth == "session/prompt" and "CMD" in "".join(b.get("text", "") for b in m["params"].get("prompt", [])):
        # A read, then a command left running until something is steered in.
        waiting = m["id"]; command_running = True
        up({"sessionUpdate": "tool_call", "toolCallId": "r", "title": "Read a.txt", "kind": "read", "status": "completed", "locations": [{"path": "a.txt"}]})
        up({"sessionUpdate": "tool_call", "toolCallId": "x", "title": "make test", "kind": "execute", "status": "in_progress", "rawInput": {"command": "make test"}})
    elif meth == "session/prompt" and "LONE" in "".join(b.get("text", "") for b in m["params"].get("prompt", [])):
        # A command with nothing foldable beside it: no read before it, an answer after.
        up({"sessionUpdate": "tool_call", "toolCallId": "l", "title": "make test", "kind": "execute", "status": "in_progress", "rawInput": {"command": "make test"}})
        up({"sessionUpdate": "tool_call_update", "toolCallId": "l", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "ok"}}]})
        up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "done"}})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
    elif meth == "_session/steering":
        said = "".join(b.get("text", "") for b in m["params"].get("prompt", []))
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"outcome": "injected"}})
        if globals().get("command_running"):
            command_running = False
            up({"sessionUpdate": "tool_call_update", "toolCallId": "x", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "ok"}}]})
        up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "heard " + said}})
        send({"jsonrpc": "2.0", "id": waiting, "result": {"stopReason": "end_turn"}})
    elif meth == "session/cancel":
        send({"jsonrpc": "2.0", "id": waiting, "result": {"stopReason": "cancelled"}})
    elif meth == "session/prompt" and "QUICK" in "".join(b.get("text", "") for b in m["params"].get("prompt", [])):
        up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "quick: " + "".join(b.get("text", "") for b in m["params"]["prompt"])}})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
    elif meth == "session/prompt" and "PERMIT" in "".join(b.get("text", "") for b in m["params"].get("prompt", [])):
        # Asks before an edit, and says what it was told.
        asking = m["id"]
        up({"sessionUpdate": "tool_call", "toolCallId": "p", "title": "Edit a.txt", "kind": "edit", "status": "pending"})
        send({"jsonrpc": "2.0", "id": 77, "method": "session/request_permission", "params": {"sessionId": "c", "toolCall": {"toolCallId": "p", "title": "Edit a.txt"}, "options": [{"optionId": "always", "name": "Always Allow", "kind": "allow_always"}, {"optionId": "yes", "name": "Allow", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
    elif meth is None and m.get("id") == 77:
        up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "told " + m.get("result", {}).get("outcome", {}).get("optionId", "-")}})
        send({"jsonrpc": "2.0", "id": asking, "result": {"stopReason": "end_turn"}})
    elif meth == "session/prompt":
        turn += 1
        for i in range(0, 1600, 16): up({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": ("Considering the store and its cache. " * 50)[i:i+16]}})
        for k in range(4):
            tid = "t%d-%d" % (turn, k)
            up({"sessionUpdate": "tool_call", "toolCallId": tid, "title": "Read Sources/File%d.swift" % k, "kind": "read", "status": "in_progress", "locations": [{"path": "Sources/File%d.swift" % k}]})
            up({"sessionUpdate": "tool_call_update", "toolCallId": tid, "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": source}}]})
        for i in range(0, len(answer), 12): up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": answer[i:i+12]}})
        up({"sessionUpdate": "tool_call", "toolCallId": "e%d" % turn, "title": "Edit Store.swift", "kind": "edit", "status": "completed", "content": [{"type": "diff", "path": "Store.swift", "oldText": source[:4000], "newText": source[:4000].replace("compute", "calculate")}]})
        up({"sessionUpdate": "usage_update", "used": 20000 * turn, "size": 200000})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn", "usage": {"inputTokens": 1000, "outputTokens": 400}}})
"""#.write(to: script, atomically: true, encoding: .utf8)
        agent = ACPAgent.addCustom(name: "Brief", command: "brief", arguments: [script.path], apiKeyVariable: nil)
        ACPAgent.defaults.set("/usr/bin/python3", forKey: "SideACPAgentPath.\(agent.id)")
    }

    override func tearDown() async throws {
        guard let context else { return }
        for track in context.trackStore.tracks { context.runnerManager.discardRunner(forTrackKey: track.branchName) }
        ProjectContextRegistry.shared.release(projectRoot: root)
        if let agent { ACPAgent.removeCustom(id: agent.id); ACPAgent.defaults.removeObject(forKey: "SideACPAgentPath.\(agent.id)") }
        try? FileManager.default.removeItem(at: root)
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) } }
    }

    private func makeTrack() throws -> Track {
        final class Box: @unchecked Sendable { var id: UUID? }
        let box = Box()
        let created = expectation(description: "track")
        context.trackStore.createTrack(intent: "Long conversation") { result in
            if case .success(let (track, _)) = result { box.id = track.id }
            created.fulfill()
        }
        wait(for: [created], timeout: 30)
        return try XCTUnwrap(context.trackStore.tracks.first { $0.id == box.id })
    }


    /// SIDE_RFC_HERON_RETIREMENT.md, step 3: a track on Heron with nothing of Heron's to read
    /// moves to the default agent when Agent opens it; one with a Heron conversation keeps it, to
    /// read, with "Continue on <agent>" where Send was, and carrying on moves it.
    func testAnAgentsCommandIsOneLineUntilOpened() {
        // A card per command, with a title, the whole command wrapped over three lines and a
        // status line, took the conversation's room even folded (the owner, 2026-12-02): it is
        // one line, the command without its `cd` into the worktree, and opens to all of it.
        let long = "cd \"/Users/me/Library/Application Support/Side/Worktrees/acorn-18428e86/tags-api\" && git log --stat --format='--- %h %an' -n 5 && echo ==== && git ls-files && cat package.json && ls docs adr 2>/dev/null; ls"
        let output = (1...65).map(String.init).joined(separator: "\n")
        let card = CommandProposalView(agentCommand: AgentCommandPresentation(command: long, output: output, state: .finished(exitCode: 0)))
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        host.addSubview(card)
        NSLayoutConstraint.activate([card.leadingAnchor.constraint(equalTo: host.leadingAnchor), card.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                                     card.topAnchor.constraint(equalTo: host.topAnchor)])
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(card.frame.height, 36, "one line")
        XCTAssertTrue(card.commandLineForTesting.hasPrefix("git log --stat"), card.commandLineForTesting)
        XCTAssertEqual(card.agentStatusForTesting, "Ran")
        XCTAssertEqual(card.outputToggleForTesting, "Show Output (65 lines)")
        card.toggleOutputForTesting()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(card.commandLineForTesting, long, "open, the whole command")
        XCTAssertGreaterThan(card.frame.height, 150)
        XCTAssertEqual(card.outputToggleForTesting, "Hide Output")
    }

    /// Step 4: with a prompt waiting, Return answers it with its allow option and Escape with
    /// its reject option; with none, the keys are left alone.
    func testReturnAllowsAndEscapeRejectsAWaitingPrompt() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let track = try makeTrack()
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        let told = { harness.entries.compactMap { entry -> String? in if case .assistantText(let t) = entry.kind { return t }; return nil }.last }

        XCTAssertFalse(think.permissionKeysActiveForTesting, "nothing waiting: Return and Escape are the composer's")
        harness.send("PERMIT once")
        waitUntil(30) { harness.phase == .awaitingApproval }
        XCTAssertEqual(harness.phase, .awaitingApproval)
        XCTAssertTrue(think.permissionKeysActiveForTesting)
        XCTAssertTrue(think.permissionKeyForTesting("return"))
        waitUntil(30) { harness.phase == .finishedTurn }
        XCTAssertEqual(told(), "told yes", "Return: allow once, not always")
        XCTAssertFalse(think.permissionKeysActiveForTesting, "answered: the keys are let go")
        XCTAssertFalse(think.permissionKeyForTesting("return"), "nothing waiting: not used up")

        harness.send("PERMIT again")
        waitUntil(30) { harness.phase == .awaitingApproval }
        XCTAssertTrue(think.permissionKeyForTesting("escape"))
        waitUntil(30) { harness.phase == .finishedTurn }
        XCTAssertEqual(told(), "told no")
    }

    /// Step 5: ⌘Return puts a message into the running turn, which answers it under it; Return
    /// queues; a Stop pauses the queue, and Resume sends it.
    func testSteeringQueueingAndAStoppedQueue() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let track = try makeTrack()
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        let said = { harness.entries.compactMap { entry -> String? in
            switch entry.kind {
            case .userText(let t): return "you: " + t
            case .assistantText(let t): return t
            default: return nil
            }
        } }

        harness.send("WAIT one")
        waitUntil(30) { said().last == "working" }
        think.steerForTesting("also this QUICK")
        waitUntil(30) { harness.phase == .finishedTurn }
        XCTAssertEqual(said(), ["you: WAIT one", "working", "you: also this QUICK", "heard also this QUICK"], "steered into the turn, answered under it")

        harness.send("WAIT two")
        waitUntil(30) { said().last == "working" }
        think.sendAsTyped("first QUICK")
        think.sendAsTyped("second QUICK")
        XCTAssertEqual(think.queueForTesting, "\nfirst QUICK\nsecond QUICK")
        think.reloadForTrackSwitch(trackKey: track.branchName)
        XCTAssertEqual(think.queueForTesting, "\nfirst QUICK\nsecond QUICK", "reattached to the same conversation: the queue stays")
        harness.stop()
        waitUntil(30) { harness.phase == .idle }
        waitUntil(0.5) { false }
        XCTAssertEqual(think.queueForTesting, "paused\nfirst QUICK\nsecond QUICK", "a Stop sends nothing")
        think.resumeQueueForTesting()
        waitUntil(30) { said().last == "quick: second QUICK" }
        XCTAssertEqual(said().suffix(4), ["you: first QUICK", "quick: first QUICK", "you: second QUICK", "quick: second QUICK"], "resumed: one a turn, in order")
        XCTAssertEqual(think.queueForTesting, "")
    }

    /// Step 6: a sent message is held near the top with room below for the reply; a long reply
    /// is followed to its end; scrolling up stops that, new content leaves the view where it is,
    /// and Jump to latest goes back.
    func testASentMessageIsPinnedAndScrollingUpStopsFollowing() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let track = try makeTrack()
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        let state = { think.scrollStateForTesting }

        think.sendAsTyped("Short one QUICK")
        waitUntil(30) { harness.phase == .finishedTurn }
        waitUntil(1) { false }
        XCTAssertTrue(state().hasPrefix("following true pill false"), state())
        XCTAssertTrue(state().hasSuffix("pinnedAt 8"), "the message sits at the top of the view, room under it: \(state())")
        XCTAssertFalse(state().contains("room 0 "), state())

        think.sendAsTyped("Explain the store")
        waitUntil(30) { harness.phase == .finishedTurn }
        // Its end comes into view as the reply settles: waited for, not timed (it failed under
        // the full suite's load).
        waitUntil(10) { state().contains("room 0 fromBottom 0") }
        XCTAssertTrue(state().contains("room 0 fromBottom 0"), "a reply longer than the view: followed to its end: \(state())")

        think.scrollTranscriptUpForTesting(300)
        XCTAssertTrue(state().hasPrefix("following false pill true"), state())
        let origin = think.scrollOriginForTesting
        think.contentArrivedForTesting()
        waitUntil(0.3) { false }
        XCTAssertEqual(think.scrollOriginForTesting, origin, "not following: new content leaves the view where it is")
        think.jumpToLatestForTesting()
        waitUntil(1) { false }
        XCTAssertTrue(state().hasPrefix("following true pill false"), state())
        XCTAssertTrue(state().contains("fromBottom 0"), state())
    }

    /// A command shows on its own while it runs; once the turn is over it's folded into the
    /// "Worked for…" group with the work around it.
    func testACommandShowsWhileItRunsAndFoldsWhenTheTurnEnds() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let track = try makeTrack()
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)

        harness.send("CMD please")
        waitUntil(30) { think.blocksForTesting.contains("command running") }
        XCTAssertEqual(think.blocksForTesting, ["user", "group 1", "command running"], "running: on its own, after the group")
        think.steerForTesting("go on")
        waitUntil(30) { harness.phase == .finishedTurn }
        waitUntil(0.5) { false }
        XCTAssertEqual(think.blocksForTesting, ["user", "group 2", "user", "text"], "the turn over: the command is in the group")
        think.reloadForTrackSwitch(trackKey: track.branchName)
        XCTAssertEqual(think.blocksForTesting, ["user", "group 2", "user", "text"], "opened again: the same")

        // 2026-12-20: a command alone, with nothing foldable beside it, crashed Side as the turn
        // ended (a run of one block removed the range after itself, which is backwards).
        harness.send("LONE please")
        waitUntil(30) { think.blocksForTesting.count == 7 }
        waitUntil(0.5) { false }
        XCTAssertEqual(think.blocksForTesting.suffix(3), ["user", "group 1", "text"], "alone: folded into a group of its own")
    }

    /// A card capped narrower than the column (an edit's diff, 620 wide) ends short of the
    /// column's edge; pinned to both, its cap was the column's, and the conversation narrowed to
    /// it (the owner, 2026-12-06).
    func testANarrowCardDoesNotNarrowTheConversation() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let track = try makeTrack()
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think, size: NSSize(width: 1100, height: 700))
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        harness.send("Tidy the store")
        waitUntil(30) { harness.phase == .finishedTurn }
        waitUntil(0.5) { false }
        XCTAssertTrue(think.view.allDescendants(of: AgentEditCard.self).count == 1, "an edit card is in the transcript")
        // Of the window's width less a scroll bar's, when one shows (a mouse connected).
        XCTAssertTrue(think.columnWidthForTesting.hasPrefix("column \(Int(ThinkWorkspaceViewController.columnWidth)) of "), think.columnWidthForTesting)
    }

    /// Switching to a track shows that track's conversation's title, not the one left (an empty
    /// track's "New conversation" stayed over a conversation with messages, 2026-12-06).
    func testSwitchingTracksShowsTheTracksOwnTitle() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let talked = try makeTrack()
        let empty = try makeTrack()
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: talked.branchName)
        let harness = context.runnerManager.runner(forTrackKey: talked.branchName)
        harness.send("QUICK the pill's width")
        waitUntil(30) { harness.phase == .finishedTurn }
        XCTAssertEqual(think.conversationTitleForTesting, "QUICK the pill's width")
        think.reloadForTrackSwitch(trackKey: empty.branchName)
        XCTAssertEqual(think.conversationTitleForTesting, "New conversation")
        think.reloadForTrackSwitch(trackKey: talked.branchName)
        XCTAssertEqual(think.conversationTitleForTesting, "QUICK the pill's width", "back on the track with messages: its own title")
    }

    func testHeronIsRetiredReadOnlyAndCarriedOnByTheDefaultAgent() throws {
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let empty = try makeTrack()
        context.trackStore.setHarness(nil, forTrackKey: empty.branchName)
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: empty.branchName)
        XCTAssertEqual(context.trackStore.harness(forTrackKey: empty.branchName)?.id, agent.id, "nothing to read: on the default agent")
        XCTAssertFalse(think.isRetiredHeron)
        XCTAssertNil(think.sendReplacementForTesting)

        let kept = try makeTrack()
        context.trackStore.setHarness(nil, forTrackKey: kept.branchName)
        context.sessionStore.appendTurn(AgentTurn(role: .user, content: [.text("What did Heron say?")]), trackKey: kept.branchName, providerId: "p", modelId: "m")
        think.reloadForTrackSwitch(trackKey: kept.branchName)
        XCTAssertNil(context.trackStore.harness(forTrackKey: kept.branchName), "a Heron conversation stays where it is")
        XCTAssertTrue(think.isRetiredHeron)
        XCTAssertEqual(think.sendReplacementForTesting, "Continue on \(agent.displayName)")
        XCTAssertTrue(context.trackStore.hasHeronHistory(kept.branchName))
    }

    /// SIDE_RFC_AGENTS_ANYWHERE.md, phase 1 (the owner, 2026-12-01: Agent wouldn't start in a
    /// folder that isn't a repository). Agent belongs to the project: in a plain folder, with no
    /// track and no git, it has a conversation on the folder's own agent, and Side writes nothing
    /// into the folder (its records live in Application Support; `.git/side` made a `.git`).
    func testAgentWorksInAPlainFolderAndWritesNothingIntoIt() throws {
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("plainagent-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try "notes\n".write(to: plain.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let folder = ProjectContextRegistry.shared.acquire(projectRoot: plain)
        defer {
            folder.runnerManager.discardRunner(forTrackKey: "")
            ProjectContextRegistry.shared.release(projectRoot: plain)
            try? FileManager.default.removeItem(at: folder.stateDirectory)
            try? FileManager.default.removeItem(at: plain)
        }
        XCTAssertFalse(folder.stateDirectory.path.hasPrefix(plain.path), "Side's records live outside the folder")
        DefaultAgent.chosenId = agent.id
        defer { DefaultAgent.chosenId = nil }
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        think.configure(runnerManager: folder.runnerManager, trackStore: folder.trackStore, projectPath: plain.path, trackKey: nil)
        XCTAssertTrue(think.isAttachedToRunner, "a conversation, with no track and no git")
        XCTAssertEqual(think.attachedHarnessName, agent.displayName)
        let harness = folder.runnerManager.runner(forTrackKey: "")
        harness.send("What's in this folder?")
        waitUntil(30) { harness.phase == .finishedTurn }
        XCTAssertEqual(harness.phase, .finishedTurn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.appendingPathComponent(".git").path), "nothing written into the folder")
        // A checkpoint is a git commit: a folder without git gets none, and no error about it
        // (the owner, 2026-12-01: "Couldn't create a checkpoint: git status failed").
        waitUntil(1.5) { false }
        let failures = harness.entries.compactMap { entry -> String? in if case .failure(let text) = entry.kind { return text }; return nil }
        XCTAssertFalse(failures.contains { $0.contains("checkpoint") }, failures.joined(separator: " | "))
    }

    /// Records an older Side left in a plain folder (`.git/side`, the only thing in that `.git`)
    /// move out to Application Support, and the stray `.git` goes.
    func testAnOlderSidesRecordsMoveOutOfAPlainFolder() throws {
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("plainlegacy-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        let legacy = plain.appendingPathComponent(".git/side/think", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try "{}".write(to: legacy.appendingPathComponent("kept.json"), atomically: true, encoding: .utf8)
        let state = ProjectContext.plainFolderStateDirectory(for: plain)
        defer { try? FileManager.default.removeItem(at: state); try? FileManager.default.removeItem(at: plain) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.appendingPathComponent("think/kept.json").path), "moved, not lost")
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.appendingPathComponent(".git").path), "the stray .git is gone")
    }

    /// The base (the project's own folder, key "") keeps its own mode and agent settings, as a
    /// track does: before, choosing them there did nothing.
    func testTheBaseKeepsItsOwnModeAndAgentOptions() {
        let store = context.trackStore
        store.setMode(AgentMode(scope: .default, autonomy: .guarded), forTrackKey: "")
        XCTAssertEqual(store.mode(forTrackKey: "").autonomy, .guarded)
        store.setHarnessOption("model", value: "fast", forTrackKey: "")
        XCTAssertEqual(store.harnessOptions(forTrackKey: "")["model"], "fast")
        store.setMode(.default, forTrackKey: "")
        XCTAssertEqual(store.mode(forTrackKey: ""), .default)
    }

    /// Antigravity's CLI (`agy`, which replaced Gemini CLI for individual accounts) is an agent
    /// Side knows: named in tabs and the activity list, and in Agent through `agy acp`.
    func testAntigravityIsAKnownAgent() throws {
        XCTAssertEqual(ProgramMarks.displayName("/Users/me/.local/bin/agy"), "Antigravity")
        let agy = try XCTUnwrap(ACPAgent.agent(id: "antigravity"))
        XCTAssertEqual(agy.binary, "agy")
        XCTAssertEqual(agy.arguments, ["acp"])
        XCTAssertEqual(agy.displayName, "Antigravity")
    }

    /// Every agent Side knows shows its maker's mark in its Terminal tab and in the agent picker
    /// (the owner, 2026-12-07: OpenCode's tab had none), and a custom one has none to show.
    func testEveryKnownAgentHasItsMark() {
        for program in ["claude", "codex", "gemini", "opencode", "agy", "pi"] {
            XCTAssertTrue(ProgramMarks.hasMark("/usr/local/bin/\(program)"), program)
        }
        for agent in ACPAgent.builtIn {
            XCTAssertNotNil(ProgramMarks.mark(forAgent: agent.id), agent.id)
        }
        XCTAssertNil(ProgramMarks.mark(forAgent: "custom-123"))
        XCTAssertFalse(ProgramMarks.hasMark("vim"))
    }

    /// SIDE_RFC_AGENT_MARGINS.md: the margin takes only the room beside the column. The column
    /// is centred in the whole stage whether the margin shows or not; the branch panel it
    /// replaces pushed the column 244 pt aside (the owner, 2026-12-08).
    func testTheMarginNeverMovesTheColumn() throws {
        let track = try makeTrack()
        context.trackStore.setHarness(agent.id, forTrackKey: track.branchName)
        let think = ThinkWorkspaceViewController()
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let window = Self.stageWindow(showing: think, size: NSSize(width: 1600, height: 900))
        window.orderFront(nil)
        defer { window.close() }
        func state(_ key: String) -> String? {
            think.marginStateForTesting.split(separator: "\n").first { $0.hasPrefix(key + " ") }.map { String($0.dropFirst(key.count + 1)) }
        }
        XCTAssertEqual(state("shown"), "true", "1,600 pt has room beside the column")
        XCTAssertEqual(state("column-x"), "\(Int((1600 - ThinkWorkspaceViewController.columnWidth) / 2))", "centred in the whole stage")

        window.setContentSize(NSSize(width: 1100, height: 800))
        window.layoutIfNeeded()
        XCTAssertEqual(state("shown"), "false", "1,100 pt hasn't")
        XCTAssertEqual(state("column-x"), "\(Int((1100 - ThinkWorkspaceViewController.columnWidth) / 2))")
    }

    /// What the margin shows, and that the same content again redraws nothing: a streaming reply
    /// refreshes it many times a second.
    func testTheNowMarginShowsWhatRunsAndRedrawsOnlyOnChange() {
        let now = AgentNowView()
        XCTAssertTrue(now.content.isEmpty)
        var content = AgentNowView.Content()
        content.status = .working(since: Date(), step: "npm test")
        content.plan = [.init(content: "Add the limiter", status: .completed), .init(content: "Run the tests", status: .inProgress)]
        content.subagents = [.init(title: "Find the callers", type: "Explore")]
        content.context = .init(used: 88_000, window: 200_000, status: .comfortable)
        now.show(content)
        XCTAssertEqual(now.stateForTesting, """
            status working npm test
            plan completed Add the limiter
            plan in_progress Run the tests
            subagent Find the callers
            context 88000 200000
            """)
        let rebuilds = now.rebuildsForTesting
        now.show(content)
        XCTAssertEqual(now.rebuildsForTesting, rebuilds, "the same content: nothing redrawn")
        // VoiceOver says what each row is: a row with no role read as "unknown" (2026-12-09).
        func unroled(_ view: NSView) -> [String] {
            let own = view.isAccessibilityElement() && (view.accessibilityRole() ?? .unknown) == .unknown ? [view.accessibilityLabel() ?? "?"] : []
            return own + view.subviews.flatMap(unroled)
        }
        XCTAssertEqual(unroled(now), [])
        XCTAssertEqual(AgentNowView.elapsed(since: Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 134)), "2m 14s")
    }

    /// The outline (SIDE_RFC_AGENT_MARGINS.md, step 2): a row per message, its turn's changes
    /// under it (the checkpoint lines that left the conversation), compactions between; a change
    /// opens its checkpoint; the same content again redraws nothing.
    func testTheOutlineListsEachMessageWithItsChanges() {
        let outline = AgentOutlineView()
        let checkpoint = UUID()
        var opened: UUID?
        outline.onOpenChange = { opened = $0 }
        let sent = Date()
        outline.show(.init(items: [
            .message(id: 0, text: "Add rate limiting", sentAt: sent, state: nil,
                     changes: [.init(checkpoint: checkpoint, intent: "Added the limiter", files: 2, added: 40, removed: 3)]),
            .compaction,
            .message(id: 7, text: "Why did the tests fail?", sentAt: sent, state: .failed, changes: []),
        ]))
        outline.current = 7
        XCTAssertEqual(outline.stateForTesting, """
            current 7
            message 0 - Add rate limiting [2 +40 -3]
            compaction
            message 7 failed Why did the tests fail?
            """)
        func unroled(_ view: NSView) -> [String] {
            let own = view.isAccessibilityElement() && (view.accessibilityRole() ?? .unknown) == .unknown ? [view.accessibilityLabel() ?? "?"] : []
            return own + view.subviews.flatMap(unroled)
        }
        XCTAssertEqual(unroled(outline), [], "every row says what it is")
        outline.clickChangeForTesting(message: 0)
        XCTAssertEqual(opened, checkpoint)
        let rebuilds = outline.rebuildsForTesting
        outline.show(outline.content)
        XCTAssertEqual(outline.rebuildsForTesting, rebuilds, "the same content: nothing redrawn")
        XCTAssertEqual(AgentOutlineView.time(Date(timeIntervalSince1970: 86_400 * 10), now: Date(timeIntervalSince1970: 86_400 * 13)).contains("Jan"), true, "another day: its date too")
    }

    /// The mic answers the click at once (the owner, 2026-12-15: dictation felt slow to start).
    /// macOS's bubble takes about 400 ms to appear, in TextEdit too, so the glyph lights in the
    /// accent and fades back as the bubble takes over. A flash, not a state: AppKit says nothing
    /// public when dictation ends, so a lit button could outlast it.
    func testTheMicAnswersTheClickAtOnce() {
        let think = ThinkWorkspaceViewController()
        let window = Self.stageWindow(showing: think)
        defer { window.close() }
        XCTAssertEqual(think.composerMicTintForTesting, .tertiaryLabelColor)
        think.composerMicClickForTesting()
        XCTAssertEqual(think.composerMicDictationsForTesting, 1, "the click still starts dictation")
        XCTAssertEqual(think.composerMicTintForTesting, DS.Color.accent, "lit at the click, before the bubble")
        let settled = expectation(description: "the flash fades back")
        DispatchQueue.main.asyncAfter(deadline: .now() + DS.Motion.acknowledgeHold + 0.1) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        XCTAssertEqual(think.composerMicTintForTesting, .tertiaryLabelColor, "back once the bubble has taken over")
    }

    /// Step 3: on a narrow window each margin folds to glyphs. The now margin: a status dot, the
    /// plan's progress, subagents, context (servers stay in the strip, with their buttons). The
    /// outline: messages and changes. Nothing to say, no glyphs.
    func testAFoldedMarginSaysItsGistInGlyphs() {
        var now = AgentNowView.Content()
        XCTAssertTrue(now.glyphs.isEmpty)
        now.status = .working(since: nil, step: nil)
        now.plan = [.init(content: "A", status: .completed), .init(content: "B", status: .pending)]
        now.context = .init(used: 180_000, window: 200_000, status: .critical)
        XCTAssertEqual(now.glyphs.map(\.spoken), ["Working", "Plan, 1 of 2 done", "Context 90% used"])
        XCTAssertEqual(now.glyphs.map(\.text), ["", "1/2", "90%"])

        let change = AgentOutlineView.Content.Change(checkpoint: UUID(), intent: "", files: 3, added: 1, removed: 1)
        let outline = AgentOutlineView.Content(items: [
            .message(id: 0, text: "a", sentAt: Date(), state: nil, changes: [change]),
            .message(id: 4, text: "b", sentAt: Date(), state: nil, changes: [change]),
        ])
        XCTAssertEqual(outline.glyphs.map(\.spoken), ["2 messages", "2 changes"])
        XCTAssertEqual(outline.glyphs.map(\.text), ["2", "6"])
        XCTAssertTrue(AgentOutlineView.Content().glyphs.isEmpty)
    }

    /// With room for the margins, the outline shows and the jump rail doesn't (it says less);
    /// without, the other way round. Neither moves the column.
    func testTheOutlineAndTheJumpRailTradePlaces() throws {
        let track = try makeTrack()
        context.trackStore.setHarness(agent.id, forTrackKey: track.branchName)
        let think = ThinkWorkspaceViewController()
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let window = Self.stageWindow(showing: think, size: NSSize(width: 1600, height: 900))
        window.orderFront(nil)
        defer { window.close() }
        func state(_ key: String) -> String? {
            think.marginStateForTesting.split(separator: "\n").first { $0.hasPrefix(key + " ") }.map { String($0.dropFirst(key.count + 1)) }
        }
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        harness.send("Where is the cache?")
        waitUntil(30) { harness.phase == .finishedTurn }
        harness.send("And the limiter?")
        waitUntil(30) { harness.phase == .finishedTurn && harness.entries.filter { if case .userText = $0.kind { return true } else { return false } }.count == 2 }
        waitUntil(2) { state("outline-visible") == "true" }
        let wide = think.marginStateForTesting
        XCTAssertEqual(state("outline-visible"), "true", wide)
        XCTAssertEqual(state("rail-shown"), "false", wide)
        XCTAssertTrue(wide.contains("outline message 0 - Where is the cache?"), wide)
        XCTAssertTrue(wide.contains("- And the limiter?"), wide)
        XCTAssertEqual(state("column-x"), "\(Int((1600 - ThinkWorkspaceViewController.columnWidth) / 2))")

        window.setContentSize(NSSize(width: 1100, height: 800))
        window.layoutIfNeeded()
        waitUntil(2) { state("rail-shown") == "true" }
        XCTAssertEqual(state("outline-visible"), "false")
        XCTAssertEqual(state("rail-shown"), "true")
    }

    /// The status's step is the latest step of this turn still running; a background command
    /// isn't a step, and an earlier turn's never is.
    func testTheCurrentStepIsThisTurnsRunningStep() {
        typealias Entry = RunTranscriptEntry
        var background = AgentCommandPresentation(command: "npm run dev")
        background.runsInBackground = true
        let entries: [Entry] = [
            Entry(kind: .agentCommand(AgentCommandPresentation(command: "old turn"))),
            Entry(kind: .userText("Add rate limiting")),
            Entry(kind: .agentCommand(AgentCommandPresentation(command: "npm test"))),
            Entry(kind: .agentCommand(background)),
        ]
        XCTAssertEqual(ThinkWorkspaceViewController.currentStep(entries), "npm test")
        XCTAssertNil(ThinkWorkspaceViewController.currentStep(Array(entries.prefix(2))), "nothing of this turn runs")
    }

    /// 2026-09-30 audit, UX-7: a reply finishing, on screen, said nothing to VoiceOver (focus
    /// is in the composer). It says so, with how the reply begins.
    func testAFinishedReplyIsAnnounced() throws {
        let track = try makeTrack()
        context.trackStore.setHarness(agent.id, forTrackKey: track.branchName)
        let think = ThinkWorkspaceViewController()
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let window = Self.stageWindow(showing: think)
        window.orderFront(nil)
        defer { window.close() }
        Spoken.isEnabled = { true }
        Spoken.lastAnnouncement = nil
        defer { Spoken.isEnabled = { NSWorkspace.shared.isVoiceOverEnabled } }
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        harness.send("Where is the cache?")
        waitUntil(30) { harness.phase == .finishedTurn }
        waitUntil(0.3) { false }
        XCTAssertTrue(Spoken.lastAnnouncement?.hasPrefix("Reply finished: Here's what I found.") == true, Spoken.lastAnnouncement ?? "nothing said")
    }

    /// The owner, 2026-12-02: swipe a message to reply, as in iMessage. A two-finger swipe on a
    /// reply toward the middle quotes it in the next message; a short or vertical one doesn't.
    func testSwipingAReplyQuotesItInTheNextMessage() throws {
        let track = try makeTrack()
        context.trackStore.setHarness(agent.id, forTrackKey: track.branchName)
        let think = ThinkWorkspaceViewController()
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let window = Self.stageWindow(showing: think)
        window.orderFront(nil)
        defer { window.close() }
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        harness.send("Where is the cache?")
        waitUntil(30) { harness.phase == .finishedTurn }
        waitUntil(0.3) { false }

        think.swipeLatestReplyForTesting(Self.swipe(fingersRight: 24, down: 0))
        XCTAssertNil(think.replyChipForTesting, "a short swipe springs back")
        think.swipeLatestReplyForTesting(Self.swipe(fingersRight: 12, down: 160))
        XCTAssertNil(think.replyChipForTesting, "a scroll is a scroll")
        think.swipeLatestReplyForTesting(Self.swipe(fingersRight: -120, down: 0))
        XCTAssertNil(think.replyChipForTesting, "a received message only goes toward the middle")
        think.swipeLatestReplyForTesting(Self.swipe(fingersRight: 120, down: 0))
        XCTAssertEqual(think.replyChipForTesting?.hasPrefix("Replying to \u{201C}Here's what I found."), true, think.replyChipForTesting ?? "no chip")
        think.escapeForTesting()
        XCTAssertNil(think.replyChipForTesting, "Escape cancels")

        think.swipeLatestReplyForTesting(Self.swipe(fingersRight: 120, down: 0))
        think.sendAsTyped("Why a cache?")
        waitUntil(30) { harness.phase == .finishedTurn && harness.entries.filter { if case .userText = $0.kind { return true } else { return false } }.count == 2 }
        XCTAssertNil(think.replyChipForTesting, "sending uses the quote up")
        let sent = harness.entries.compactMap { entry -> String? in if case .userText(let t) = entry.kind { return t }; return nil }.last ?? ""
        XCTAssertTrue(sent.hasPrefix("> Here's what I found. The **store**"), sent)
        XCTAssertTrue(sent.hasSuffix("\u{2026}\n\nWhy a cache?"), sent)
        XCTAssertFalse(sent.contains("```"), "no fence left open by the cut")
        XCTAssertLessThan(sent.count, 240)
    }

    /// A trackpad swipe: began, a run of changes, ended. `fingersRight` is where the fingers go,
    /// whichever way this Mac's scrolling is set.
    private static func swipe(fingersRight: CGFloat, down: CGFloat) -> [NSEvent] {
        func event(_ phase: Int64, dx: CGFloat, dy: CGFloat) -> NSEvent {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)!
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(dy))
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(dx))
            return NSEvent(cgEvent: cg)!
        }
        let steps = 8
        let sign: CGFloat = event(2, dx: 0, dy: 0).isDirectionInvertedFromDevice ? 1 : -1
        return [event(1, dx: 0, dy: 0)]
            + (0..<steps).map { _ in event(2, dx: sign * fingersRight / CGFloat(steps), dy: down / CGFloat(steps)) }
            + [event(4, dx: 0, dy: 0)]
    }

    /// A long conversation keeps views only near the viewport; scrolling back builds them again
    /// as they were (an expanded group stays expanded); a released block still reads to VoiceOver.
    func testOnlyBlocksNearTheViewportHoldViews() throws {
        let track = try makeTrack()
        context.trackStore.setHarness(agent.id, forTrackKey: track.branchName)
        let think = ThinkWorkspaceViewController()
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let window = Self.stageWindow(showing: think)
        window.orderFront(nil)
        defer { window.close() }
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        for turn in 1...25 {
            harness.send("Question \(turn)")
            waitUntil(30) { harness.phase == .finishedTurn }
        }
        waitUntil(0.5) { false }
        let stats = think.transcriptStats
        XCTAssertEqual(stats.blocks, 100, "a message, a group, an answer and an edit card a turn")
        XCTAssertLessThan(stats.realized, 30, "only blocks near the end hold views: \(stats)")

        // To the top: the first question is built again, from the conversation.
        let scroll = think.transcriptScrollView
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        waitUntil(0.5) { false }
        let texts = scroll.documentView?.allText() ?? ""
        XCTAssertTrue(texts.contains("Question 1"), "the first message is on screen again")
        XCTAssertLessThan(think.transcriptStats.realized, 30, "and the end has let go: \(think.transcriptStats)")

        // Open the first group, scroll away and back: it comes back open.
        let group = try XCTUnwrap(scroll.documentView?.firstDescendant(of: WorkGroupView.self))
        group.toggle()
        waitUntil(0.4) { false }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: (scroll.documentView?.frame.height ?? 0)))
        scroll.reflectScrolledClipView(scroll.contentView)
        waitUntil(0.4) { false }
        XCTAssertFalse(scroll.documentView?.allText().contains("Question 1") ?? true, "released while far away")
        XCTAssertTrue(scroll.documentView?.spokenPlaceholders().contains("You: Question 1") ?? false, "and still read by VoiceOver")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        waitUntil(0.4) { false }
        let rebuilt = try XCTUnwrap(scroll.documentView?.firstDescendant(of: WorkGroupView.self))
        XCTAssertTrue(rebuilt.isExpanded, "the group comes back open")
    }
}

/// An outside agent's commands, run in its own process, as command cards whose output arrives
/// as the agent reports it (SIDE_RFC_LIVE_COMMAND_OUTPUT.md). The fake agent behaves as
/// codex-acp and claude-agent-acp do: output on the tool call only when the client asks for it.
@MainActor
final class LiveCommandOutputTests: XCTestCase {
    private var root: URL!
    private var context: ProjectContext!
    private var agent: ACPAgent!
    private var gate: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("livecommand-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "T"]] { _ = GitPaths.runGit(args, cwd: root.path) }
        try "hi\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = GitPaths.runGit(["add", "."], cwd: root.path); _ = GitPaths.runGit(["commit", "-q", "-m", "base"], cwd: root.path)
        context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        // The agent holds its first command open until the test has looked at it mid-run.
        gate = root.appendingPathComponent(".gate")
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("commands-\(UUID().uuidString).py")
        try (#"""
import json, os, sys, time
GATE = sys.argv[1]
def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
def up(u): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c", "update": u}})
streams = False
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method")
    if meth == "initialize":
        streams = m["params"]["clientCapabilities"].get("_meta", {}).get("terminal_output_delta") is True
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1}})
    elif meth == "session/new": send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "c"}})
    elif meth == "session/prompt":
        # Codex's shape: an argument list, output streamed, then the exit.
        up({"sessionUpdate": "tool_call", "toolCallId": "x1", "title": "Run count", "kind": "execute", "status": "in_progress",
            "rawInput": {"command": ["bash", "-lc", "for i in 1 2 3; do echo $i; done"]}, "_meta": {"terminal_info": {"terminal_id": "x1"}}})
        if streams:
            up({"sessionUpdate": "tool_call_update", "toolCallId": "x1", "_meta": {"terminal_output_delta": {"terminal_id": "x1", "data": "1\n"}}})
            while not os.path.exists(GATE): time.sleep(0.02)
            for n in ("2\n", "3\n"): up({"sessionUpdate": "tool_call_update", "toolCallId": "x1", "_meta": {"terminal_output_delta": {"terminal_id": "x1", "data": n}}})
            up({"sessionUpdate": "tool_call_update", "toolCallId": "x1", "status": "completed", "_meta": {"terminal_exit": {"terminal_id": "x1", "exit_code": 0, "signal": None}}})
        else:
            up({"sessionUpdate": "tool_call_update", "toolCallId": "x1", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "1"}}]})
        # Claude Code's shape: a string command, its whole output and a failing exit at the end.
        up({"sessionUpdate": "tool_call", "toolCallId": "x2", "title": "`npm test`", "kind": "execute", "status": "pending", "rawInput": {"command": "npm test"}})
        up({"sessionUpdate": "tool_call_update", "toolCallId": "x2", "_meta": {"terminal_output_delta": {"terminal_id": "x2", "data": "\u001b[31m1 failing\u001b[0m\n"}}})
        up({"sessionUpdate": "tool_call_update", "toolCallId": "x2", "status": "failed", "_meta": {"terminal_exit": {"terminal_id": "x2", "exit_code": 1, "signal": None}}})
        up({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "One test fails."}})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
"""#).write(to: script, atomically: true, encoding: .utf8)
        agent = ACPAgent.addCustom(name: "Commands", command: "commands", arguments: [script.path, gate.path], apiKeyVariable: nil)
        ACPAgent.defaults.set("/usr/bin/python3", forKey: "SideACPAgentPath.\(agent.id)")
    }

    override func tearDown() async throws {
        guard let context else { return }
        for track in context.trackStore.tracks { context.runnerManager.discardRunner(forTrackKey: track.branchName) }
        ProjectContextRegistry.shared.release(projectRoot: root)
        if let agent { ACPAgent.removeCustom(id: agent.id); ACPAgent.defaults.removeObject(forKey: "SideACPAgentPath.\(agent.id)") }
        try? FileManager.default.removeItem(at: root)
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) } }
    }

    private func commands(_ runner: any Harness) -> [AgentCommandPresentation] {
        runner.entries.compactMap { if case .agentCommand(let c) = $0.kind { return c } else { return nil } }
    }

    func testACommandShowsItsOutputAsItRunsAndHowItEnded() throws {
        final class Box: @unchecked Sendable { var id: UUID? }
        let box = Box()
        let created = expectation(description: "track")
        context.trackStore.createTrack(intent: "Run the tests") { result in
            if case .success(let (track, _)) = result { box.id = track.id }
            created.fulfill()
        }
        wait(for: [created], timeout: 30)
        let track = try XCTUnwrap(context.trackStore.tracks.first { $0.id == box.id })
        context.trackStore.setHarness(agent.id, forTrackKey: track.branchName)
        let think = ThinkWorkspaceViewController()
        think.configure(runnerManager: context.runnerManager, trackStore: context.trackStore, projectPath: root.path, trackKey: track.branchName)
        let window = Self.stageWindow(showing: think)
        window.orderFront(nil)
        defer { window.close() }
        let harness = context.runnerManager.runner(forTrackKey: track.branchName)
        harness.send("Run the tests")

        // Mid-run: the first line is in, the command still running, and the card says so.
        waitUntil(30) { self.commands(harness).first?.output == "1\n" }
        let running = try XCTUnwrap(commands(harness).first)
        XCTAssertEqual(running.command, "for i in 1 2 3; do echo $i; done", "the shell wrapper is dropped")
        XCTAssertEqual(running.state, .running)
        waitUntil(0.3) { false }
        let live = try XCTUnwrap(think.view.firstDescendant(of: CommandProposalView.self))
        XCTAssertEqual(live.liveOutputForTesting, "1")
        XCTAssertTrue(live.agentStatusForTesting.hasPrefix("Running"), live.agentStatusForTesting)
        // Folded by default (the owner, 2026-12-01): the latest line while it runs, the rest a click away.
        XCTAssertFalse(live.outputShownForTesting)
        XCTAssertEqual(live.latestLineForTesting, "1")
        XCTAssertEqual(live.outputToggleForTesting, "Show Output (1 line)")

        try "go".write(to: gate, atomically: true, encoding: .utf8)
        waitUntil(30) { harness.phase == .finishedTurn }
        waitUntil(0.3) { false }
        let ended = commands(harness)
        XCTAssertEqual(ended.count, 2)
        XCTAssertEqual(ended[0].output, "1\n2\n3\n")
        XCTAssertEqual(ended[0].state, .finished(exitCode: 0))
        XCTAssertEqual(ended[1].command, "npm test")
        XCTAssertEqual(ended[1].output, "1 failing\n", "colour escapes stripped")
        XCTAssertEqual(ended[1].state, .failed(exitCode: 1))
        // The turn over, the commands are folded into the "Worked for…" group (2026-12-05):
        // none on show until it's opened, and then each says how it ended. They fade out where
        // they were first (2026-12-08), gone once the fold has played.
        waitUntil(2) { think.view.allDescendants(of: CommandProposalView.self).isEmpty }
        XCTAssertTrue(think.view.allDescendants(of: CommandProposalView.self).isEmpty, "folded away")
        // Folded, a failure still shows: the header says so, in red (the owner, 2026-12-06).
        let header = try XCTUnwrap(think.view.firstDescendant(of: WorkGroupView.self))
        XCTAssertTrue(header.accessibilityLabel()?.hasSuffix("· 1 failed") == true, header.accessibilityLabel() ?? "")
        XCTAssertEqual(header.failureColorForTesting, .systemRed)
        think.expandWorkGroupsForTesting()
        waitUntil(0.3) { false }
        let cards = think.view.allDescendants(of: CommandProposalView.self)
        XCTAssertEqual(cards.count, 2)
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(card.liveOutputForTesting, "1\n2\n3")
        XCTAssertEqual(card.agentStatusForTesting, "Ran")
        XCTAssertEqual(cards.last?.agentStatusForTesting, "Failed · exit 1")
        XCTAssertEqual(cards.last?.outputShownForTesting, true, "a failure opens its output")
        XCTAssertFalse(card.outputShownForTesting, "one that ran stays folded")
        XCTAssertNil(card.latestLineForTesting, "done: no latest line")
        card.toggleOutputForTesting()
        XCTAssertTrue(card.outputShownForTesting)
        XCTAssertEqual(card.outputToggleForTesting, "Hide Output")
        if let directory = ProcessInfo.processInfo.environment["SIDE_PREVIEW_SNAPSHOT"] {
            window.setContentSize(NSSize(width: 760, height: 560))
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            waitUntil(0.5) { false }
            let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds), "\(content.bounds)")
            content.cacheDisplay(in: content.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent("agent-commands.png"))
        }

        // Reopened from Side's record: the finished cards, as they ended.
        context.runnerManager.discardRunner(forTrackKey: track.branchName)
        let reopened = context.runnerManager.runner(forTrackKey: track.branchName)
        XCTAssertEqual(commands(reopened).map(\.state), [.finished(exitCode: 0), .failed(exitCode: 1)])
        XCTAssertEqual(commands(reopened).first?.output, "1\n2\n3\n")
    }
}

private extension NSView {
    func firstDescendant<T: NSView>(of type: T.Type) -> T? {
        for view in subviews {
            if let match = view as? T { return match }
            if let match = view.firstDescendant(of: type) { return match }
        }
        return nil
    }
    func allDescendants<T: NSView>(of type: T.Type) -> [T] {
        subviews.flatMap { view -> [T] in ((view as? T).map { [$0] } ?? []) + view.allDescendants(of: type) }
    }
    /// Every piece of text shown under this view.
    func allText() -> String {
        var parts: [String] = []
        if let field = self as? NSTextField { parts.append(field.stringValue) }
        if let text = self as? NSTextView { parts.append(text.string) }
        return (parts + subviews.map { $0.allText() }).joined(separator: "\n")
    }
    /// What released slots say to VoiceOver in place of their views.
    func spokenPlaceholders() -> String {
        let own = subviews.isEmpty && isAccessibilityElement() ? [accessibilityLabel() ?? ""] : []
        return (own + subviews.map { $0.spokenPlaceholders() }).joined(separator: "\n")
    }
}

/// OpenCode retries a failing provider by itself (a spent balance, a rate limit) and says so
/// only in `session_info_update`'s `_meta`: the turn looked dead for a minute and a half, then
/// failed (the owner, 2026-12-02). Side shows the retry, as one line that updates.
@MainActor
final class AgentRetryTests: XCTestCase {
    private var root: URL!
    private var context: ProjectContext!
    private var agent: ACPAgent!
    private var gate: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("retry-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        gate = root.appendingPathComponent(".gate")
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("retry-\(UUID().uuidString).py")
        try (#"""
import json, os, sys, time
GATE = sys.argv[1]
def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
def info(retry): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "c", "update": {"sessionUpdate": "session_info_update", "_meta": {"opencode/retry": retry}}}})
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method")
    if meth == "initialize": send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1}})
    elif meth == "session/new": send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "c"}})
    elif meth == "session/prompt":
        for attempt in (2, 3):
            info({"attempt": attempt, "nextRetryAt": "2026-12-02T19:16:46.901Z", "error": {"type": "provider.rate-limit", "message": "Insufficient balance or no resource package. Please recharge.", "status": 429}})
            info(None)
        while not os.path.exists(GATE): time.sleep(0.02)
        send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32603, "message": "Internal error: Insufficient balance or no resource package. Please recharge."}})
"""#).write(to: script, atomically: true, encoding: .utf8)
        agent = ACPAgent.addCustom(name: "Retrier", command: "retrier", arguments: [script.path, gate.path], apiKeyVariable: nil)
        ACPAgent.defaults.set("/usr/bin/python3", forKey: "SideACPAgentPath.\(agent.id)")
    }

    override func tearDown() async throws {
        context?.runnerManager.discardRunner(forTrackKey: "")
        ProjectContextRegistry.shared.release(projectRoot: root)
        if let agent { ACPAgent.removeCustom(id: agent.id); ACPAgent.defaults.removeObject(forKey: "SideACPAgentPath.\(agent.id)") }
        try? FileManager.default.removeItem(at: root)
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) } }
    }

    private func metas(_ runner: any Harness) -> [String] {
        runner.entries.compactMap { if case .meta(let text) = $0.kind { return text } else { return nil } }
    }

    func testAnAgentsRetriesShowAsOneLineThatUpdates() {
        context.trackStore.setHarness(agent.id, forTrackKey: "")
        let harness = context.runnerManager.runner(forTrackKey: "")
        harness.send("hi")
        waitUntil(30) { self.metas(harness).contains { $0.contains("attempt 3") } }
        let retries = metas(harness).filter { $0.contains("retrying") }
        XCTAssertEqual(retries, ["Retrier is retrying (attempt 3): Insufficient balance or no resource package. Please recharge."])
        try? "go".write(to: gate, atomically: true, encoding: .utf8)
        waitUntil(30) { !harness.phase.isBusy }
        XCTAssertTrue(harness.entries.contains { if case .failure(let text) = $0.kind { return text.contains("Insufficient balance") } else { return false } })
    }
}

/// Settings › Agents says when an agent's adapter is behind, with the command that updates it:
/// an old one offers only the models it knew (the owner, 2026-12-02).
@MainActor
final class AdapterUpdateSettingsTests: XCTestCase {
    func testAnOutdatedAdapterShowsWhatsOutAndTheUpdateCommand() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("adapter-\(UUID().uuidString)").resolvingSymlinksInPath()
        let package = root.appendingPathComponent("lib/node_modules/@agentclientprotocol/claude-agent-acp")
        try FileManager.default.createDirectory(at: package.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try #"{"name": "@agentclientprotocol/claude-agent-acp", "version": "0.81.1"}"#.write(to: package.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let executable = package.appendingPathComponent("dist/index.js")
        try "".write(to: executable, atomically: true, encoding: .utf8)
        let saved = AdapterUpdates.latestVersion
        ACPAgent.defaults.set(executable.path, forKey: "SideACPAgentPath.claude-code")
        AdapterUpdates.latestVersion = { _ in "0.114.0" }
        AdapterUpdates.checked = false
        defer {
            AdapterUpdates.latestVersion = saved
            AdapterUpdates.statuses = [:]
            ACPAgent.defaults.removeObject(forKey: "SideACPAgentPath.claude-code")
            try? FileManager.default.removeItem(at: root)
        }
        let settings = AgentsPreferencesViewController()
        _ = settings.view
        let deadline = Date().addingTimeInterval(10)
        while AdapterUpdates.statuses["claude-code"] == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(AdapterUpdates.statuses["claude-code"]?.isOutdated, true)
        let words = settings.view.allDescendants(of: NSTextField.self).map(\.stringValue)
        XCTAssertTrue(words.contains { $0.hasPrefix("0.81.1 is installed and 0.114.0 is out.") }, "\(words)")
        XCTAssertTrue(words.contains("npm install -g @agentclientprotocol/claude-agent-acp@latest"))
    }
}

/// Agent's replies read as designed text (the owner, 2026-12-02: "it just looks ugly"): a code
/// block is one panel, not a band behind each line; inline code is a chip; a list keeps its
/// distance from what follows; paragraphs are spaced, not split by a blank line.
@MainActor
final class ReplyTypographyTests: XCTestCase {
    func testACodeBlockIsOnePanelAndSpacingIsParagraphSpacing() {
        let text = "Here's what I found, and `refresh()` walks it.\n\n```swift\nfunc refresh() {\n    load()\n}\n```\n\n- First\n- Then\nAfter the list."
        let out = MarkdownRenderer.render(text, baseFont: DS.Text.body(), textColor: .labelColor)
        let all = NSRange(location: 0, length: out.length)
        var backgrounds = 0
        out.enumerateAttribute(.backgroundColor, in: all) { value, _, _ in if value != nil { backgrounds += 1 } }
        XCTAssertEqual(backgrounds, 0, "no per-line bands")
        var blocks: [NSRange] = []
        out.enumerateAttribute(MarkdownRenderer.codeBlockKey, in: all) { value, range, _ in if value != nil { blocks.append(range) } }
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual((out.string as NSString).substring(with: blocks[0]).trimmingCharacters(in: .newlines), "func refresh() {\n    load()\n}")
        var chips: [String] = []
        out.enumerateAttribute(MarkdownRenderer.inlineCodeKey, in: all) { value, range, _ in if value != nil { chips.append((out.string as NSString).substring(with: range)) } }
        XCTAssertEqual(chips, ["refresh()"])
        XCTAssertFalse(out.string.contains("\n\n"), "no blank lines between blocks: \(out.string.debugDescription)")
        let lastItem = (out.string as NSString).range(of: "Then")
        let style = out.attribute(.paragraphStyle, at: lastItem.location, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertGreaterThanOrEqual(style?.paragraphSpacing ?? 0, 6, "a list keeps its distance from what follows")
    }
}

/// The agent picker's model list. OpenCode offers every model of every provider it knows, and the
/// list grew the popover past the top of the screen, taking the header's Change out of reach
/// (the owner, 2026-12-07).
@MainActor
final class AgentPickerModelListTests: XCTestCase {
    private func tiles(_ count: Int) -> [ModelTile] {
        (0..<count).map { ModelTile(mark: NSImage(), name: "provider/model-\($0)", detail: "A model", chosen: $0 == count - 1) }
    }

    func testALongModelListScrollsWithinACappedHeight() throws {
        let list = AgentSessionSettingsViewController.modelList(tiles(80), width: 300)
        list.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(list.fittingSize.height, AgentSessionSettingsViewController.modelListMaxHeight)
        let scroll = try XCTUnwrap(list.subviews.compactMap { $0 as? NSScrollView }.first)
        XCTAssertGreaterThan(scroll.documentView?.fittingSize.height ?? 0, scroll.frame.height, "the rest of the models are a scroll away")
    }

    func testAShortModelListIsItsFullHeight() {
        let three = tiles(3)
        let list = AgentSessionSettingsViewController.modelList(three, width: 300)
        list.layoutSubtreeIfNeeded()
        XCTAssertEqual(list.fittingSize.height, three.reduce(0) { $0 + $1.fittingSize.height } + 2 * DS.Spacing.xxs, accuracy: 1)
    }
}

/// A code block wider than the bubble scrolls sideways in a panel of its own: wrapped, a diagram
/// or table drawn in text characters came apart (the owner, 2026-12-07). Code that fits stays in
/// the bubble.
@MainActor
final class WideCodeBlockTests: XCTestCase {
    func testOnlyACodeBlockWiderThanTheBubbleIsAPanelOfItsOwn() {
        let columns = TextBlockView.codeColumns(bubbleWidth: 620)
        XCTAssertGreaterThan(columns, 40)
        let wide = String(repeating: "─", count: columns + 1)
        let message = "Here:\n\n```\n\(wide)\n```\n\nAnd short:\n\n```swift\nlet x = 1\n```\n\nDone."
        let segments = RichBlocks.segments(message, codeColumns: columns)
        let kinds = segments.map { segment -> String in
            if case .block(let block) = segment { return "\(block.kind)" } else { return "text" }
        }
        XCTAssertEqual(kinds, ["text", "code", "text"], "\(segments)")
        XCTAssertEqual(RichBlocks.segments(message).count, 1, "without a width, nothing is wide")
    }

    func testAWidePanelScrollsSideways() throws {
        let line = String(repeating: "x", count: 300)
        let card = RichBlockView(block: .init(kind: .code, source: "```\n\(line)\n```"), maxWidth: 620)
        card.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(card.fittingSize.width, 620)
        let scroll = try XCTUnwrap(card.firstDescendant(NSScrollView.self))
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(scroll.documentView?.frame.width ?? 0, scroll.frame.width)
        XCTAssertEqual(RichBlockView.title(of: card.block), "Code")
    }
}

/// A bubble is as tall as its text at the width it takes. It hugged its widest line, which for a
/// code line left out the panel's indent on the right, so at that width the code wrapped once
/// more than measured and the text after it spilled out of the bubble (the owner, 2026-12-07).
@MainActor
final class BubbleFitTests: XCTestCase {
    private func heightNeeded(_ text: String, width: CGFloat) -> CGFloat {
        // As the bubble shows it: without the renderer's closing newlines.
        let rendered = NSMutableAttributedString(attributedString: MarkdownRenderer.render(text, baseFont: DS.Text.body(), textColor: .labelColor))
        while let last = rendered.string.last, last.isNewline || last == " " { rendered.deleteCharacters(in: NSRange(location: rendered.length - 1, length: 1)) }
        return ceil(rendered.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
    }

    private func lines(_ text: String, width: CGFloat) -> Int {
        let storage = NSTextStorage(attributedString: MarkdownRenderer.render(text, baseFont: DS.Text.body(), textColor: .labelColor))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var count = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, _, _ in count += 1 }
        return count
    }

    func testABubbleHoldsItsTextAtTheWidthItTakes() {
        for text in ["And the fix:\n\n```swift\nlet width = ceil(title.width)\n```\n\nThat's all.",
                     "```\nlet a = 1\n```",
                     "Short."] {
            let settled = TextBlockView(style: .received, body: text, maxBubbleWidth: 620)
            XCTAssertGreaterThanOrEqual(settled.bodySize.height + 1, heightNeeded(text, width: settled.bodySize.width), text)
            // Streaming measures as it goes; at the width it takes, nothing wraps that didn't.
            let streamed = TextBlockView(style: .received, body: "", maxBubbleWidth: 620)
            streamed.setBody(text, streaming: true)
            XCTAssertEqual(lines(text, width: streamed.bodySize.width), lines(text, width: 596), "streaming: \(text)")
        }
    }
}
