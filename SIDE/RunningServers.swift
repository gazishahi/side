import AppKit
import Darwin
import SideAgents
import SideSessionsKit

/// The listening TCP ports of processes, from the kernel (libproc): no `lsof`, nothing spawned.
enum ListeningPorts {
    /// Every process's parent, in one `sysctl`.
    static func parents() -> [pid_t: pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        // Room for processes started between the two calls.
        size += size / 8
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [:] }
        var result: [pid_t: pid_t] = [:]
        for proc in procs.prefix(size / stride) { result[proc.kp_proc.p_pid] = proc.kp_eproc.e_ppid }
        return result
    }

    /// The processes under `root` (not `root` itself), nearest first.
    static func descendants(of root: pid_t, parents: [pid_t: pid_t]) -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for (pid, parent) in parents { children[parent, default: []].append(pid) }
        var result: [pid_t] = []
        var queue = (children[root] ?? []).sorted()
        while !queue.isEmpty {
            let pid = queue.removeFirst()
            result.append(pid)
            queue += (children[pid] ?? []).sorted()
        }
        return result
    }

    /// The TCP ports `pid` listens on, ascending.
    static func tcp(of pid: pid_t) -> [Int] {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return [] }
        let fdStride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bufferSize) / fdStride)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bufferSize)
        guard filled > 0 else { return [] }
        var ports: Set<Int> = []
        for fd in fds.prefix(Int(filled) / fdStride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)))
            if port > 0 { ports.insert(port) }
        }
        return ports.sorted()
    }
}

/// What a project has running, and where (SIDE_RFC_AGENTS_ANYWHERE.md, phase 3, part F): the
/// processes under Side's terminals that listen on a port, with the address the server printed.
/// Checked when a terminal's processes change, and a few seconds after (a server binds late),
/// never on a timer.
@MainActor
final class RunningServers {
    static let shared = RunningServers()
    static let didChangeNotification = Notification.Name("SideRunningServersDidChange")

    struct Server: Equatable {
        let session: UUID
        let project: String
        let pid: pid_t
        let program: String
        /// Ascending; the main one first when the printed address names it.
        let ports: [Int]
        /// The address the server printed ("http://localhost:5173/"), when it did.
        let url: String?
        /// Where to reach it: what it printed, else `localhost:<port>`.
        var address: String { url ?? "localhost:\(ports[0])" }
    }

    private(set) var servers: [Server] = []

    /// A server an agent started for the project (a dev server Claude Code ran in the
    /// background): under the agent's own process, not a terminal's, so nothing showed it was
    /// running or on which port (the owner, 2026-12-08). Shown above the composer, with Stop.
    struct AgentServer: Equatable {
        let trackKey: String
        let project: String
        /// The agent's process it runs under.
        let agentPID: pid_t
        let pid: pid_t
        let program: String
        /// What it runs, as its arguments say ("python3 -m http.server 8765").
        let command: String
        let ports: [Int]
        var address: String { "localhost:\(ports[0])" }
    }

    private(set) var agentServers: [AgentServer] = []
    /// The kernel says when each agent server exits (no terminal tells, and no timer looks).
    private var exitWatches: [pid_t: DispatchSourceProcess] = [:]

    func agentServers(inProject project: URL, trackKey: String) -> [AgentServer] {
        let path = project.standardizedFileURL.path
        return agentServers.filter { $0.project == path && $0.trackKey == trackKey }
    }

    /// An agent ran something (a command started or ended): look as a terminal change does.
    func agentRan() { terminalsChanged() }

    /// Stops an agent's server: SIGTERM, as ^C would; its exit is seen and it leaves the list.
    func stop(_ server: AgentServer) {
        kill(server.pid, SIGTERM)
    }

    private func watchExits(of next: [AgentServer]) {
        let pids = Set(next.map(\.pid))
        for (pid, source) in exitWatches where !pids.contains(pid) {
            source.cancel()
            exitWatches[pid] = nil
        }
        for pid in pids where exitWatches[pid] == nil {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scan() } }
            source.resume()
            exitWatches[pid] = source
        }
    }

    /// A server that stopped while its tab stayed open and out of sight: the activity list says
    /// so, with the last line it printed, until dismissed or it serves again.
    struct Stopped: Equatable {
        let session: UUID
        let project: String
        let program: String
        let address: String
        let lastLine: String
        let at: Date
    }
    private(set) var stopped: [Stopped] = []
    /// Whether the person is looking at a tab: stopping one they're watching (^C) says nothing.
    var isInSight: (UUID) -> Bool = { id in NSApp.isActive && ShellViewController.frontmost?.isShowingTerminalSession(id) == true }
    private var observer: NSObjectProtocol?
    private var scheduled = false
    private var followUps: [DispatchWorkItem] = []

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: TerminalSessionManager.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminalsChanged() }
        }
        scan()
    }

    /// A terminal changed: look once the burst settles, and again a few seconds on.
    private func terminalsChanged() {
        if !scheduled {
            scheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.scan()
            }
        }
        followUps.forEach { $0.cancel() }
        followUps = [3.0, 10.0].map { delay in
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.scan() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    /// A port an agent opens for itself, not a server of the project's: the agent's own process
    /// (Claude Code listens for its IDE link and others), and the MCP servers it starts. Opened,
    /// they showed nothing (the owner, 2026-12-01). What an agent runs for the project, a dev
    /// server, is still listed.
    nonisolated static func isAgentsOwn(program: String, arguments: [String]) -> Bool {
        if SessionRegistry.agentPrograms.contains(program.lowercased()) { return true }
        return ([program] + arguments).contains { $0.lowercased().contains("mcp") }
    }

    /// Ports that are never what the person means by "running": Node's inspector.
    static let ignoredPorts: Set<Int> = [9229, 9230]

    /// Looks now: the kernel off the main thread, the screens on it.
    func scan(completion: (@MainActor @Sendable () -> Void)? = nil) {
        var shells: [(session: UUID, project: String, shell: pid_t)] = []
        var agents: [(trackKey: String, project: String, pid: pid_t)] = []
        for context in ProjectContextRegistry.openContexts() {
            for session in context.terminals.everySession() {
                guard let shell = session.viewController.shellProcessID else { continue }
                shells.append((session.id, context.projectRoot.standardizedFileURL.path, shell))
            }
            for (trackKey, runner) in context.runnerManager.existingRunners {
                guard let pid = (runner as? ACPHarness)?.agentProcessID else { continue }
                agents.append((trackKey, context.projectRoot.standardizedFileURL.path, pid))
            }
        }
        DispatchQueue.global(qos: .utility).async {
            let parents = ListeningPorts.parents()
            var foundForAgents: [AgentServer] = []
            for agent in agents {
                for pid in ListeningPorts.descendants(of: agent.pid, parents: parents) {
                    let ports = ListeningPorts.tcp(of: pid).filter { !Self.ignoredPorts.contains($0) }
                    guard !ports.isEmpty else { continue }
                    let arguments = ForegroundProgram.arguments(of: pid)
                    let program = ForegroundProgram.name(arguments: arguments) ?? "process \(pid)"
                    guard !Self.isAgentsOwn(program: program, arguments: arguments) else { continue }
                    let command = ([arguments.first.map { ($0 as NSString).lastPathComponent }].compactMap { $0 } + arguments.dropFirst()).joined(separator: " ")
                    foundForAgents.append(AgentServer(trackKey: agent.trackKey, project: agent.project, agentPID: agent.pid, pid: pid, program: program,
                                                      command: command.isEmpty ? program : command, ports: ports))
                }
            }
            var found: [(session: UUID, project: String, pid: pid_t, program: String, ports: [Int])] = []
            for shell in shells {
                for pid in ListeningPorts.descendants(of: shell.shell, parents: parents) {
                    let ports = ListeningPorts.tcp(of: pid).filter { !Self.ignoredPorts.contains($0) }
                    guard !ports.isEmpty else { continue }
                    let arguments = ForegroundProgram.arguments(of: pid)
                    let program = ForegroundProgram.name(arguments: arguments) ?? "process \(pid)"
                    guard !Self.isAgentsOwn(program: program, arguments: arguments) else { continue }
                    found.append((shell.session, shell.project, pid, program, ports))
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let screens = Dictionary(uniqueKeysWithValues: Set(found.map(\.session)).map { id in
                        (id, ProjectContextRegistry.openContexts().lazy.compactMap { $0.terminals.everySession().first { $0.id == id } }.first?.viewController.screenText() ?? "")
                    })
                    let next = found.map { entry -> Server in
                        let url = Self.url(in: screens[entry.session] ?? "", ports: entry.ports)
                        let main = url.flatMap(Self.port(of:))
                        let ports = main.map { [$0] + entry.ports.filter { $0 != main } } ?? entry.ports
                        return Server(session: entry.session, project: entry.project, pid: entry.pid, program: entry.program, ports: ports, url: url)
                    }
                    self.noteStopped(previous: self.servers, next: next)
                    self.watchExits(of: foundForAgents)
                    if next != self.servers || foundForAgents != self.agentServers {
                        self.servers = next
                        self.agentServers = foundForAgents
                        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
                    }
                    completion?()
                }
            }
        }
    }

    /// Servers gone since the last look, whose tabs are still there and out of sight, become
    /// `stopped`; one serving again, or whose tab closed, leaves it.
    func noteStopped(previous: [Server], next: [Server]) {
        let open = Set(ProjectContextRegistry.openContexts().flatMap { $0.terminals.everySession().map(\.id) })
        var stopped = self.stopped.filter { gone in open.contains(gone.session) && !next.contains { $0.session == gone.session && $0.program == gone.program } }
        for server in previous where !next.contains(where: { $0.session == server.session && $0.pid == server.pid }) {
            guard open.contains(server.session), !isInSight(server.session) else { continue }
            let vc = ProjectContextRegistry.openContexts().lazy.compactMap { $0.terminals.everySession().first { $0.id == server.session } }.first?.viewController
            // Back at its prompt, the shell's prompt is the last line: the server's is the one before.
            var line = Self.lastLine(of: vc?.screenText() ?? "", skippingPrompt: vc?.runningProgramName == nil)
            if let code = vc?.commandStatus.lastExitCode, code != 0 { line = line.isEmpty ? "exit \(code)" : "exit \(code) \u{00B7} \(line)" }
            stopped.removeAll { $0.session == server.session && $0.program == server.program }
            stopped.append(Stopped(session: server.session, project: server.project, program: server.program, address: server.address,
                                   lastLine: line, at: Date()))
        }
        if stopped != self.stopped {
            self.stopped = Array(stopped.suffix(10))
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// The last line with something on it, prompt lines included: what the person would see.
    static func lastLine(of screen: String, skippingPrompt: Bool = false) -> String {
        var lines = screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if skippingPrompt, lines.count > 1 { lines.removeLast() }
        return lines.last ?? ""
    }

    /// The server a tab runs, for its status row.
    func server(inSession id: UUID) -> Server? { servers.first { $0.session == id } }

    /// The last local address on the screen naming one of `ports` ("Local: http://localhost:5173/"),
    /// with 0.0.0.0 and [::] read as localhost.
    static func url(in text: String, ports: [Int]) -> String? {
        let pattern = #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]|\[::\]):(\d{2,5})(?:/[^\s\x1b"'<>]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range).filter { match in
            guard let portRange = Range(match.range(at: 1), in: text), let port = Int(text[portRange]) else { return false }
            return ports.contains(port)
        }
        guard let last = matches.last, let whole = Range(last.range, in: text) else { return nil }
        // Punctuation around it in a sentence ("(http://0.0.0.0:8000/) ...") isn't the address.
        var found = String(text[whole])
        while let end = found.last, ")]},.;:".contains(end) { found.removeLast() }
        return found
            .replacingOccurrences(of: "0.0.0.0", with: "localhost")
            .replacingOccurrences(of: "[::1]", with: "localhost")
            .replacingOccurrences(of: "[::]", with: "localhost")
    }

    static func port(of url: String) -> Int? {
        URLComponents(string: url)?.port
    }

    /// The servers of one project, for `list_running`.
    func servers(inProject project: URL) -> [Server] {
        let path = project.standardizedFileURL.path
        return servers.filter { $0.project == path }
    }

    /// `list_running`'s answer: one line per server, its tab and who started it.
    static func text(_ servers: [Server], tabTitle: (UUID) -> String?, startedBy: (UUID) -> String?) -> String {
        guard !servers.isEmpty else { return "Nothing in this project is listening on a port." }
        return servers.map { server in
            var parts = [server.program, server.address]
            if server.ports.count > 1 { parts.append("also " + server.ports.dropFirst().map(String.init).joined(separator: ", ")) }
            if let tab = tabTitle(server.session) { parts.append("in the Terminal tab \u{201C}\(tab)\u{201D}") }
            parts.append("pid \(server.pid)")
            if let by = startedBy(server.session) { parts.append("started by \(by)") }
            return "- " + parts.joined(separator: " \u{00B7} ")
        }.joined(separator: "\n")
    }
}
