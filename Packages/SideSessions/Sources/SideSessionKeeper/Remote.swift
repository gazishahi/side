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

// A remote tab's two commands (docs/adr/0001-remote-terminals-run-sides-keeper.md). Over ssh
// there is no socket to reach, only a command's input and output: Side runs these through ssh.

/// `--start`: a session from the spec on the input, its keeper detached as on the Mac, then
/// `side-started <id>` on the output. What only the host knows comes from the login ssh made:
/// an empty executable is its shell, an empty directory its home, and the environment is its
/// own beneath the spec's (without the `SSH_` variables of a connection that's about to end).
func startFromInput() -> Never {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard var spec = try? JSONDecoder().decode(LaunchSpec.self, from: input) else { fail("unreadable launch spec on the input") }
    let host = ProcessInfo.processInfo.environment
    if spec.executable.isEmpty { spec.executable = host["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/sh" }
    if spec.directory.isEmpty { spec.directory = host["HOME"] ?? "/" }
    let given = Set(spec.environment.map { String($0.prefix { $0 != "=" }) })
    spec.environment = host.filter { !$0.key.hasPrefix("SSH_") && !given.contains($0.key) }
        .map { "\($0.key)=\($0.value)" }.sorted() + spec.environment
    guard let keeper = Bundle.main.executableURL else { fail("can't tell where this keeper is") }
    do { try KeeperLauncher.launch(spec, keeper: keeper) } catch { fail("\(error)") }
    print("side-started \(spec.id)")
    exit(0)
}

/// `--connect <id>`: the session's socket and this command's input and output, joined until
/// either ends. The input ending is the client letting go: the keeper is told (half-closed), hangs
/// up, and this ends with the session still running.
func relay(to id: String) -> Never {
    signal(SIGPIPE, SIG_IGN)
    let connection: SessionConnection
    do { connection = try SessionConnection.connect(to: SessionPaths.socket(id)) } catch { fail("no session \(id): \(error)") }
    let socket = connection.fd
    let size = 256 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    func writeAll(_ fd: Int32, _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = write(fd, buffer + offset, count - offset)
            if n > 0 { offset += n } else if n < 0, errno == EINTR { continue } else { return false }
        }
        return true
    }
    var watched = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0), pollfd(fd: socket, events: Int16(POLLIN), revents: 0)]
    while true {
        if poll(&watched, 2, -1) < 0 {
            if errno == EINTR { continue }
            fail("poll: \(errno)")
        }
        if watched[0].revents != 0 {
            let n = read(STDIN_FILENO, buffer, size)
            if n > 0 {
                if !writeAll(socket, n) { exit(0) }
            } else if n == 0 || errno != EINTR {
                shutdown(socket, Int32(SHUT_WR))
                watched[0].fd = -1 // poll skips it
            }
        }
        if watched[1].revents != 0 {
            let n = read(socket, buffer, size)
            if n > 0 {
                if !writeAll(STDOUT_FILENO, n) { exit(0) }
            } else if n == 0 || errno != EINTR {
                exit(0)
            }
        }
    }
}
