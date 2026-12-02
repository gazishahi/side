import XCTest
@testable import Side
import SideAgents

/// Sessions, phase 2 (SIDE_RFC_SESSIONS.md): what Claude Code's hooks say, and the hooks
/// themselves in its settings. Never the developer's real `~/.claude`: every test has its own.
@MainActor
final class AgentHooksTests: XCTestCase {
    private var folder: URL!
    private var savedConfig: URL!
    private var savedHome: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("hooks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        savedConfig = ClaudeHooks.configDirectory
        savedHome = HookPaths.home
        ClaudeHooks.configDirectory = folder.appendingPathComponent("claude", isDirectory: true)
        HookPaths.home = folder.appendingPathComponent("side", isDirectory: true)
    }

    override func tearDownWithError() throws {
        ClaudeHooks.configDirectory = savedConfig
        HookPaths.home = savedHome
        try? FileManager.default.removeItem(at: folder)
    }

    private func event(_ name: String, _ fields: [String: Any] = [:], session: String = "s1", at: TimeInterval = 1) -> HookEvent {
        var body: [String: Any] = ["hook_event_name": name, "session_id": session, "cwd": "/work/app"]
        body.merge(fields) { $1 }
        let data = try! JSONSerialization.data(withJSONObject: ["side": ["agent": "claude", "ppid": 0, "at": at], "event": body])
        return HookEvent.parse(data)!
    }

    func testATurnGoesFromWorkingToNeedsYouToDone() {
        var sessions = HookSessions()
        sessions.apply(event("SessionStart", ["source": "startup"]), agentPID: 42)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .idle)
        sessions.apply(event("UserPromptSubmit", ["prompt": "Fix the login bug\nand add a test"]), agentPID: 42)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .working(progress: nil))
        XCTAssertEqual(sessions.sessions["s1"]?.request, "Fix the login bug")
        sessions.apply(event("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "swift test --parallel"]]), agentPID: 42)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .needsYou(.permission))
        XCTAssertEqual(sessions.sessions["s1"]?.message, "Wants to run swift test --parallel")
        // Answered: the tool ran, and it's at work again.
        sessions.apply(event("PostToolUse", ["tool_name": "Bash"]), agentPID: 42)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .working(progress: nil))
        XCTAssertEqual(sessions.sessions["s1"]?.message, "")
        sessions.apply(event("Stop"), agentPID: 42)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .done)
        // A tool event sent in the background, landing after the Stop, doesn't undo it.
        sessions.apply(event("PostToolUse", ["tool_name": "Edit"]), agentPID: 42)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .done)
        XCTAssertEqual(sessions.sessions["s1"]?.pid, 42)
    }

    func testQuestionsFailuresMovesAndTheEnd() {
        var sessions = HookSessions()
        sessions.apply(event("UserPromptSubmit", ["prompt": "Ship it"]), agentPID: 7)
        sessions.apply(event("Notification", ["notification_type": "elicitation_dialog", "message": "Which branch?"]), agentPID: 7)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .needsYou(.question))
        XCTAssertEqual(sessions.sessions["s1"]?.message, "Which branch?")
        sessions.apply(event("StopFailure", ["error": "rate_limit"]), agentPID: 7)
        XCTAssertEqual(sessions.sessions["s1"]?.state, .failed)
        XCTAssertEqual(sessions.sessions["s1"]?.message, "Hit a rate limit")
        sessions.apply(event("CwdChanged", ["old_cwd": "/work/app", "new_cwd": "/work/app/.claude/worktrees/fix"]), agentPID: 7)
        XCTAssertEqual(sessions.sessions["s1"]?.cwd, "/work/app/.claude/worktrees/fix")
        sessions.apply(event("SubagentStart", ["agent_id": "a", "agent_type": "Explore"]), agentPID: 7)
        XCTAssertEqual(sessions.sessions["s1"]?.subagents, 1)
        sessions.apply(event("SessionEnd", ["reason": "prompt_input_exit"]), agentPID: 7)
        sessions.prune(isAlive: { _ in true })
        XCTAssertNil(sessions.sessions["s1"], "an ended session is let go")
    }

    func testWhatIsntAnEventIsSkipped() {
        XCTAssertNil(HookEvent.parse(Data("{\"side\":{},\"event\":}".utf8)), "an empty event, as the hook writes for no input")
        XCTAssertNil(HookEvent.parse(Data("{\"side\":{},\"event\":{\"hook_event_name\":\"Stop\"}}".utf8)), "no session")
        XCTAssertNil(HookEvent.parse(Data("{\"side\":{},\"event\":{\"hook_event_name\":\"Stop\",\"session_id\":\"s1\",\"cont".utf8)), "cut short")
    }

    /// The real script, as Claude Code would run it: one file per event, read in order, gone after.
    func testTheHookWritesEventsTheInboxReads() throws {
        let script = try XCTUnwrap(HookPaths.bundled)
        let inbox = HookPaths.inbox
        for (index, body) in [#"{"hook_event_name":"UserPromptSubmit","session_id":"s9","cwd":"/w","prompt":"Hello"}"#,
                              "{\n  \"hook_event_name\": \"Stop\",\n  \"session_id\": \"s9\"\n}"].enumerated() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, "claude"]
            process.environment = ["SIDE_HOOKS_DIR": inbox.path, "PATH": "/usr/bin:/bin"]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            input.fileHandleForWriting.write(Data(body.utf8))
            input.fileHandleForWriting.closeFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty, "the hook prints nothing: it would land in the conversation")
            if index == 0 { Thread.sleep(forTimeInterval: 0.02) }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: inbox.path).filter { $0.hasSuffix(".json") }
        XCTAssertEqual(files.count, 2)
        let inboxReader = HookInbox()
        inboxReader.read()
        XCTAssertEqual(inboxReader.sessions.sessions["s9"]?.request, "Hello")
        XCTAssertEqual(inboxReader.sessions.sessions["s9"]?.state, .done)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: inbox.path).filter { $0.hasSuffix(".json") }.isEmpty)
    }

    /// Side's entries go in beside the person's own and come out leaving them as they were.
    func testInstallingKeepsEverythingElseAndRemovingTakesOnlySidesOut() throws {
        let url = ClaudeHooks.userSettings
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let theirs: [String: Any] = [
            "model": "opus",
            "permissions": ["allow": ["Bash(git status)"]],
            "hooks": ["Stop": [["hooks": [["type": "command", "command": "say done"]]]]],
        ]
        try JSONSerialization.data(withJSONObject: theirs).write(to: url)
        chmod(url.path, 0o600)
        XCTAssertEqual(ClaudeHooks.status(at: url), .notInstalled)

        try ClaudeHooks.install(at: url)
        XCTAssertEqual(ClaudeHooks.status(at: url), .installed)
        let installed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(installed["model"] as? String, "opus")
        let hooks = try XCTUnwrap(installed["hooks"] as? [String: Any])
        XCTAssertEqual((hooks["Stop"] as? [Any])?.count, 2, "theirs, then Side's")
        XCTAssertNil(hooks["WorktreeCreate"], "a hook there would replace Claude Code's worktrees")
        XCTAssertNil(hooks["WorktreeRemove"])
        let stop = try XCTUnwrap(((hooks["Stop"] as? [[String: Any]])?.last?["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(stop["command"] as? String, "\"\(HookPaths.executable.path)\" claude")
        XCTAssertNil(stop["async"], "a turn's state is reported in step")
        let edit = try XCTUnwrap(((hooks["PostToolUse"] as? [[String: Any]])?.last?["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(edit["async"] as? Bool, true, "tool events never hold Claude Code up")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: HookPaths.executable.path))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".side-backup"))

        // Installing again doesn't add a second set.
        try ClaudeHooks.install(at: url)
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(((again["hooks"] as? [String: Any])?["Stop"] as? [Any])?.count, 2)

        // A rewritten file that lost some: incomplete, until put back.
        var lost = again
        var lostHooks = try XCTUnwrap(lost["hooks"] as? [String: Any])
        lostHooks.removeValue(forKey: "Notification")
        lost["hooks"] = lostHooks
        try JSONSerialization.data(withJSONObject: lost).write(to: url)
        XCTAssertEqual(ClaudeHooks.status(at: url), .incomplete)

        try ClaudeHooks.remove(at: url)
        XCTAssertEqual(ClaudeHooks.status(at: url), .notInstalled)
        let removed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((removed["hooks"] as? [String: Any])?.keys.sorted(), ["Stop"])
        XCTAssertEqual(((removed["hooks"] as? [String: Any])?["Stop"] as? [Any])?.count, 1)
        XCTAssertEqual((removed["permissions"] as? [String: Any])?["allow"] as? [String], ["Bash(git status)"])
    }

    func testAFileThatIsntJSONIsLeftAlone() throws {
        let url = ClaudeHooks.userSettings
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ \"model\": opus, }".utf8).write(to: url)
        XCTAssertThrowsError(try ClaudeHooks.install(at: url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ \"model\": opus, }")
        // No file at all: one is made with only the hooks.
        let fresh = ClaudeHooks.projectSettings(folder.appendingPathComponent("project", isDirectory: true))
        try ClaudeHooks.install(at: fresh)
        XCTAssertEqual(ClaudeHooks.status(at: fresh), .installed)
    }

    func testSettingsKeptInADotfilesRepositoryStayLinked() throws {
        let real = folder.appendingPathComponent("dotfiles/settings.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: real)
        let url = ClaudeHooks.userSettings
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)
        try ClaudeHooks.install(at: url)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), real.path)
        XCTAssertEqual(ClaudeHooks.status(at: real), .installed)
    }

    // MARK: Side's tools in any terminal (SIDE_RFC_AGENTS_ANYWHERE.md, phase 2)

    /// Runs the app's `side-mcp` in `cwd` with these lines on stdin, pumping the main run loop
    /// (Side's server answers there) until it ends; its stdout lines.
    private func runSideMCP(_ lines: [String], cwd: URL, endpoint: URL) throws -> [String] {
        let script = try XCTUnwrap(ClaudeMCP.bundled, "side-mcp is in the app")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path]
        process.currentDirectoryURL = cwd
        process.environment = ["SIDE_MCP_ENDPOINT": endpoint.path, "PATH": "/usr/bin:/bin", "PWD": cwd.path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        final class Box: @unchecked Sendable { var data = Data(); let lock = NSLock() }
        let box = Box()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            box.lock.withLock { box.data.append(chunk) }
        }
        try process.run()
        input.fileHandleForWriting.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(20)
        while process.isRunning, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        output.fileHandleForReading.readabilityHandler = nil
        let rest = output.fileHandleForReading.readDataToEndOfFile()
        let text = box.lock.withLock { String(decoding: box.data + rest, as: UTF8.self) }
        return text.split(separator: "\n").map(String.init)
    }

    /// An agent in any terminal reaches Side's tools through `side-mcp`: each request answered
    /// on its own line, a notification with nothing, and Side told the folder the agent is in.
    func testAnAgentInAnyTerminalReachesSidesTools() throws {
        let work = folder.appendingPathComponent("my project", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let endpoint = folder.appendingPathComponent("mcp/endpoint")
        var asked: [String] = []
        let server = SideToolServer.shared
        server.terminalResolver = { folder in
            asked.append(folder)
            return .init(trackKey: "", root: URL(fileURLWithPath: folder), tracks: { [] })
        }
        defer { server.stopForTerminals(endpointFile: endpoint); server.terminalResolver = nil }
        XCTAssertTrue(server.startForTerminals(writingEndpointTo: endpoint))
        let attributes = try FileManager.default.attributesOfItem(atPath: endpoint.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, "only the person can read the address")

        let replies = try runSideMCP([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":"two","method":"tools/list"}"#,
        ], cwd: work, endpoint: endpoint)
        XCTAssertEqual(replies.count, 2, "two requests, two lines; the notification, none: \(replies)")
        XCTAssertTrue(replies.first?.contains(#""serverInfo""#) == true)
        XCTAssertTrue(replies.last?.contains(#""id":"two""#) == true)
        XCTAssertTrue(replies.last?.contains("read_diagnostics") == true)
        XCTAssertEqual(asked.first, work.path, "Side knows the folder, spaces and all")
    }

    /// With Side not running, a request is told so, with its own id; a notification, nothing.
    func testWithSideNotRunningARequestIsToldSo() throws {
        let replies = try runSideMCP([
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#,
        ], cwd: folder, endpoint: folder.appendingPathComponent("nowhere/endpoint"))
        XCTAssertEqual(replies.count, 1)
        XCTAssertTrue(replies[0].contains(#""id":"a""#))
        XCTAssertTrue(replies[0].contains("Side isn\u{2019}t running"))
    }

    /// Turned on through Claude Code's own CLI (never by editing ~/.claude.json), user-wide; a
    /// "side" server of the person's own is never replaced; turned off only if it's Side's.
    func testSidesToolsAreAddedAndRemovedThroughClaudeCodesCLI() throws {
        let saved = ClaudeMCP.runClaude
        defer { ClaudeMCP.runClaude = saved; ClaudeMCP.unregister() }
        var calls: [[String]] = []
        var existing: String?
        ClaudeMCP.runClaude = { arguments in
            calls.append(arguments)
            if arguments.starts(with: ["mcp", "get"]) { return existing.map { (0, $0) } ?? (1, "No MCP server found") }
            return (0, "")
        }
        try ClaudeMCP.register()
        XCTAssertEqual(calls.last, ["mcp", "add", "--scope", "user", "side", "--", ClaudeMCP.executable.path])
        XCTAssertTrue(ClaudeMCP.isRegistered)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: ClaudeMCP.executable.path), "side-mcp put in place")

        existing = "side:\n  Command: \(ClaudeMCP.executable.path)"
        ClaudeMCP.unregister()
        XCTAssertEqual(calls.last, ["mcp", "remove", "--scope", "user", "side"])
        XCTAssertFalse(ClaudeMCP.isRegistered)

        existing = "side:\n  Command: /usr/local/bin/someone-elses-side"
        calls = []
        XCTAssertThrowsError(try ClaudeMCP.register(), "the person's own \"side\" is left alone")
        XCTAssertFalse(calls.contains { $0.starts(with: ["mcp", "add"]) || $0.starts(with: ["mcp", "remove"]) })
        ClaudeMCP.unregister()
        XCTAssertFalse(calls.contains { $0.starts(with: ["mcp", "remove"]) }, "and never removed")
    }

    /// The folder decides the tools' project: the open project holding it, from any folder in it.
    func testAnAgentsFolderFindsItsProject() throws {
        let project = folder.appendingPathComponent("app", isDirectory: true).resolvingSymlinksInPath()
        let nested = project.appendingPathComponent("Sources/Feature", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let context = ProjectContextRegistry.shared.acquire(projectRoot: project)
        defer {
            ProjectContextRegistry.shared.release(projectRoot: project)
            try? FileManager.default.removeItem(at: context.stateDirectory)
        }
        let registration = ProjectContextRegistry.toolRegistration(forFolder: nested.path)
        XCTAssertEqual(registration.root?.standardizedFileURL.path, project.standardizedFileURL.path)
        XCTAssertEqual(registration.trackKey, "")
        let elsewhere = ProjectContextRegistry.toolRegistration(forFolder: "/tmp")
        XCTAssertEqual(elsewhere.root?.path, "/tmp", "no open project: the folder alone")
    }

    /// `list_sessions`: the agent's own project's sessions, one line each, never another
    /// project's; untrusted messages on their own, quoted.
    func testListSessionsSaysWhoIsWorkingWhereInThisProjectOnly() {
        typealias S = SessionRegistry.Session
        let app = URL(fileURLWithPath: "/p/app"), other = URL(fileURLWithPath: "/p/other")
        let sessions = [
            S(id: "1", source: .terminal(UUID()), program: "claude", title: "Fix login", state: .needsYou(.permission), message: "Run swift test?",
              cwd: "/p/app", project: app, checkout: .init(path: "/p/app", branch: "main", isMain: true), reportsItself: true),
            S(id: "2", source: .terminal(UUID()), program: "npm", title: "dev server", state: .working(progress: nil), message: "",
              cwd: "/p/app/web", project: app, checkout: nil, reportsItself: false),
            S(id: "3", source: .terminal(UUID()), program: "claude", title: "Secret elsewhere", state: .idle, message: "",
              cwd: "/p/other", project: other, checkout: nil, reportsItself: true),
        ]
        let text = ProjectContextRegistry.sessionsText(sessions, project: app)
        XCTAssertTrue(text.contains("Fix login"))
        XCTAssertTrue(text.contains("Needs permission"))
        XCTAssertTrue(text.contains("branch main"))
        XCTAssertTrue(text.contains("\u{201C}Run swift test?\u{201D}"))
        XCTAssertTrue(text.contains("dev server"))
        XCTAssertFalse(text.contains("Secret elsewhere"), "another project's sessions aren't this agent's business")
        XCTAssertEqual(ProjectContextRegistry.sessionsText([], project: app), "No sessions in this project.")
    }

    /// `open_file`: a path in the project (relative to where the agent works, or absolute) opens;
    /// anything outside it, a way out through "..", or a file that isn't there is refused.
    func testOpenFileOnlyOpensFilesInTheProject() throws {
        let project = folder.appendingPathComponent("app", isDirectory: true).resolvingSymlinksInPath()
        let sources = project.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try "x\n".write(to: sources.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "secret\n".write(to: folder.appendingPathComponent("outside.txt"), atomically: true, encoding: .utf8)
        func open(_ path: String) -> Result<URL, ProjectContextRegistry.ToolRefusal> {
            ProjectContextRegistry.fileToOpen(path, workingIn: sources, project: project)
        }
        XCTAssertEqual(try open("A.swift").get().path, sources.appendingPathComponent("A.swift").path)
        XCTAssertEqual(try open(sources.appendingPathComponent("A.swift").path).get().lastPathComponent, "A.swift")
        XCTAssertThrowsError(try open("../../outside.txt").get(), "out through ..")
        XCTAssertThrowsError(try open(folder.appendingPathComponent("outside.txt").path).get(), "outside the project")
        XCTAssertThrowsError(try open("Missing.swift").get(), "not there")
        XCTAssertThrowsError(try open(".").get(), "a folder isn't a file")
    }

    /// The app's tools are offered beside Side's own, to every agent.
    func testTheAppsToolsAreOffered() {
        ProjectContextRegistry.installAppTools()
        let names = SideToolServer.shared.appToolNames
        XCTAssertTrue(names.contains("list_sessions"))
        XCTAssertTrue(names.contains("open_file"))
    }

    // MARK: Agents starting agents (phase 2c)

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// A stand-in agent: writes who started it into started.txt where it runs.
    private func prepareStarts(asked: @escaping (Bool) -> Void = { _ in }, answer: Bool = true) -> AgentStarts {
        let starts = AgentStarts.shared
        starts.resetForTesting()
        starts.limit = 4
        starts.agents["fake"] = .init(name: "Fake", binary: "sh") { _ in ["-c", "printf '%s' \"$SIDE_STARTED_BY\" > started.txt"] }
        starts.resolve = { _ in URL(fileURLWithPath: "/bin/sh") }
        starts.ask = { _, _, _, reply in asked(true); reply(answer) }
        AgentStarts.policy = .automatically
        return starts
    }

    private func start(_ starts: AgentStarts, root: URL, startedBy: String? = nil, isolated: Bool? = nil) -> (text: String, isError: Bool)? {
        var registration = SideToolServer.Registration(trackKey: "", root: root, tracks: { [] })
        registration.startedBy = startedBy
        var input: [String: JSONValue] = ["prompt": .string("Write the release notes"), "title": .string("Notes"), "agent": .string("fake")]
        if let isolated { input["isolated"] = .bool(isolated) }
        final class Box: @unchecked Sendable { var value: (String, Bool)? }
        let box = Box()
        starts.run("start_session", input: .object(input), registration: registration) { text, isError in box.value = (text, isError) }
        waitUntil(30) { box.value != nil }
        return box.value.map { (text: $0.0, isError: $0.1) }
    }

    private func gitProject(_ name: String) throws -> URL {
        let root = folder.appendingPathComponent(name, isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "T"]] { _ = GitPaths.runGit(args, cwd: root.path) }
        try "hi\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = GitPaths.runGit(["add", "."], cwd: root.path); _ = GitPaths.runGit(["commit", "-q", "-m", "base"], cwd: root.path)
        return root
    }

    /// Automatically (the default): no question, a worktree of its own, a tab in Side running the
    /// agent there, and "started by" kept for the activity list.
    func testAnAgentStartsAnotherInAWorktreeOfItsOwn() throws {
        let root = try gitProject("auto")
        let context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        defer {
            for session in context.terminals.everySession() { context.terminals.removeSession(session) }
            ProjectContextRegistry.shared.release(projectRoot: root)
        }
        var asked = false
        let starts = prepareStarts(asked: { asked = $0 })
        let reply = try XCTUnwrap(start(starts, root: root))
        XCTAssertFalse(reply.isError, reply.text)
        XCTAssertFalse(asked, "automatically: no question")
        XCTAssertTrue(reply.text.contains("worktree"), reply.text)
        let session = try XCTUnwrap(context.terminals.everySession().first { $0.customName == "Notes" })
        XCTAssertEqual(starts.startedBy(session: session.id), "an agent")
        XCTAssertEqual(starts.running(in: context), 1)
        let worktree = try XCTUnwrap(context.trackStore.tracks.first { $0.intent == "Notes" }?.workingDirectoryPath)
        XCTAssertNotEqual(URL(fileURLWithPath: worktree).standardizedFileURL.path, root.standardizedFileURL.path, "not the person's folder")
        let marker = URL(fileURLWithPath: worktree).appendingPathComponent("started.txt")
        waitUntil(20) { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertEqual(try? String(contentsOf: marker, encoding: .utf8), "an agent", "it ran there, knowing who started it")
    }

    /// One level deep, and at most `limit` at once.
    func testAStartedSessionCantStartMoreAndTheLimitHolds() throws {
        let root = try gitProject("limits")
        let context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        defer { ProjectContextRegistry.shared.release(projectRoot: root) }
        let starts = prepareStarts()
        let nested = try XCTUnwrap(start(starts, root: root, startedBy: "Claude Code (Fix login)"))
        XCTAssertTrue(nested.isError)
        XCTAssertTrue(nested.text.contains("one level deep"), nested.text)
        starts.limit = 0
        let full = try XCTUnwrap(start(starts, root: root))
        XCTAssertTrue(full.isError)
        XCTAssertTrue(context.terminals.everySession().isEmpty, "nothing started")
    }

    /// In a folder without git there's no worktree to keep it apart: the person is asked, and
    /// "Don't Start" starts nothing.
    func testAFolderWithoutGitAsksFirst() throws {
        let plain = folder.appendingPathComponent("plain", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let context = ProjectContextRegistry.shared.acquire(projectRoot: plain)
        defer {
            ProjectContextRegistry.shared.release(projectRoot: plain)
            try? FileManager.default.removeItem(at: context.stateDirectory)
        }
        var asked = false
        let starts = prepareStarts(asked: { asked = $0 }, answer: false)
        let reply = try XCTUnwrap(start(starts, root: plain))
        XCTAssertTrue(asked)
        XCTAssertFalse(reply.isError)
        XCTAssertTrue(reply.text.contains("declined"))
        XCTAssertTrue(context.terminals.everySession().isEmpty)
    }

    // MARK: Asking for review (phase 2d)

    /// `request_review`: kept for the agent's session (found by its hooks, in its folder) when it
    /// has changes to review; refused, saying why, when Side can't tell the session or there's
    /// nothing; cleared when the person opens it.
    func testAnAgentAsksForReview() throws {
        let requests = ReviewRequests.shared
        requests.resetForTesting()
        let (savedSession, savedChanges) = (requests.sessionInFolder, requests.hasChanges)
        defer { requests.sessionInFolder = savedSession; requests.hasChanges = savedChanges; requests.resetForTesting() }
        func ask(_ summary: String) -> (String, Bool)? {
            final class Box: @unchecked Sendable { var value: (String, Bool)? }
            let box = Box()
            requests.run(input: .object(["summary": .string(summary)]), registration: .init(trackKey: "", root: folder, tracks: { [] })) { box.value = ($0, $1) }
            return box.value
        }
        requests.sessionInFolder = { _ in nil }
        XCTAssertEqual(ask("Done")?.1, true, "no hooks: it can't tell whose")
        requests.sessionInFolder = { _ in "s1" }
        requests.hasChanges = { _, _ in false }
        XCTAssertEqual(ask("Done")?.1, true, "nothing to review")
        requests.hasChanges = { _, _ in true }
        let asked = try XCTUnwrap(ask("Fixed the login race; tests pass.\nLook closely at Session.swift."))
        XCTAssertFalse(asked.1, asked.0)
        XCTAssertEqual(requests.request(forSession: "s1")?.summary, "Fixed the login race; tests pass.\nLook closely at Session.swift.")
        requests.clear(session: "s1")
        XCTAssertNil(requests.request(forSession: "s1"))
    }

    /// A session an agent started can be stopped from the activity list; others can't.
    func testOnlyAgentStartedSessionsCanBeStoppedFromTheList() throws {
        let root = try gitProject("stop")
        let context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        defer {
            for session in context.terminals.everySession() { context.terminals.removeSession(session) }
            ProjectContextRegistry.shared.release(projectRoot: root)
        }
        let starts = prepareStarts()
        _ = try XCTUnwrap(start(starts, root: root))
        let session = try XCTUnwrap(context.terminals.everySession().first { $0.customName == "Notes" })
        let item = ActivityCenter.Item(id: "term-\(session.id)", state: .working, title: "Fake", place: "stop · Notes", program: "sh", target: .terminal(project: root, session: session.id))
        XCTAssertTrue(ActivityCenter.shared.canStop(item))
        let row = ActivityRow(item: item, stateWidth: 80, canStop: true)
        row.hoverForTesting(true)
        XCTAssertEqual(row.actionsForTesting, ["Stop"])
        ActivityCenter.shared.stop(item)
        XCTAssertFalse(context.terminals.everySession().contains { $0.id == session.id }, "its tab closed")
        let other = ActivityCenter.Item(id: "x", state: .working, title: "Claude Code", place: "stop · tab", program: "claude", target: .terminal(project: root, session: UUID()))
        XCTAssertFalse(ActivityCenter.shared.canStop(other), "a session the person started isn't stopped from here")
    }

    // MARK: What's running (phase 3)

    /// The kernel's word on a process's listening ports: a socket this test opens is there.
    func testListeningPortsComeFromTheKernel() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThan(fd, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(fd, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let port = Int(UInt16(bigEndian: address.sin_port))
        XCTAssertTrue(ListeningPorts.tcp(of: getpid()).contains(port), "port \(port)")
        XCTAssertEqual(ListeningPorts.descendants(of: 1, parents: [2: 1, 3: 2, 4: 1, 5: 9]), [2, 4, 3])
    }

    /// The address a server printed, for one of its ports; 0.0.0.0 reads as localhost.
    func testTheAddressIsWhatTheServerPrinted() {
        typealias R = RunningServers
        XCTAssertEqual(R.url(in: "  VITE v6.0.0  ready\n  \u{279C}  Local:   http://localhost:5173/\n", ports: [5173, 24678]), "http://localhost:5173/")
        XCTAssertEqual(R.url(in: "Serving HTTP on 0.0.0.0 port 8000 (http://0.0.0.0:8000/) ...", ports: [8000]), "http://localhost:8000/")
        XCTAssertNil(R.url(in: "Local: http://localhost:3000", ports: [4000]), "not its port")
        let server = R.Server(session: UUID(), project: "/p", pid: 42, program: "vite", ports: [5173, 24678], url: "http://localhost:5173/")
        let text = R.text([server], tabTitle: { _ in "dev" }, startedBy: { _ in "Claude Code" })
        XCTAssertEqual(text, "- vite \u{00B7} http://localhost:5173/ \u{00B7} also 24678 \u{00B7} in the Terminal tab \u{201C}dev\u{201D} \u{00B7} pid 42 \u{00B7} started by Claude Code")
        XCTAssertEqual(R.text([], tabTitle: { _ in nil }, startedBy: { _ in nil }), "Nothing in this project is listening on a port.")
    }

    /// End to end: a server started in a Side terminal is found, under its project, with its port.
    func testAServerInASideTerminalIsFound() throws {
        let root = try gitProject("serve")
        let context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        defer {
            for session in context.terminals.everySession() { context.terminals.removeSession(session) }
            ProjectContextRegistry.shared.release(projectRoot: root)
        }
        let session = context.terminals.startAgentSession(directory: root.path, command: "/usr/bin/python3 -m http.server 0 --bind 127.0.0.1", label: "web")
        var found: [RunningServers.Server] = []
        let deadline = Date().addingTimeInterval(30)
        while found.isEmpty, Date() < deadline {
            var done = false
            RunningServers.shared.scan { done = true }
            waitUntil(5) { done }
            found = RunningServers.shared.servers(inProject: root).filter { $0.session == session.id }
            if found.isEmpty { waitUntil(0.5) { false } }
        }
        let server = try XCTUnwrap(found.first, "the server in the tab")
        XCTAssertFalse(server.ports.isEmpty)
        XCTAssertGreaterThan(server.pid, 0)
    }

    /// A server that stops while its tab stays open and out of sight is noted, with the line it
    /// left (not the shell's prompt after it), and the activity list says "Stopped"; one stopped
    /// in plain sight (^C, watching) says nothing.
    func testAServerThatStopsOutOfSightIsNoted() throws {
        XCTAssertEqual(RunningServers.lastLine(of: "Serving on 8000\nKeyboardInterrupt\n~/app \u{276F}\n\n", skippingPrompt: true), "KeyboardInterrupt")
        XCTAssertEqual(RunningServers.lastLine(of: "one\ntwo\n"), "two")

        let root = try gitProject("stopped")
        let context = ProjectContextRegistry.shared.acquire(projectRoot: root)
        let servers = RunningServers.shared
        let savedSight = servers.isInSight
        defer {
            servers.isInSight = savedSight
            for session in context.terminals.everySession() { context.terminals.removeSession(session) }
            servers.noteStopped(previous: [], next: [])
            ProjectContextRegistry.shared.release(projectRoot: root)
        }
        let session = context.terminals.startAgentSession(directory: root.path, command: "echo ready", label: "web")
        let server = RunningServers.Server(session: session.id, project: root.standardizedFileURL.path, pid: 4242, program: "vite", ports: [5173], url: "http://localhost:5173/")

        servers.isInSight = { _ in true }
        servers.noteStopped(previous: [server], next: [])
        XCTAssertTrue(servers.stopped.isEmpty, "stopped while watched: nothing to say")

        servers.isInSight = { _ in false }
        servers.noteStopped(previous: [server], next: [])
        let gone = try XCTUnwrap(servers.stopped.first)
        XCTAssertEqual(gone.program, "vite")
        XCTAssertEqual(gone.address, "http://localhost:5173/")
        ActivityCenter.shared.refresh()
        let item = try XCTUnwrap(ActivityCenter.shared.items.first { $0.id.hasPrefix("stopped-\(session.id)") })
        XCTAssertEqual(item.stateWord, "Stopped")
        XCTAssertTrue(item.reason.hasPrefix("http://localhost:5173/"))
        XCTAssertTrue(ActivityCenter.shared.canDismiss(item))

        servers.noteStopped(previous: [], next: [server])
        XCTAssertTrue(servers.stopped.isEmpty, "serving again: no longer stopped")
    }

    // MARK: Comments back to the agent (read_review)

    /// A comment on lines of an agent's change says which file and lines; one for a session
    /// outside Side's terminals is kept for the agent to collect with `read_review`, once.
    func testCommentsGoBackToTheAgent() throws {
        XCTAssertEqual(ReviewWorkspaceViewController.lineComment("Use the cached value", path: "Sources/Session.swift", lines: 40...52),
                       "About your change to Sources/Session.swift, lines 40\u{2013}52: Use the cached value")
        XCTAssertEqual(ReviewWorkspaceViewController.lineComment("Typo", path: "README.md", lines: 7...7), "About your change to README.md, line 7: Typo")

        let comments = ReviewComments.shared
        comments.resetForTesting()
        let requests = ReviewRequests.shared
        let saved = requests.sessionInFolder
        defer { requests.sessionInFolder = saved; comments.resetForTesting() }
        func read() -> (String, Bool)? {
            final class Box: @unchecked Sendable { var value: (String, Bool)? }
            let box = Box()
            comments.run(registration: .init(trackKey: "", root: folder, tracks: { [] })) { box.value = ($0, $1) }
            return box.value
        }
        requests.sessionInFolder = { _ in nil }
        XCTAssertEqual(read()?.1, true, "no hooks: it can't tell whose")
        requests.sessionInFolder = { _ in "s1" }
        XCTAssertEqual(read()?.0, "No review comments for you right now.")
        comments.add("About your change to A.swift, line 3: Rename this", forSession: "s1")
        comments.add("About your changes to B.swift: Add a test", forSession: "s1")
        comments.add("Not yours", forSession: "s2")
        let got = try XCTUnwrap(read())
        XCTAssertFalse(got.1)
        XCTAssertTrue(got.0.contains("Rename this") && got.0.contains("Add a test"))
        XCTAssertFalse(got.0.contains("Not yours"))
        XCTAssertEqual(read()?.0, "No review comments for you right now.", "delivered once")
    }

    /// Reviewing an agent's session, the Instruct popover offers a comment for it, as the default.
    func testTheInstructPopoverOffersACommentForTheSession() {
        let controller = InstructPopoverController(pointer: "@A.swift:3")
        controller.commentTarget = "Claude Code (Fix login)"
        controller.loadViewIfNeeded()
        XCTAssertEqual(controller.buttonsForTesting, ["Ask", "Change", "Comment"])
        XCTAssertEqual(controller.defaultButtonForTesting, "Comment")
        XCTAssertTrue(controller.view.fittingSize.width <= 381, "fits the popover")
        func labels(_ view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels) }
        XCTAssertTrue(labels(controller.view).contains("Comment goes to Claude Code (Fix login)"), "says who it goes to")
        let plain = InstructPopoverController(pointer: "@A.swift:3")
        plain.loadViewIfNeeded()
        XCTAssertEqual(plain.buttonsForTesting, ["Ask", "Change"])
        XCTAssertEqual(plain.defaultButtonForTesting, "Change")
    }

    /// An agent's own ports (Claude Code's, its MCP servers') aren't the project's servers; a dev
    /// server it started is (the owner, 2026-12-01: Claude sessions showed links to nothing).
    func testAnAgentsOwnPortsArentListedAsServers() {
        XCTAssertTrue(RunningServers.isAgentsOwn(program: "claude", arguments: ["claude", "--resume"]))
        XCTAssertTrue(RunningServers.isAgentsOwn(program: "node", arguments: ["node", "/x/node_modules/@playwright/mcp/cli.js"]))
        XCTAssertTrue(RunningServers.isAgentsOwn(program: "agy", arguments: ["agy"]))
        XCTAssertFalse(RunningServers.isAgentsOwn(program: "vite", arguments: ["node", "/x/node_modules/.bin/vite"]))
        XCTAssertFalse(RunningServers.isAgentsOwn(program: "http.server", arguments: ["python3", "-m", "http.server"]))
    }

    // MARK: Remote terminals (SIDE_RFC_AGENTS_ANYWHERE.md, E1)

    /// Hosts from ssh config: each named host once, patterns left out.
    func testRemoteHostsFromSSHConfig() {
        let config = """
        # mine
        Host pc pc-wsl
          HostName 100.64.0.2
        Host *.internal
        Host=server
        Host !bad
        Host pc
        """
        XCTAssertEqual(RemoteHosts.hosts(inSSHConfig: config).map(\.destination), ["pc", "pc-wsl", "server"])
    }

    /// The tailnet's machines: by MagicDNS name, online first, with their OS.
    func testRemoteHostsFromTailscale() throws {
        let status = #"{"Peer": {"a": {"DNSName": "gaming-pc.tail1234.ts.net.", "HostName": "gaming-pc", "OS": "windows", "Online": true, "TailscaleIPs": ["100.64.0.2"]},"b": {"DNSName": "", "HostName": "old-laptop", "OS": "linux", "Online": false, "TailscaleIPs": ["100.64.0.9"]}}}"#
        let hosts = RemoteHosts.hosts(inTailscaleStatus: Data(status.utf8))
        XCTAssertEqual(hosts.map(\.destination), ["gaming-pc.tail1234.ts.net", "100.64.0.9"])
        XCTAssertEqual(hosts.first?.name, "gaming-pc")
        XCTAssertEqual(hosts.first?.os, "windows")
        XCTAssertEqual(hosts.last?.online, false)
    }

    /// The tab runs ssh into a tmux session there (made or rejoined), with passthrough on; and
    /// says how to get tmux when it's missing. Quoted so a local shell passes it whole.
    func testARemoteTabRunsTmuxOnTheHost() throws {
        let command = RemoteHosts.command(for: "me@pc", session: "side-1a2b")
        XCTAssertTrue(command.hasPrefix("ssh -t me@pc '"), command)
        XCTAssertTrue(command.contains("tmux new-session -A -s side-1a2b"))
        XCTAssertTrue(command.contains("allow-passthrough on"))
        XCTAssertTrue(command.contains("sudo apt install tmux"))
        // The local shell hands ssh exactly one remote command: check with sh itself.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s\\n' " + command.dropFirst("ssh -t ".count)]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        let words = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.isEmpty }
        XCTAssertEqual(words.count, 2, "the host, then the remote command, whole: \(words)")
        XCTAssertTrue(words.last?.hasPrefix("if command -v tmux") == true)
    }
}

