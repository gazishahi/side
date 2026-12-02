import AppKit
import SideAgents

/// Agents starting agents (SIDE_RFC_AGENTS_ANYWHERE.md, phase 2c; decision 3): Side's
/// `start_session` tool. Automatically by default, within limits: each in its own worktree, at
/// most `limit` running per project, one level deep (a session an agent started can't start
/// more), each shown as "started by …". In a folder without git there's no worktree to keep it
/// apart, so Side asks the person first; it asks every time when they've chosen "Ask first".
@MainActor
final class AgentStarts {
    static let shared = AgentStarts()

    enum Policy: String, CaseIterable {
        case automatically, ask
        var title: String { self == .automatically ? "Automatically" : "Ask First" }
    }

    private static let policyKey = "side.agents-start-agents"
    nonisolated(unsafe) static var defaults: UserDefaults = ClaudeHooks.defaults
    static var policy: Policy {
        get { defaults.string(forKey: policyKey).flatMap(Policy.init(rawValue:)) ?? .automatically }
        set { defaults.set(newValue.rawValue, forKey: policyKey) }
    }

    /// At most this many sessions started by agents run at once in one project.
    var limit = 4

    /// The agents a session can be started with: their command, and how a prompt is passed.
    struct Agent {
        let name: String
        let binary: String
        let arguments: (String) -> [String]
    }
    var agents: [String: Agent] = [
        "claude": Agent(name: "Claude Code", binary: "claude") { [$0] },
        "codex": Agent(name: "Codex", binary: "codex") { [$0] },
        "antigravity": Agent(name: "Antigravity", binary: "agy") { ["-i", $0] },
    ]
    /// Finds an agent's executable; tests set their own.
    var resolve: (String) -> URL? = { LanguageServerRegistry.resolveExecutable(named: $0) }

    /// Asks the person whether to start it (title, what was asked, the project): the answer comes
    /// back through the callback. Tests set their own.
    var ask: (_ title: String, _ detail: String, _ project: URL, _ answer: @escaping (Bool) -> Void) -> Void = { title, detail, project, answer in
        AppDelegate.shared?.revealProject(project) { shell in
            guard let window = shell.view.window else { return answer(false) }
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = detail
            alert.addButton(withTitle: "Start")
            alert.addButton(withTitle: "Don\u{2019}t Start")
            NSApp.requestUserAttention(.informationalRequest)
            alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
        }
    }

    struct Started {
        let project: String
        let startedBy: String
    }
    /// The sessions agents started, by terminal session id.
    private(set) var started: [UUID: Started] = [:]

    /// Who started this terminal session, if an agent did.
    func startedBy(session id: UUID) -> String? { started[id]?.startedBy }

    /// How many sessions agents started still run in a project.
    func running(in context: ProjectContext) -> Int {
        let alive = Set(context.terminals.everySession().filter { $0.viewController.isAliveOrUnstarted }.map(\.id))
        let project = context.projectRoot.standardizedFileURL.path
        return started.filter { $0.value.project == project && alive.contains($0.key) }.count
    }

    static let tools: [SideToolServer.AppTool] = [
        .init(name: "start_session",
              description: "Starts another agent on a task, in its own Terminal tab in Side: by default in a new worktree and branch of its own, so it can't collide with your work or the person's. Use it to hand off a separate, well-defined piece of work you'd otherwise do after this one. Give it a complete prompt: it starts with none of your context. At most four started this way run at once in a project, and a session another agent started can't start more. Approving, committing and merging stay with the person.",
              properties: [
                "prompt": .object(["type": .string("string"), "description": .string("The task, complete: what to do, where, and how to know it's done.")]),
                "title": .object(["type": .string("string"), "description": .string("A short name for the session, shown on its tab and in the activity list.")]),
                "agent": .object(["type": .string("string"), "enum": .array([.string("claude"), .string("codex"), .string("antigravity")]), "description": .string("Which agent. Defaults to claude.")]),
                "isolated": .object(["type": .string("boolean"), "description": .string("In a new worktree and branch of its own (the default). False runs it in the project's own folder, which the person is asked about first.")]),
              ], required: ["prompt"]),
        ReviewRequests.tool,
        ReviewComments.tool,
    ]

    func run(_ name: String, input: JSONValue, registration: SideToolServer.Registration, reply: @escaping @Sendable (String, Bool) -> Void) {
        if name == "request_review" { return ReviewRequests.shared.run(input: input, registration: registration, reply: reply) }
        if name == "read_review" { return ReviewComments.shared.run(registration: registration, reply: reply) }
        guard case .object(let object) = input, case .string(let prompt)? = object["prompt"], !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return reply("start_session needs a prompt.", true)
        }
        if let by = registration.startedBy {
            return reply("This session was started by \(by), so it can\u{2019}t start more: agents start agents one level deep. Do the work here, or tell the person what else should be started.", true)
        }
        let folder = registration.root ?? URL(fileURLWithPath: NSHomeDirectory())
        guard let context = ProjectContextRegistry.project(holding: folder) else {
            return reply("Side has no project open for this folder, so it can\u{2019}t start a session here.", true)
        }
        guard running(in: context) < limit else {
            return reply("\(limit) sessions started by agents are already running in this project. Wait for one to finish, or ask the person.", true)
        }
        let agentId: String = { if case .string(let id)? = object["agent"] { return id }; return "claude" }()
        guard let agent = agents[agentId] else { return reply("Side doesn\u{2019}t know the agent \u{201C}\(agentId)\u{201D}. Use claude, codex or antigravity.", true) }
        guard resolve(agent.binary) != nil else { return reply("\(agent.name) (\(agent.binary)) isn\u{2019}t installed here.", true) }
        let title: String = {
            if case .string(let given)? = object["title"], !given.trimmingCharacters(in: .whitespaces).isEmpty { return given }
            let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
            return firstLine.count > 40 ? String(firstLine.prefix(39)) + "\u{2026}" : firstLine
        }()
        let wantsIsolation: Bool = { if case .bool(let value)? = object["isolated"] { return value }; return true }()
        let isRepo = context.trackStore.repoState != .notAGitRepo
        let isolated = wantsIsolation && isRepo
        let requester = Self.requesterName(folder: folder, project: context.projectRoot)

        let open: (_ directory: String, _ branch: String?) -> Void = { [weak self] directory, branch in
            guard let self else { return }
            let command = "SIDE_STARTED_BY=\(SessionKeepers.shellQuoted(requester)) "
                + ([agent.binary] + agent.arguments(prompt)).map(SessionKeepers.shellQuoted).joined(separator: " ")
            let session = context.terminals.startAgentSession(directory: directory, command: command, label: title)
            self.started[session.id] = Started(project: context.projectRoot.standardizedFileURL.path, startedBy: requester)
            let place = branch.map { "a new worktree on branch \($0) (\(directory))" } ?? directory
            reply("Started \(agent.name) in \(place): \u{201C}\(title)\u{201D}. It runs in its own Terminal tab in Side, and the person sees it in the activity list. Use list_sessions to follow it.", false)
        }
        let go = {
            guard isolated else { return open(context.projectRoot.path, nil) }
            // Called back on the main thread only (below), so `open` and the context never cross.
            nonisolated(unsafe) let open = open
            nonisolated(unsafe) let context = context
            context.trackStore.createTrack(intent: title, spawnedByCoordinator: true) { result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        switch result {
                        case .failure(let error):
                            reply("Side couldn\u{2019}t make a worktree for it: \(error.localizedDescription)", true)
                        case .success(let (track, _)):
                            open(context.workingDirectory(forTrackKey: track.branchName).path, track.branchName)
                        }
                    }
                }
            }
        }
        // In the project's own folder there's nothing keeping it apart from the person's work.
        guard Self.policy == .ask || !isolated else { return go() }
        let detail = (isolated ? "In a new worktree of its own." : "In the project\u{2019}s own folder, beside your work.")
            + "\n\n" + (prompt.count > 600 ? String(prompt.prefix(600)) + "\u{2026}" : prompt)
        ask("\(requester.prefix(1).uppercased() + requester.dropFirst()) wants to start \(agent.name): \u{201C}\(title)\u{201D}", detail, context.projectRoot) { allowed in
            allowed ? go() : reply("The person declined, so nothing was started.", false)
        }
    }

    /// The agent asking, as the person knows it: the agent session in its folder ("Claude Code
    /// (Fix login)"), else "an agent".
    static func requesterName(folder: URL, project: URL) -> String {
        let path = folder.standardizedFileURL.path
        let candidates = SessionRegistry.shared.sessions.filter { $0.isAgent && $0.project?.standardizedFileURL.path == project.standardizedFileURL.path && $0.cwd.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == path }
        guard let session = candidates.first(where: { if case .working = $0.state { return true }; return false }) ?? candidates.first else { return "an agent" }
        let program = session.program.map(ProgramMarks.displayName) ?? "An agent"
        return session.title == program ? program : "\(program) (\(session.title))"
    }

    /// Tests: forget what was started.
    func resetForTesting() { started = [:] }
}

/// An agent asking the person to review its work (SIDE_RFC_AGENTS_ANYWHERE.md, phase 2d):
/// `request_review(summary)`. Its session's row in the activity list says "Asks for review"
/// with the summary, Review there opens its entry in Changes, and the entry says so too. Asking
/// is all an agent can do: approving, committing and discarding stay the person's.
@MainActor
final class ReviewRequests {
    static let shared = ReviewRequests()
    static let didChangeNotification = Notification.Name("SideReviewRequestsDidChange")

    struct Request: Equatable {
        let summary: String
        let at: Date
    }
    /// By the agent's session id (its hooks').
    private(set) var requests: [String: Request] = [:]

    /// The agent session working in a folder, by its hooks: the latest still running there.
    var sessionInFolder: (URL) -> String? = { folder in
        let path = folder.standardizedFileURL.path
        return HookInbox.shared.sessions.sessions.values
            .filter { !$0.ended && $0.cwd.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == path }
            .max { $0.updatedAt < $1.updatedAt }?.id
    }
    /// Whether a session wrote anything there still to review.
    var hasChanges: (String, URL) -> Bool = { id, folder in Attribution.shared.hasLines(bySession: id, in: folder) }

    static let tool = SideToolServer.AppTool(
        name: "request_review",
        description: "Asks the person to review what you changed, with your summary: Side shows it in their activity list and on your entry in Changes, where they approve, commit or discard your work hunk by hunk. Use it when a piece of work is ready, instead of committing it yourself. Summarize what changed and why, what you verified (tests, a build), and anything they should look at closely.",
        properties: ["summary": .object(["type": .string("string"), "description": .string("What changed and why, what you checked, and what deserves a close look. Plain text.")])],
        required: ["summary"])

    func run(input: JSONValue, registration: SideToolServer.Registration, reply: @escaping @Sendable (String, Bool) -> Void) {
        guard case .object(let object) = input, case .string(let summary)? = object["summary"],
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return reply("request_review needs a summary.", true) }
        let folder = registration.root ?? URL(fileURLWithPath: NSHomeDirectory())
        guard let session = sessionInFolder(folder) else {
            return reply("Side can\u{2019}t tell which session this is: it learns that from Claude Code\u{2019}s session hooks (Settings \u{203A} Agents). Tell the person your work is ready instead.", true)
        }
        guard hasChanges(session, folder) else {
            return reply("Side sees no changes from this session left to review here.", true)
        }
        requests[session] = Request(summary: summary.trimmingCharacters(in: .whitespacesAndNewlines), at: Date())
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        reply("Asked. The person sees your summary in Side\u{2019}s activity list and on your entry in Changes. Don\u{2019}t commit this work yourself.", false)
    }

    func request(forSession id: String) -> Request? { requests[id] }

    /// The person opened it in Changes: dealt with.
    func clear(session id: String) {
        guard requests.removeValue(forKey: id) != nil else { return }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func resetForTesting() { requests = [:] }
}

/// The person's comments on an agent's changes, for a session Side can't type into (it runs in
/// a terminal outside Side): kept until the agent collects them with `read_review`
/// (SIDE_RFC_AGENTS_ANYWHERE.md, phase 2). A session in one of Side's tabs gets them typed in
/// at once instead (Changes' Ask for Changes and line comments).
@MainActor
final class ReviewComments {
    static let shared = ReviewComments()
    /// By the agent's session id (its hooks'), oldest first.
    private(set) var pending: [String: [String]] = [:]

    static let tool = SideToolServer.AppTool(
        name: "read_review",
        description: "The person's review comments on your changes, from Side's Changes: what to change, on which file and lines. Each comment is given once. Check it after you request_review, and before you call a piece of work done.")

    func add(_ comment: String, forSession id: String) {
        pending[id, default: []].append(comment)
    }

    func run(registration: SideToolServer.Registration, reply: @escaping @Sendable (String, Bool) -> Void) {
        let folder = registration.root ?? URL(fileURLWithPath: NSHomeDirectory())
        guard let session = ReviewRequests.shared.sessionInFolder(folder) else {
            return reply("Side can\u{2019}t tell which session this is: it learns that from Claude Code\u{2019}s session hooks (Settings \u{203A} Agents).", true)
        }
        guard let comments = pending.removeValue(forKey: session), !comments.isEmpty else { return reply("No review comments for you right now.", false) }
        reply("The person\u{2019}s review comments, oldest first:\n" + comments.map { "- " + $0 }.joined(separator: "\n"), false)
    }

    func resetForTesting() { pending = [:] }
}

