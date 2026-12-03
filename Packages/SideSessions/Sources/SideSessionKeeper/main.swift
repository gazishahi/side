import CKeeperSpawn
#if canImport(Darwin)
import Darwin
#else
#if canImport(Musl)
import Musl // the static keeper (scripts/build-keeper-linux.sh)
#else
import Glibc
#endif
#endif
import Foundation
import GhosttyVt
import SideSessionsKit

// A session keeper (docs/SIDE_RFC_SESSION_RESTORE.md): owns one terminal's PTY and child, and a
// headless libghostty-vt terminal fed every byte the child writes, so a client can detach and
// reattach to the same screen. One thread and one event loop (`Loop`): the PTY, the listening
// socket, the attached client, the child's exit, and SIGTERM.
//
// Usage: SideSessionKeeper --launch <path to LaunchSpec JSON>   (the file is read and deleted)
//        SideSessionKeeper --start          (a spec on the input; remote tabs, Remote.swift)
//        SideSessionKeeper --connect <id>   (the session over the input and output; the same)
//        SideSessionKeeper --recover        (a spec on the input: a session the host lost, started again; the same)
//        SideSessionKeeper --resume <path>  (a program to resume, typed into a recovered shell; Resume.swift)

setvbuf(stdout, nil, _IOLBF, 0)

let arguments = CommandLine.arguments
if arguments.dropFirst().first == "--start" { startFromInput() }
if arguments.dropFirst().first == "--recover" { recoverFromInput() }
if arguments.dropFirst().first == "--resume" {
    guard arguments.count > 2 else { fail("usage: SideSessionKeeper --resume <path>") }
    resumeProgram(from: arguments[2])
}
if arguments.dropFirst().first == "--connect" {
    guard arguments.count > 2 else { fail("usage: SideSessionKeeper --connect <id>") }
    relay(to: arguments[2])
}
guard let flag = arguments.firstIndex(of: "--launch"), arguments.indices.contains(flag + 1) else { fail("usage: SideSessionKeeper --launch <spec.json>") }
let launchURL = URL(fileURLWithPath: arguments[flag + 1])
guard let launched = (try? Data(contentsOf: launchURL)).flatMap({ try? JSONDecoder().decode(LaunchSpec.self, from: $0) }) else { fail("unreadable launch spec at \(launchURL.path)") }
spec = launched
try? FileManager.default.removeItem(at: launchURL)

signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)
signal(SIGTERM, SIG_IGN) // delivered through the loop instead

socketURL = SessionPaths.socket(spec.id)
recordURL = SessionPaths.record(spec.id)


// MARK: - Listening socket

unlink(socketURL.path)
#if canImport(Darwin)
let listener = socket(AF_UNIX, SOCK_STREAM, 0)
#else
let listener = socket(AF_UNIX, streamSocket, 0)
#endif
guard listener >= 0 else { fail("socket: \(errno)") }
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketURL.path.utf8)
guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { fail("socket path too long: \(socketURL.path)") }
withUnsafeMutableBytes(of: &address.sun_path) { raw in raw.copyBytes(from: pathBytes); raw[pathBytes.count] = 0 }
#if canImport(Darwin)
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
#endif
let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
guard bound == 0 else { fail("bind \(socketURL.path): \(String(cString: strerror(errno)))") }
chmod(socketURL.path, 0o600)
guard listen(listener, 4) == 0 else { fail("listen: \(errno)") }
setNonBlocking(listener)
_ = fcntl(listener, F_SETFD, FD_CLOEXEC)

// MARK: - The child, on its PTY

childPID = {
    let argv = [spec.executable] + spec.arguments
    var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    var cEnv: [UnsafeMutablePointer<CChar>?] = environmentWithResumeToken(spec.environment).map { strdup($0) } + [nil]
    defer { (cArgs + cEnv).forEach { free($0) } }
    return keeper_spawn(spec.executable, &cArgs, &cEnv, spec.directory, UInt16(spec.cols), UInt16(spec.rows), &master)
}()
guard childPID > 0 else { unlink(socketURL.path); fail("spawn \(spec.executable): \(String(cString: strerror(errno)))") }
// Blocking: the reader thread reads it, and the writer queue writes it.

// MARK: - The terminal

// After a restart: the session's last saved screen and scrollback first, then a line saying so,
// then the new program's output. A snapshot that won't read is a fresh terminal instead.
var made: GhosttyTerminal? = spec.restoreFrom.flatMap(restoredTerminal(from:))
if made != nil {
    ghostty_terminal_resize(made, UInt16(spec.cols), UInt16(spec.rows), 8, 16)
} else {
    guard ghostty_terminal_new(nil, &made, UInt16(spec.cols), UInt16(spec.rows)) == GHOSTTY_SUCCESS, made != nil else { fail("ghostty_terminal_new") }
}
terminal = made!
var scrollbackLines = spec.scrollbackLines
ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &scrollbackLines)
// The C API's 10,000-byte default overrides the line limit (about 390 rows at 200 columns).
ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, nil)
var clustering = GhosttyTerminalModeConfig()
clustering.mode = ghostty_mode_new(2027, false)
clustering.value = true
ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE, &clustering)
if spec.restoreFrom != nil {
    // The old screen, but none of the old program's input modes: the new one never asked for
    // them. Mouse reporting carried over typed every movement of the mouse into the new shell as
    // numbers that never stopped (the owner, 2026-11-05, after a restart). Off: mouse tracking
    // and its encodings, focus events, bracketed paste, application cursor keys and keypad, the
    // color-scheme reports, the kitty keyboard flags; the cursor shown.
    let reset = "\u{1b}[?1000l\u{1b}[?1001l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1004l\u{1b}[?1005l\u{1b}[?1006l\u{1b}[?1015l\u{1b}[?1016l"
        + "\u{1b}[?2004l\u{1b}[?1l\u{1b}>\u{1b}[?2031l\u{1b}[=0;1u\u{1b}[?25h"
    // Out of a full-screen program's alternate screen, if it was in one, then below what was
    // there, dimmed. Only then: leaving (1049l) also restores the cursor last saved (DECSC),
    // which for a plain shell is wherever an old prompt saved it, and the banner and new prompt
    // were written over the old screen (found by the terminal-engine session, 2026-11-12).
    func isOn(_ code: UInt16) -> Bool {
        var config = GhosttyTerminalModeConfig()
        config.mode = ghostty_mode_new(code, false)
        return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS && config.value
    }
    let leave = isOn(1049) ? "\u{1b}[?1049l" : isOn(1047) ? "\u{1b}[?1047l" : isOn(47) ? "\u{1b}[?47l" : ""
    let line = Array((leave + reset + "\u{1b}[0m" + (spec.banner.map { "\r\n\u{1b}[2m\($0)\u{1b}[0m\r\n" } ?? "")).utf8)
    line.withUnsafeBufferPointer { ghostty_terminal_vt_write(terminal, $0.baseAddress, $0.count) }
}

record = SessionRecord(id: spec.id, keeperPID: getpid(), childPID: childPID, tty: slaveName(master), executable: spec.executable, arguments: spec.arguments,
                           directory: spec.directory, client: spec.client, createdAt: Date(), lastOutputAt: Date())
writeRecord()

// MARK: - The loop

Loop.start()
// Before any thread starts: on Linux a signal is taken from a signalfd only if every thread
// blocks it, and a thread made earlier would receive SIGTERM itself, and ignore it. The child's
// exit too: without a pidfd it's SIGCHLD (`Loop.watchExit`).
Loop.watchSignal(SIGTERM)
Loop.watchSignal(SIGHUP)
Loop.watchExit(of: childPID)
registerTerminalCallbacks()
Loop.addWakeup(eventIdent)
Loop.addWakeup(readIdent)
startParser()


Loop.watchReads(listener)
// Timers 2 (the record's last-output time) and 3 (compression) are armed by output.
startReader()
log("session \(spec.id): \(spec.executable) as \(childPID)")

let readSize = 256 * 1024
let readBuffer = UnsafeMutableRawPointer.allocate(byteCount: readSize, alignment: 16)
while true {
    Loop.wait { event in
        switch event {
        case .readable(listener):
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            #if canImport(Darwin)
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return }
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #else
            guard keeper_peer_uid(fd) == Int(getuid()) else { close(fd); return }
            #endif
            enlargeSocketBuffers(fd)
            setNonBlocking(fd)
            // With a client already here, a newcomer waits as a candidate: it's answered, and it
            // takes over only if it attaches. Connecting alone never disturbs the session.
            if client >= 0 {
                if candidate >= 0 { close(candidate) }
                candidate = fd
                candidateDecoder = FrameDecoder()
            } else {
                client = fd
            }
            Loop.watchReads(fd)
        case .readable(candidate):
            let n = read(candidate, readBuffer, 64 * 1024)
            guard n > 0 else {
                if n == 0 || (errno != EAGAIN && errno != EINTR) { close(candidate); candidate = -1 }
                return
            }
            candidateDecoder.append(UnsafeRawBufferPointer(start: readBuffer, count: n))
            while candidate >= 0, let frame = candidateDecoder.next() {
                switch frame.kind {
                case .hello:
                    let hello = frame.decode(Hello.self)
                    candidateWantsEvents = hello?.events == true
                    let welcome = Frame(.welcome, json: Welcome(protocolVersion: SessionProtocol.version, build: build, record: record)).encoded
                    _ = welcome.withUnsafeBytes { write(candidate, $0.baseAddress!, $0.count) }
                    if let refusal = refusal(of: hello) { log("client let go: \(refusal)"); close(candidate); candidate = -1 }
                case .attach:
                    // The takeover: the attached client is told, then the candidate becomes it.
                    sendToClient(Frame(.replaced)); flushClient(); dropClient(why: "another client attached")
                    client = candidate
                    clientDecoder = candidateDecoder
                    clientWantsEvents = candidateWantsEvents
                    candidate = -1
                    handle(frame)
                    while client >= 0, let next = clientDecoder.next() { handle(next) }
                default:
                    break // nothing else counts before an attach
                }
            }
            if candidate >= 0, candidateDecoder.isCorrupt { close(candidate); candidate = -1 }
        case .readable(client):
            let n = read(client, readBuffer, 64 * 1024)
            if n > 0 {
                clientDecoder.append(UnsafeRawBufferPointer(start: readBuffer, count: n))
                while client >= 0, let frame = clientDecoder.next() { handle(frame) }
                if clientDecoder.isCorrupt { dropClient(why: "unreadable frames") }
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                dropClient(why: n == 0 ? "it hung up" : "read: \(String(cString: strerror(errno)))")
            }
        case .writable(client):
            flushClient()
        case .childExited:
            childExited()
        case .signal(SIGHUP):
            saveSnapshot(wait: true)
        case .signal:
            // Shutdown or logout: the screen saved for the restart, then go. The child gets its
            // own SIGTERM.
            log("SIGTERM")
            takeReads()
            saveSnapshot(wait: true)
            writeRecord()
            exit(0)
        case .woken(readIdent):
            takeReads()
        case .woken:
            handleEvents()
        case .timer(1):
            finish()
        case .timer(3):
            compressIfQuiet()
        case .timer(5):
            checkForTurnEnd()
        case .timer(4):
            snapshotTimerArmed = false
            saveSnapshot(wait: false)
        case .timer:
            recordTimerArmed = false
            pruneResumeRecords()
            if recordDirty { writeRecord() }
        default:
            break
        }
    }
}
