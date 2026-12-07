#if canImport(Darwin)
import Darwin
#else
import Foundation
#if canImport(Musl)
import Musl // the static keeper (scripts/build-keeper-linux.sh)
#else
import Glibc
#endif
#endif

/// The program in a terminal's foreground: its process group's leader, as the kernel has it.
/// The keeper asks with its PTY; Side asks with the shell's PID, so a Terminal tab is named by
/// what's actually running there rather than by what was typed (the owner, 2026-11-04: a tab
/// running Claude Code was named "claOC", and once a message was sent, after the message).
public enum ForegroundProgram {
    #if os(Linux)
    /// `/proc/<pid>/stat`: the fields after the command's closing parenthesis are state, ppid,
    /// pgrp, session, tty_nr, tpgid.
    public static func group(ofShell shell: pid_t) -> pid_t? {
        guard shell > 0, let stat = try? String(contentsOfFile: "/proc/\(shell)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 5, let group = pid_t(fields[2]), let foreground = pid_t(fields[5]) else { return nil }
        guard foreground > 0, foreground != group else { return nil }
        return foreground
    }

    /// `/proc/<pid>/cmdline`: the arguments, each ended by a NUL.
    public static func arguments(of pid: pid_t) -> [String] {
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline") else { return [] }
        return untitled(data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) })
    }

    public static func directory(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/cwd")
    }
    #else
    /// The foreground group of the terminal `shell` is attached to, or nil when that's the shell
    /// itself (at its prompt) or the shell is gone.
    public static func group(ofShell shell: pid_t) -> pid_t? {
        guard shell > 0, let info = processInfo(shell) else { return nil }
        let group = info.kp_eproc.e_tpgid
        guard group > 0, group != info.kp_eproc.e_pgid else { return nil }
        return group
    }

    /// A process's arguments, the executable's name first, or empty when it can't be read.
    public static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        // argc, then the executable path, padding, then argc NUL-terminated arguments.
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < Int(argc), index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return untitled(arguments)
    }

    #endif

    /// A process that set its own title (npm's "npm run dev", Perl's `$0`) wrote it over its
    /// arguments: the kernel then has the title first, then blanks, padding, or the environment
    /// strings that followed (macOS). A first argument with a space that isn't a path to anything is
    /// such a title, and its words are all that's left of the command.
    public static func untitled(_ arguments: [String]) -> [String] {
        guard let first = arguments.first, first.contains(" "), access(first, F_OK) != 0 else { return arguments }
        return first.split(separator: " ").map(String.init)
    }

    /// The name people know a program by: `claude` for `/opt/homebrew/bin/claude`, and for
    /// one run by an interpreter (an npm-installed Claude Code is `node …/bin/claude`) its
    /// script's.
    public static func name(arguments: [String]) -> String? {
        guard let first = arguments.first.map(lastComponent), !first.isEmpty else { return nil }
        let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "ruby"]
        if interpreters.contains(first), let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            return lastComponent(script)
        }
        return first
    }

    #if canImport(Darwin)
    /// A process's working directory, as the kernel has it: where a program that moved itself
    /// (an agent into its own worktree) really is, which the shell's last report (OSC 7) can't
    /// say until its next prompt.
    public static func directory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    #endif

    /// The foreground program's name for the terminal `shell` is attached to.
    public static func name(ofShell shell: pid_t) -> String? {
        group(ofShell: shell).flatMap { name(arguments: arguments(of: $0)) }
    }

    private static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    #if canImport(Darwin)
    private static func processInfo(_ pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }
    #endif
}
