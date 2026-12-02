import CryptoKit
import Foundation
import SideAgents

/// Everything scoped to one open project, shared by every window that has that project open:
/// `TrackStore`, `AgentSessionStore`, and `AgentRunnerManager` (so an agent conversation now
/// survives the window that started it closing, as long as another window keeps the project
/// open). Never constructed directly: always obtained from
/// `ProjectContextRegistry.acquire(projectRoot:)`, which is what guarantees at most one instance
/// per project no matter how many windows have it open.
@MainActor
final class ProjectContext {
    let projectRoot: URL
    let trackStore: TrackStore
    let sessionStore: AgentSessionStore
    /// Where Side keeps this project's own records (conversations, tracks): inside the git dir.
    let stateDirectory: URL
    lazy var runnerManager: AgentRunnerManager = {
        // Captured by value, not through `self` — the fallback root for when `self` has already
        // deallocated, which the closure below can't express as `self?.projectRoot` (Swift
        // requires an explicit, non-optional-chained `self` for stored-property access even
        // when the fallback only runs after confirming `self` is nil).
        let fallbackRoot = projectRoot
        let manager = AgentRunnerManager(
            sessionStore: sessionStore,
            projectPath: fallbackRoot.path,
            bridgeProvider: { [weak self] trackKey in self?.bridge(forTrackKey: trackKey) ?? .none },
            rootProvider: { [weak self] trackKey in self?.workingDirectory(forTrackKey: trackKey) ?? fallbackRoot },
            modeProvider: { [weak self] trackKey in self?.trackStore.mode(forTrackKey: trackKey) ?? .default },
            trackContextProvider: { [weak self] trackKey in self?.trackSummaries(currentTrackKey: trackKey) ?? [] }
        )
        // Outside agents (SIDE_RFC_BYO_HARNESS.md): the track says which; the login shell says
        // where — the same PATH lookup and spawn environment the language servers use.
        manager.agentProvider = { [weak self] trackKey in self?.trackStore.harness(forTrackKey: trackKey) }
        trackStore.hasHeronHistory = { [weak self] key in
            guard let store = self?.sessionStore else { return false }
            return !(store.session(forTrackKey: key)?.turns.isEmpty ?? true) || !store.archivedConversations(forTrackKey: key).isEmpty
        }
        manager.acpLaunchProvider = { agent in
            // UI checks run a stand-in for Claude Code, never the owner's real agent.
            if AppDelegate.isUITesting, agent.id == "claude-code", let standIn = ProcessInfo.processInfo.environment["SIDE_UIT_ACP"] {
                let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? ""
                return ACPLaunch(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [standIn, config], environment: ProcessInfo.processInfo.environment)
            }
            guard let executable = AgentAvailability.executable(for: agent) else { return nil }
            // The user's subscription (every key variable removed) or the key they gave Side for
            // this agent (Settings › Agents).
            let environment = agent.launchEnvironment(from: LanguageServerRegistry.environmentForSpawning())
            return ACPLaunch(executable: executable, arguments: agent.arguments, environment: environment, signIn: agent.signIn)
        }
        manager.acpTerminalHost = acpTerminals
        manager.agentOptionsProvider = { [weak self] trackKey in self?.trackStore.harnessOptions(forTrackKey: trackKey) ?? [:] }
        manager.agentOptionChanged = { [weak self] trackKey, id, value in self?.trackStore.setHarnessOption(id, value: value, forTrackKey: trackKey) }
        return manager
    }()

    /// Coordinator tracks' subtracks (multi-agent RFC, step 2). Held here; the manager points
    /// at it weakly.
    lazy var coordinator: TrackCoordinator = {
        let coordinator = TrackCoordinator(trackStore: trackStore, runnerManager: runnerManager, sessionStore: sessionStore)
        runnerManager.trackCoordinator = coordinator
        return coordinator
    }()

    /// Outside agents' terminals, as Run tabs of their own (harness RFC step 3a).
    lazy var acpTerminals = ACPTerminalBroker(terminals: terminals)

    /// Every terminal in the project, per track (RFC R2). Here rather than in a window so a
    /// running command outlives the window that started it, and so an agent on a track no
    /// window is showing still has a terminal to run in.
    lazy var terminals: TerminalSessionManager = {
        let fallbackRoot = projectRoot
        return TerminalSessionManager(projectRoot: fallbackRoot) { [weak self] trackKey in
            self?.workingDirectory(forTrackKey: trackKey) ?? fallbackRoot
        }
    }()

    /// Owned by `ProjectContextRegistry` — the number of windows currently holding this context.
    fileprivate var refCount = 0

    /// One entry per window showing this project — weakly held, since a window's lifetime is
    /// never this context's to manage. Backs `bridge(forTrackKey:)`.
    private var bridgeHosts: [ObjectIdentifier: WeakBridgeHost] = [:]

    fileprivate init(projectRoot: URL) {
        self.projectRoot = projectRoot
        // Resolved once, through git itself, rather than a bare `.git/side` string-append — the
        // common git dir is the same directory whether `projectRoot` is the main checkout or one
        // of its linked worktrees, which is what lets opening either resolve to the same ledger.
        // Falls back to the old scheme for a plain folder that isn't a git repo yet at all.
        //
        // Resolved through `GitLaunchProbe`, which answers this *and* the repo/branch questions
        // TrackStore used to ask for itself — six subprocesses collapsed into one, or zero when
        // a cached answer from a previous launch is available. A bare process spawn costs ~72ms
        // on a machine running endpoint security, so this was the bulk of Side's blocked first
        // frame; see GitLaunchProbe for the measurements.
        LaunchSignposts.begin("probeResolve")
        let cached = GitLaunchProbe.cached(projectRoot: projectRoot)
        let probe = cached ?? GitLaunchProbe.probe(projectRoot: projectRoot)
        LaunchSignposts.end("probeResolve")
        if cached == nil { GitLaunchProbe.cache(probe, projectRoot: projectRoot) }
        let stateDirectory = probe.commonGitDir.map { URL(fileURLWithPath: $0).appendingPathComponent("side") }
            ?? Self.plainFolderStateDirectory(for: projectRoot)
        // A plain folder whose history Side already keeps (phase 4): Changes and attribution use it.
        if probe.commonGitDir == nil { ShadowHistory.adoptIfKept(projectRoot) }
        self.stateDirectory = stateDirectory
        LaunchSignposts.begin("trackStoreInit")
        self.trackStore = TrackStore(projectRoot: projectRoot, stateDirectory: stateDirectory, probe: probe)
        LaunchSignposts.end("trackStoreInit")
        LaunchSignposts.begin("sessionStoreInit")
        self.sessionStore = AgentSessionStore(stateDirectory: stateDirectory)
        LaunchSignposts.end("sessionStoreInit")
        // A cache is a guess about a moving target: the user can switch branches, `git init` a
        // plain folder, or move a worktree between launches. So it is used to render *now* and
        // verified immediately after, off the main thread, with any disagreement corrected.
        // Being wrong costs one frame of a stale branch name, never a wrong decision — every
        // operation that acts on git state re-reads it at the time it acts.
        if cached != nil { verifyProbeInBackground(projectRoot: projectRoot, assumed: probe) }
    }

    /// Where Side keeps a folder's records when it isn't a repository: Application Support,
    /// never the folder. `.git/side` there made a `.git` folder of Side's own, which other tools
    /// take for a repository, and Agent now works in any folder (SIDE_RFC_AGENTS_ANYWHERE.md).
    /// Records an older Side left there move out, and the `.git` goes if they were all it held.
    nonisolated static func plainFolderStateDirectory(for projectRoot: URL) -> URL {
        let path = projectRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let directory = HookPaths.home.appendingPathComponent("Projects/\(projectRoot.lastPathComponent)-\(digest)", isDirectory: true)
        let fileManager = FileManager.default
        let strayGit = projectRoot.appendingPathComponent(".git", isDirectory: true)
        let legacy = strayGit.appendingPathComponent("side", isDirectory: true)
        if !fileManager.fileExists(atPath: directory.path), fileManager.fileExists(atPath: legacy.path) {
            try? fileManager.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fileManager.moveItem(at: legacy, to: directory)) != nil,
               (try? fileManager.contentsOfDirectory(atPath: strayGit.path))?.isEmpty == true {
                try? fileManager.removeItem(at: strayGit)
            }
        }
        return directory
    }

    private func verifyProbeInBackground(projectRoot: URL, assumed: GitLaunchProbe) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let actual = GitLaunchProbe.probe(projectRoot: projectRoot)
            guard actual != assumed else { return }
            GitLaunchProbe.cache(actual, projectRoot: projectRoot)
            DispatchQueue.main.async { self?.trackStore.applyProbe(actual) }
        }
    }

    /// Where a track's own agent tools/Run session should actually operate — its linked
    /// worktree if it has one, else this project's shared root (a track created before Phase C,
    /// or one that's never been materialized). Resolved fresh on every call rather than cached,
    /// so a track lazily materializing its worktree mid-session is picked up on the next tool
    /// call without any explicit invalidation.
    /// The project's tracks as the cross-track tools see them (RFC R4). Archived tracks are left
    /// out — they are no longer in flight, and the point is to know what might still collide.
    func trackSummaries(currentTrackKey: String) -> [AgentTrackSummary] {
        let tracks = trackStore.tracks.filter { $0.status != .archived }
        let defaultBranch = trackStore.defaultBranchName()
        return tracks.map { track in
            let base = track.parentTrackId.flatMap { parentId in tracks.first { $0.id == parentId }?.branchName } ?? defaultBranch
            return AgentTrackSummary(
                branchName: track.branchName, intent: track.intent, status: track.status.rawValue,
                baseRef: base, isCurrent: track.branchName == currentTrackKey, gitDirectory: projectRoot.path
            )
        }
    }

    func workingDirectory(forTrackKey trackKey: String) -> URL {
        guard let path = trackStore.tracks.first(where: { $0.branchName == trackKey })?.workingDirectoryPath else { return projectRoot }
        return URL(fileURLWithPath: path)
    }

    func registerBridgeHost(_ host: WorkspaceBridgeHost) {
        bridgeHosts[ObjectIdentifier(host)] = WeakBridgeHost(host)
    }

    func unregisterBridgeHost(_ host: WorkspaceBridgeHost) {
        bridgeHosts.removeValue(forKey: ObjectIdentifier(host))
    }

    /// The real bridge for editor access if some window is both key (frontmost/active) and
    /// currently showing this track, else the safe no-op fallbacks in `.none`. Only the key
    /// window is eligible for the editor-related fields — without that check, an agent running
    /// against a track shown in a background window could land its edit into a Make tab the user
    /// is actively looking at in a *different*, focused window. Commands need no window at all:
    /// they go to the project's own terminals.
    func bridge(forTrackKey trackKey: String) -> WorkspaceBridge {
        let editHost = bridgeHosts.values.compactMap(\.host).first { $0.isKeyWindow && ($0.bridgeTrackKey ?? "") == trackKey }
        let terminals = self.terminals
        return WorkspaceBridge(
            liveBufferProvider: { [weak editHost] url in editHost?.liveBufferContent(for: url) },
            applyEditIntoOpenTab: { [weak editHost] url, content in editHost?.applyApprovedEdit(url: url, newContent: content) ?? false },
            onRevealFileRequested: { [weak editHost] url in editHost?.revealAfterApply(url) },
            runShellCommand: { [weak terminals] command, timeout, completion in
                guard let terminals else { completion("The project was closed, so there's nowhere to run this command."); return }
                terminals.runAgentCommand(command, trackKey: trackKey, timeout: timeout, completion: completion)
            },
            interruptShellCommand: { [weak terminals] in
                terminals?.interruptAgentCommand(trackKey: trackKey)
            },
            agentTerminalIsOutsideWorktree: { [weak terminals] in
                terminals?.agentSessionIsOutsideWorktree(trackKey: trackKey) ?? false
            }
        )
    }

    fileprivate func teardownAllRunners() {
        runnerManager.teardownAll()
        terminals.teardownAll()
    }
}

private struct WeakBridgeHost {
    weak var host: WorkspaceBridgeHost?
    init(_ host: WorkspaceBridgeHost) { self.host = host }
}

/// App-level table of `ProjectContext`s, keyed by resolved project identity, refcounted by the
/// windows holding them. Before this existed, `ShellViewController.projectOpened` built its own
/// `TrackStore`/`AgentSessionStore` per window — opening the same project in two windows silently
/// produced two stores both reading and writing the same `tracks.json`/`think.json`, so a track
/// created in one window wouldn't show up in the other's ledger until the next full reconcile (or
/// could stomp it outright on the next save). Routing every window through this registry instead
/// means there is exactly one `TrackStore`/`AgentSessionStore` per project, however many windows
/// are looking at it.
@MainActor
final class ProjectContextRegistry {
    static let shared = ProjectContextRegistry()
    private init() {}

    private var contexts: [String: ProjectContext] = [:]

    /// Every terminal tab in every open project, background ones included.
    var everyTerminalSession: [TerminalSession] { contexts.values.flatMap { $0.terminals.everySession() } }

    /// The common git dir's own path when this resolves to a real repo — so opening the main
    /// checkout in one window and one of its linked worktrees in another still collapses to the
    /// same `ProjectContext`, same `TrackStore`, same ledger, per the plan's own verification
    /// bullet ("point Side at a worktree directory directly and confirm the same ledger
    /// appears"). Falls back to a plain resolved path for a folder that isn't a git repo yet.
    private func key(for projectRoot: URL) -> String {
        GitPaths.projectIdentity(for: projectRoot) ?? projectRoot.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Hands back the existing context for this project if another window already has it open
    /// (bumping its refcount), or creates a fresh one. Every call must be paired with
    /// `release(projectRoot:)` once the caller is done with this project — closing the window, or
    /// opening a different project in the same window.
    /// Every project some window currently has open. Used by Preferences, which isn't scoped to
    /// a project but still has to act on them (deleting conversation history).
    static func openContexts() -> [ProjectContext] {
        Array(shared.contexts.values)
    }

    func acquire(projectRoot: URL) -> ProjectContext {
        let key = key(for: projectRoot)
        if let existing = contexts[key] {
            existing.refCount += 1
            return existing
        }
        let context = ProjectContext(projectRoot: projectRoot)
        // Coordinator tracks' tools reach it through the runner manager, which holds it weakly.
        _ = context.coordinator
        context.refCount = 1
        contexts[key] = context
        return context
    }

    /// Drops one window's claim on this project's context. Once no window holds it, the context
    /// is discarded — safe to reconstruct from disk the next time anything reopens this project,
    /// same as today's per-window stores already were.
    func release(projectRoot: URL) {
        let key = key(for: projectRoot)
        guard let existing = contexts[key] else { return }
        existing.refCount -= 1
        if existing.refCount <= 0 {
            existing.teardownAllRunners()
            contexts.removeValue(forKey: key)
        }
    }
}

// MARK: Side's tools for agents in any terminal (SIDE_RFC_AGENTS_ANYWHERE.md, phase 2)

extension ProjectContextRegistry {
    /// What an agent in a terminal gets, by the folder it works in: the open project holding
    /// that folder (the deepest, for nested ones), on the track whose folder it's in, else the
    /// project's own; the folder alone when no open project holds it.
    static func toolRegistration(forFolder folder: String) -> SideToolServer.Registration {
        let path = URL(fileURLWithPath: folder).standardizedFileURL.path
        func holds(_ root: String) -> Bool { path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") }
        let context = openContexts()
            .filter { holds($0.projectRoot.standardizedFileURL.path) }
            .max { $0.projectRoot.path.count < $1.projectRoot.path.count }
        guard let context else { return .init(trackKey: "", root: URL(fileURLWithPath: path), tracks: { [] }) }
        let track = context.trackStore.tracks.first { track in
            track.workingDirectoryPath.map { holds(URL(fileURLWithPath: $0).standardizedFileURL.path) } ?? false
        }
        let key = track?.branchName ?? ""
        let projectRoot = context.projectRoot
        return .init(trackKey: key, root: context.workingDirectory(forTrackKey: key), tracks: {
            openContexts().first { $0.projectRoot == projectRoot }?.trackSummaries(currentTrackKey: key) ?? []
        })
    }

    // MARK: The app's tools (phase 2b)

    struct ToolRefusal: Error, Equatable {
        let message: String
    }

    /// The open project an agent's folder belongs to, if any.
    static func project(holding folder: URL) -> ProjectContext? {
        let path = folder.standardizedFileURL.path
        return openContexts()
            .filter { let root = $0.projectRoot.standardizedFileURL.path; return path == root || path.hasPrefix(root + "/") }
            .max { $0.projectRoot.path.count < $1.projectRoot.path.count }
    }

    /// Side's tools that need the app, offered to every agent beside Side's own.
    static func installAppTools() {
        SideToolServer.shared.setAppTools([
            .init(name: "list_sessions",
                  description: "The sessions in this project as Side sees them: each terminal's program (Claude Code, a dev server, a shell) and each agent, with its state (working, needs the person, finished, failed, idle), its branch, its folder and what it last said. Read-only. Use it to see what else is working here before you start something that might collide, or to find the session the person means."),
            .init(name: "open_file",
                  description: "Shows the person a file of this project in Side's editor, at a line if you give one. Use it when they ask to see something, or to point them at what you mean. It changes nothing in the file. Paths outside the project are refused.",
                  properties: [
                    "path": .object(["type": .string("string"), "description": .string("The file: relative to the folder you work in, or absolute inside the project.")]),
                    "line": .object(["type": .string("integer"), "description": .string("The line to show, counting from 1. Optional.")]),
                  ], required: ["path"]),
            .init(name: "list_running",
                  description: "What this project has running that listens on a port: dev servers, databases, anything started from Side's terminals, with where to reach it (the address it printed, else localhost and its port), its Terminal tab, its process, and who started it. Read-only. Check it before starting a server, so you don't start a second one or pick a port that's taken, and to find the one the person means before stopping anything."),
        ] + AgentStarts.tools) { name, input, registration, reply in
            if AgentStarts.tools.contains(where: { $0.name == name }) {
                AgentStarts.shared.run(name, input: input, registration: registration, reply: reply)
                return
            }
            let outcome = runAppTool(name, input: input, registration: registration)
            reply(outcome.text, outcome.isError)
        }
    }

    static func runAppTool(_ name: String, input: JSONValue, registration: SideToolServer.Registration) -> (text: String, isError: Bool) {
        let folder = registration.root ?? URL(fileURLWithPath: NSHomeDirectory())
        let context = project(holding: folder)
        switch name {
        case "list_sessions":
            guard let context else { return ("Side has no project open for this folder, so it knows of no sessions here.", false) }
            SessionRegistry.shared.refresh()
            return (sessionsText(SessionRegistry.shared.sessions, project: context.projectRoot), false)
        case "list_running":
            guard let context else { return ("Side has no project open for this folder, so it knows of nothing running here.", false) }
            let titles = Dictionary(uniqueKeysWithValues: context.terminals.everySession().map { ($0.id, $0.title) })
            return (RunningServers.text(RunningServers.shared.servers(inProject: context.projectRoot), tabTitle: { titles[$0] },
                                        startedBy: { AgentStarts.shared.startedBy(session: $0) }), false)
        case "open_file":
            guard let context else { return ("Side has no project open for this folder. Ask the person to open it in Side first.", true) }
            guard case .object(let object) = input, case .string(let path)? = object["path"] else { return ("open_file needs a path.", true) }
            let line: Int? = { if case .number(let value)? = object["line"], value >= 1 { return Int(value) }; return nil }()
            switch fileToOpen(path, workingIn: folder, project: context.projectRoot) {
            case .failure(let refusal): return (refusal.message, true)
            case .success(let url):
                AppDelegate.shared?.revealProject(context.projectRoot) { $0.revealFile(url, line: line) }
                return ("Shown in Side\u{2019}s editor: \(url.path)" + (line.map { ", line \($0)" } ?? "") + ".", false)
            }
        default:
            return ("Unknown tool.", true)
        }
    }

    /// One line per session of `project`, needs-you first; never another project's. What a
    /// program said is untrusted, quoted.
    static func sessionsText(_ sessions: [SessionRegistry.Session], project: URL) -> String {
        let root = project.standardizedFileURL.path
        let mine = sessions.filter { $0.project?.standardizedFileURL.path == root }.sorted { $0.state.rank < $1.state.rank }
        guard !mine.isEmpty else { return "No sessions in this project." }
        return mine.map { session in
            var parts = [session.title, session.program.map(ProgramMarks.displayName) ?? "shell", session.state.word]
            if let branch = session.checkout?.branch { parts.append("branch \(branch)") }
            if let cwd = session.cwd { parts.append("in \(cwd)") }
            if !session.message.isEmpty { parts.append("\u{201C}\(session.message)\u{201D}") }
            return "- " + parts.joined(separator: " \u{00B7} ")
        }.joined(separator: "\n")
    }

    /// The file an agent asked to show: relative to its folder or absolute, inside the project
    /// (after resolving ".." and links), and a file that's there.
    static func fileToOpen(_ path: String, workingIn folder: URL, project: URL) -> Result<URL, ToolRefusal> {
        let given = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path)
        let url = given.standardizedFileURL.resolvingSymlinksInPath()
        let root = project.standardizedFileURL.resolvingSymlinksInPath().path
        guard url.path.hasPrefix(root + "/") else { return .failure(.init(message: "\(path) isn\u{2019}t in this project, so Side won\u{2019}t open it.")) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return .failure(.init(message: "There\u{2019}s no file at \(path).")) }
        guard !isDirectory.boolValue else { return .failure(.init(message: "\(path) is a folder, not a file.")) }
        return .success(url)
    }

    /// Serves agents in any terminal while the person has Side's tools on (`ClaudeMCP`), and
    /// stops when they turn them off or Side quits.
    static func serveTerminalAgents(_ on: Bool) {
        let server = SideToolServer.shared
        installAppTools()
        if on {
            server.terminalResolver = { folder in toolRegistration(forFolder: folder) }
            // Off the main thread: listening can take a moment, and launch doesn't wait for it.
            let file = ClaudeMCP.endpointFile
            DispatchQueue.global(qos: .utility).async { server.startForTerminals(writingEndpointTo: file) }
        } else {
            server.stopForTerminals(endpointFile: ClaudeMCP.endpointFile)
        }
    }
}
