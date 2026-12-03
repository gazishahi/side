import Foundation
import SideAgents

/// Other machines a Terminal tab can open on (SIDE_RFC_AGENTS_ANYWHERE.md, part E1): the hosts
/// named in `~/.ssh/config`, and the machines on the person's tailnet when Tailscale is installed.
/// Side doesn't do networking of its own: a remote tab goes through the system's `ssh`. On a Linux
/// host it runs Side's own keeper there (RemoteKeeper, docs/adr/0001-remote-terminals-run-sides-keeper.md),
/// so it is the same kind of tab as a local one. Elsewhere it falls back to `ssh` in a local tab,
/// into tmux on the host (`command`), so what runs there still survives the connection dropping;
/// agents' signals (titles, the bell, OSC 7501) pass through tmux to Side.
enum RemoteHosts {
    struct Host: Equatable {
        /// What `ssh` is given: a config alias, a tailnet name, or `user@address`.
        let destination: String
        /// What the person sees: the alias, or the machine's name.
        let name: String
        let source: Source
        /// The tailnet's word on it (e.g. "linux", "windows"); nil from ssh config.
        var os: String? = nil
        var online: Bool = true

        enum Source: Equatable { case sshConfig, tailscale }
    }

    // MARK: Where hosts come from

    /// The named hosts in an ssh config: every name on a `Host` line that isn't a pattern
    /// (`*`, `?`, `!`), in order, once each.
    static func hosts(inSSHConfig text: String) -> [Host] {
        var seen: Set<String> = []
        var out: [Host] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count == 2, parts[0].lowercased() == "host" else { continue }
            for name in parts[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init) {
                guard !name.contains(where: { "*?!".contains($0) }), seen.insert(name).inserted else { continue }
                out.append(Host(destination: name, name: name, source: .sshConfig))
            }
        }
        return out
    }

    /// The other machines in `tailscale status --json`: by their MagicDNS name (or first address),
    /// with their OS and whether they're online.
    static func hosts(inTailscaleStatus data: Data) -> [Host] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peers = json["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.compactMap { peer -> Host? in
            let dns = (peer["DNSName"] as? String).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 } ?? ""
            let address = (peer["TailscaleIPs"] as? [String])?.first ?? ""
            let destination = dns.isEmpty ? address : dns
            guard !destination.isEmpty else { return nil }
            let name = (peer["HostName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? destination
            return Host(destination: destination, name: name, source: .tailscale,
                        os: (peer["OS"] as? String).flatMap { $0.isEmpty ? nil : $0 }, online: peer["Online"] as? Bool ?? true)
        }.sorted { ($0.online ? 0 : 1, $0.name.lowercased()) < ($1.online ? 0 : 1, $1.name.lowercased()) }
    }

    /// `~/.ssh/config`; tests set their own.
    nonisolated(unsafe) static var sshConfig: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh/config")

    /// The tailscale command, where the app or Homebrew puts it; nil when it isn't installed.
    static var tailscale: URL? {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        return candidates.map(URL.init(fileURLWithPath:)).first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Every host, ssh config's first, then the tailnet's not already named there. Runs
    /// `tailscale status`: off the main thread.
    static func available() -> [Host] {
        var found = (try? String(contentsOf: sshConfig, encoding: .utf8)).map { Self.hosts(inSSHConfig: $0) } ?? []
        if let tailscale, let data = run(tailscale, ["status", "--json"]) {
            let named = Set(found.map(\.destination))
            found += Self.hosts(inTailscaleStatus: data).filter { !named.contains($0.destination) && !named.contains($0.name) }
        }
        return found
    }

    private static func run(_ executable: URL, _ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    // MARK: The tab's command

    /// What a remote tab runs: ssh to the host, into tmux session `session` there (made, or
    /// rejoined), with passthrough and titles on so the agent's signals reach Side. Without tmux
    /// on the host, a login shell, after a line saying how to get the session to survive.
    static func command(for destination: String, session: String) -> String {
        let name = session.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let remote = "if command -v tmux >/dev/null 2>&1; then "
            + "exec tmux new-session -A -s \(name) \\; set-option -g allow-passthrough on \\; set-option -g set-titles on \\; set-option -g set-titles-string '#T'; "
            + "else echo 'tmux isn'\\''t installed on this machine, so this session ends when the connection does. To keep it: sudo apt install tmux (or brew install tmux)'; exec \"${SHELL:-/bin/sh}\" -l; fi"
        return "ssh -t \(SessionKeepers.shellQuoted(destination)) \(SessionKeepers.shellQuoted(remote))"
    }

    /// A tmux session name for a new remote tab: short and Side's own.
    static func newSessionName() -> String { "side-" + UUID().uuidString.prefix(8).lowercased() }
}
