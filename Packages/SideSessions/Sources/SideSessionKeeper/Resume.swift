#if canImport(Darwin)
import Darwin
#else
#if canImport(Musl)
import Musl
#else
import Glibc
#endif
#endif
import Foundation
import SideSessionsKit

// OSC 7577, program resume (SideSessionsKit/ProgramResume.swift): the keeper's side.

/// The session's token, given to its first process; nil when the keeper runs as root, which
/// takes no reports (the spec's SHOULD NOT, without an opt-in Side doesn't have).
var resumeToken: String?
var resumeScanner = ProgramResumeScanner()
/// Each owner's last accepted report: an earlier one is ignored.
var resumeLastAccepted: [Int32: Int] = [:]
/// When an owner was first seen gone: its record goes a few seconds later, so a program that ends
/// just before the keeper does (a shutdown) still counts as running.
var resumeOwnerGoneSince: [Int32: Date] = [:]

/// The child's environment: the spec's, with a token of this session's own, never one inherited.
func environmentWithResumeToken(_ environment: [String]) -> [String] {
    let others = environment.filter { !$0.hasPrefix(ProgramResume.tokenVariable + "=") }
    guard getuid() != 0 else { resumeToken = nil; return others }
    let token = ProgramResume.newToken()
    resumeToken = token
    return others + ["\(ProgramResume.tokenVariable)=\(token)"]
}

/// Output, on the loop: any reports in it.
func scanForResumeReports(_ bytes: UnsafeRawBufferPointer) {
    guard resumeToken != nil else { return }
    resumeScanner.scan(bytes) { handleResumeReport($0) }
}

func handleResumeReport(_ body: [UInt8]) {
    guard let token = resumeToken else { return }
    let report = ProgramResume.evaluate(body, token: token, now: Int(Date().timeIntervalSince1970), lastAccepted: { resumeLastAccepted[$0] })
    switch report {
    case .ignored:
        return
    case .rejected(let owner):
        log("resume report refused\(owner.map { " (pid \($0))" } ?? "")")
        if let owner { forgetResume(of: owner) }
    case .clear(let owner, let time):
        resumeLastAccepted[owner] = time
        forgetResume(of: owner)
    case .resume(let owner, let time, let argv, let cwd):
        // From this session: the first process or one of its descendants, still running.
        guard let depth = depthInSession(owner), let start = processStart(owner) else {
            log("resume report refused: pid \(owner) isn't in this session")
            forgetResume(of: owner)
            return
        }
        resumeLastAccepted[owner] = time
        resumeOwnerGoneSince[owner] = nil
        let resume = ProgramResumeRecord(owner: owner, ownerStart: start, depth: depth, time: time, argv: argv,
                                         directory: cwd ?? ForegroundProgram.directory(of: owner), directoryReported: cwd != nil)
        record.resume.removeAll { $0.owner == owner }
        record.resume.append(resume)
        writeRecord() // each record saved as it's made
    }
}

func forgetResume(of owner: Int32) {
    let before = record.resume.count
    record.resume.removeAll { $0.owner == owner }
    if record.resume.count != before { writeRecord() }
}

/// Records whose owner has ended (or whose PID now belongs to another program) go, once it's
/// been gone a few seconds. Not at shutdown: a program ended by the same shutdown is resumed.
func pruneResumeRecords(now: Date = Date()) {
    var changed = false
    record.resume.removeAll { resume in
        if processStart(resume.owner) == resume.ownerStart { resumeOwnerGoneSince[resume.owner] = nil; return false }
        guard let since = resumeOwnerGoneSince[resume.owner] else { resumeOwnerGoneSince[resume.owner] = now; return false }
        guard now.timeIntervalSince(since) > 2 else { return false }
        resumeOwnerGoneSince[resume.owner] = nil
        changed = true
        return true
    }
    if changed { recordDirty = true }
}

/// 0 for the session's first process, 1 for its child, …; nil when `pid` isn't under it.
func depthInSession(_ pid: Int32) -> Int? {
    var current = pid
    for depth in 0..<64 {
        if current == childPID { return depth }
        guard let parent = parentPID(current), parent > 1 else { return nil }
        current = parent
    }
    return nil
}

#if canImport(Darwin)
private func processInfo(_ pid: Int32) -> kinfo_proc? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info
}

func parentPID(_ pid: Int32) -> Int32? { processInfo(pid).map { $0.kp_eproc.e_ppid } }

/// Microseconds since 1970.
func processStart(_ pid: Int32) -> UInt64? {
    guard let start = processInfo(pid)?.kp_proc.p_starttime else { return nil }
    return UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec)
}
#else
/// `/proc/<pid>/stat`'s fields after the command's closing parenthesis: state is the first.
private func statFields(_ pid: Int32) -> [Substring]? {
    guard pid > 0, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
          let close = stat.lastIndex(of: ")") else { return nil }
    return stat[stat.index(after: close)...].split(separator: " ")
}

func parentPID(_ pid: Int32) -> Int32? { statFields(pid).flatMap { $0.count > 1 ? Int32($0[1]) : nil } }

/// Clock ticks since boot (field 22).
func processStart(_ pid: Int32) -> UInt64? { statFields(pid).flatMap { $0.count > 19 ? UInt64($0[19]) : nil } }
#endif

// MARK: - --resume

/// `--resume <file>`, typed by Side into a recovered session's shell: the program in the file
/// (`ProgramResumeLaunch`), run in place of this process, with its arguments exactly as reported:
/// none of them ever passes through the shell. A bare name is found on this shell's PATH, so it's
/// the program, never an alias, function or builtin of the same name.
func resumeProgram(from path: String) -> Never {
    let url = URL(fileURLWithPath: path)
    let data = try? Data(contentsOf: url)
    try? FileManager.default.removeItem(at: url) // once: a resume that fails isn't tried again
    guard let data, let launch = try? JSONDecoder().decode(ProgramResumeLaunch.self, from: data),
          let program = launch.argv.first, !program.isEmpty else { fail("nothing to resume in \(path)") }
    if let directory = launch.directory, chdir(directory) != 0, launch.directoryRequired {
        fail("not resuming \(program): \(directory) is gone")
    }
    let executable: String
    if program.hasPrefix("/") {
        executable = program
    } else {
        let path = ProcessInfo.processInfo.environment["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin"
        guard let found = path.split(separator: ":").map({ "\($0.isEmpty ? "." : $0)/\(program)" }).first(where: isExecutableFile) else {
            fail("not resuming \(program): not found on PATH")
        }
        executable = found
    }
    var arguments: [UnsafeMutablePointer<CChar>?] = launch.argv.map { strdup($0) } + [nil]
    execv(executable, &arguments)
    fail("not resuming \(program): \(String(cString: strerror(errno)))")
}

private func isExecutableFile(_ path: String) -> Bool {
    var info = stat()
    return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
}
