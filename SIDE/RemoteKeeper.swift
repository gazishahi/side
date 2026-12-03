import Foundation
import SideSessionsKit

/// Side's session keeper on another machine (docs/adr/0001-remote-terminals-run-sides-keeper.md):
/// installed over SSH, as VS Code installs its server, into `~/.side/bin/<version>/` there. Side.app
/// carries a static Linux keeper per architecture (scripts/build-keeper-linux.sh), xz-compressed,
/// with its version: the binary's own hash, so a host keeps each version Side has given it and a
/// running keeper's file is never replaced under it.
///
/// Everything goes through the system's `ssh`, so the person's config, keys, agent and jump hosts
/// apply. Never interactively: a host that needs a password or a confirmation gets tmux instead
/// (`RemoteHosts.command`), in a tab where ssh can ask.
enum RemoteKeeper {
    /// A keeper Side.app carries.
    struct Bundled: Equatable {
        /// As `uname -m` says it on Linux: aarch64 or x86_64.
        let arch: String
        let archive: URL
        let version: String

        /// Where it lives on a host, from the login directory.
        var remotePath: String { ".side/bin/\(version)/SideSessionKeeper" }
    }

    /// `Contents/Resources/LinuxKeeper/<arch>/`; nil when this build has none (one built without
    /// Docker, scripts/embed-session-keeper.sh).
    static func bundled(arch: String, resources: URL? = Bundle.main.resourceURL) -> Bundled? {
        guard let folder = resources?.appendingPathComponent("LinuxKeeper/\(arch)"),
              let version = try? String(contentsOf: folder.appendingPathComponent("version"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else { return nil }
        let archive = folder.appendingPathComponent("SideSessionKeeper.xz")
        guard FileManager.default.fileExists(atPath: archive.path) else { return nil }
        return Bundled(arch: arch, archive: archive, version: version)
    }

    // MARK: What the host has

    /// What one look at a host found.
    struct Host: Equatable {
        /// `uname -s`: Linux, Darwin, …
        let os: String
        /// `uname -m`, with macOS's and some kernels' "arm64" as Linux's "aarch64".
        let arch: String
        let hasXZ: Bool
        /// The keeper versions installed there.
        let versions: Set<String>
    }

    /// The probe, run by the login shell there, whatever it is: one line for `sh`, without the
    /// characters csh treats specially. Each answer is marked, since a login can print its own
    /// lines (a banner, a noisy profile).
    static let probeScript = "sh -c " + SessionKeepers.shellQuoted(
        "echo side-os $(uname -s); echo side-arch $(uname -m); "
        + "if command -v xz >/dev/null 2>&1; then echo side-xz; fi; "
        + "for k in \"$HOME\"/.side/bin/*/SideSessionKeeper; do if [ -x \"$k\" ]; then echo side-have \"$k\"; fi; done")

    static func host(fromProbe output: String) -> Host? {
        var os: String?, arch: String?, hasXZ = false, versions: Set<String> = []
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            switch parts.first {
            case "side-os": os = parts.count > 1 ? parts[1] : nil
            case "side-arch": arch = parts.count > 1 ? (parts[1] == "arm64" ? "aarch64" : parts[1]) : nil
            case "side-xz": hasXZ = true
            case "side-have":
                // …/.side/bin/<version>/SideSessionKeeper
                let components = parts.count > 1 ? parts[1].split(separator: "/") : []
                if components.count >= 2 { versions.insert(String(components[components.count - 2])) }
            default: break
            }
        }
        guard let os, let arch else { return nil }
        return Host(os: os, arch: arch, hasXZ: hasXZ, versions: versions)
    }

    /// Reads the keeper from stdin into its folder: unpacked (`compressed`) beside it, then
    /// renamed into place, so a keeper is never seen half written. `version` is a hash: hex only.
    static func installScript(version: String, compressed: Bool = true) -> String {
        let folder = "\"$HOME\"/.side/bin/\(version.filter(\.isHexDigit))"
        return "sh -c " + SessionKeepers.shellQuoted(
            "set -e; mkdir -p \(folder); t=\(folder)/.SideSessionKeeper.$$; trap 'rm -f \"$t\"' EXIT; "
            + "\(compressed ? "xz -dc" : "cat") > \"$t\"; chmod 755 \"$t\"; mv -f \"$t\" \(folder)/SideSessionKeeper; echo side-installed")
    }

    // MARK: Installing

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// ssh itself failed: unreachable, or it needed a password or a yes.
        case ssh(String)
        case unsupported(String)
        case install(String)

        var description: String {
            switch self {
            case .ssh(let message): "Couldn't reach it without asking: \(message)"
            case .unsupported(let why): why
            case .install(let message): "Couldn't install Side's keeper there: \(message)"
            }
        }
    }

    /// The keeper for `destination`, installed there if it wasn't: its path from the login
    /// directory. Blocks, for one ssh connection, or two to install: off the main thread.
    static func ensureInstalled(on destination: String, bundled: (String) -> Bundled? = { bundled(arch: $0) }) throws -> String {
        let probe = try ssh(destination, probeScript)
        guard let host = host(fromProbe: probe) else { throw Failure.ssh("it didn't answer as expected") }
        guard host.os == "Linux" else { throw Failure.unsupported("Side's keeper runs on Linux; this is \(host.os).") }
        guard let keeper = bundled(host.arch) else { throw Failure.unsupported("This Side has no keeper for \(host.arch).") }
        if host.versions.contains(keeper.version) { return keeper.remotePath }
        // A minimal system (a container, Debian's slim images, Alpine) has no xz: unpacked here
        // and sent whole, four times the bytes, once per version.
        var input = keeper.archive
        if !host.hasXZ {
            input = FileManager.default.temporaryDirectory.appendingPathComponent("SideSessionKeeper-\(keeper.arch)-\(keeper.version)")
            do { try (try Data(contentsOf: keeper.archive) as NSData).decompressed(using: .lzma).write(to: input) }
            catch { throw Failure.install("its keeper didn't unpack: \(error.localizedDescription)") }
        }
        defer { if input != keeper.archive { try? FileManager.default.removeItem(at: input) } }
        let output: String
        do { output = try ssh(destination, installScript(version: keeper.version, compressed: host.hasXZ), input: .file(input)) }
        catch Failure.ssh(let message) { throw Failure.install(message) }
        guard output.contains("side-installed") else { throw Failure.install("it didn't say it was done") }
        return keeper.remotePath
    }

    // MARK: Sessions there

    /// What a remote tab remembers: where, and once installed, the keeper there (its path from
    /// the login directory).
    struct Tab: Equatable {
        let destination: String
        var keeper: String?
    }

    /// Installs the keeper on a host, or says why not (`ensureInstalled`); tests set their own.
    nonisolated(unsafe) static var install: (String) throws -> String = { try ensureInstalled(on: $0) }

    /// A new session's spec, for the host to finish (`--start`, SideSessionKeeper/Remote.swift):
    /// its login shell, in its home, with its environment.
    static func spec(id: String = SessionPaths.newID(), cols: Int, rows: Int, client: [String: String]) -> LaunchSpec {
        LaunchSpec(id: id, executable: "", arguments: ["-l"], environment: ["TERM=xterm-256color", "COLORTERM=truecolor"],
                   directory: "", cols: cols, rows: rows, client: client)
    }

    /// Starts `spec`'s session with the keeper at `keeper` (`ensureInstalled`): its id. Blocks.
    static func start(_ spec: LaunchSpec, on destination: String, keeper: String) throws -> String {
        let output = try ssh(destination, "\(SessionKeepers.shellQuoted(keeper)) --start", input: .data(try JSONEncoder().encode(spec)))
        guard output.contains("side-started \(spec.id)") else { throw Failure.ssh("its keeper didn't start the session") }
        return spec.id
    }

    /// A session the host no longer has (`--connect` found none): started again there if it was
    /// lost rather than ended, as after the host restarted (`--recover`, SideSessionKeeper/Remote.swift).
    /// `spec` as for `start`. Blocks.
    static func recover(_ spec: LaunchSpec, on destination: String, keeper: String) throws -> RemoteRecovery {
        let output = try ssh(destination, "\(SessionKeepers.shellQuoted(keeper)) --recover", input: .data(try JSONEncoder().encode(spec)))
        guard let recovery = RemoteRecovery(output: output) else { throw Failure.ssh("its keeper didn't say what became of the session") }
        return recovery
    }

    /// The arguments for ssh to run `command` there, never asking. `--` so a destination can't be
    /// read as an option.
    static func sshArguments(_ destination: String, _ command: String) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15", "--", destination, command]
    }

    /// `ssh` path; tests set their own.
    nonisolated(unsafe) static var sshExecutable = URL(fileURLWithPath: "/usr/bin/ssh")

    enum Input { case none, file(URL), data(Data) }

    /// Runs `command` there and returns what it printed.
    static func ssh(_ destination: String, _ command: String, input: Input = .none) throws -> String {
        let process = Process()
        process.executableURL = sshExecutable
        process.arguments = sshArguments(destination, command)
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let inputPipe = Pipe()
        switch input {
        case .none: process.standardInput = FileHandle.nullDevice
        case .file(let url): process.standardInput = try FileHandle(forReadingFrom: url)
        case .data: process.standardInput = inputPipe
        }
        do { try process.run() } catch { throw Failure.ssh(error.localizedDescription) }
        if case .data(let data) = input {
            // Small (a spec): fits the pipe, so written before anything is read. An ssh that has
            // already given up is an error here (Side ignores SIGPIPE), and its own after.
            try? inputPipe.fileHandleForWriting.write(contentsOf: data)
            try? inputPipe.fileHandleForWriting.close()
        }
        // Both read to the end before waiting, so neither pipe fills and stalls ssh.
        final class Box: @unchecked Sendable { var data = Data() }
        let errorText = Box(), errorsRead = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { errorText.data = errors.fileHandleForReading.readDataToEndOfFile(); errorsRead.signal() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        errorsRead.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorText.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.ssh(message.isEmpty ? "ssh exited with \(process.terminationStatus)" : message)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
