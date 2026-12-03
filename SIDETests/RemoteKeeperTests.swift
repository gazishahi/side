import XCTest
import SideSessionsKit
@testable import Side

/// Installing Side's keeper on a host (SIDE/RemoteKeeper.swift), against a stand-in for ssh that
/// runs the scripts in a local sh, with its own home and a uname that says Linux.
final class RemoteKeeperTests: XCTestCase {
    private var root: URL!
    private var savedSSH: URL!

    override func setUpWithError() throws {
        // Sessions, and the keeper copy `SessionKeepers.keeperURL` makes, in a run directory of
        // the test's own, set before anything asks for it: asked first, the copy went into the
        // real one, and the next test's keeper ran from there. Short: a socket path must fit.
        setenv("SIDE_SESSIONS_DIR", "/tmp/rkt-\(UUID().uuidString.prefix(8))", 1)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-keeper-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        try script(bin.appendingPathComponent("uname"), "case $1 in -s) echo \"${FAKE_OS:-Linux}\";; -m) echo arm64;; esac")
        // Unpacking is checked against a real host; here the archive is the keeper as it is.
        try script(bin.appendingPathComponent("xz"), "exec cat")
        try script(root.appendingPathComponent("ssh"), """
            for a; do command=$a; done
            echo "$command" >> '\(root.path)/calls'
            HOME='\(root.path)/home' PATH='\(bin.path):/usr/bin:/bin' exec /bin/sh -c "$command"
            """)
        savedSSH = RemoteKeeper.sshExecutable
        RemoteKeeper.sshExecutable = root.appendingPathComponent("ssh")
    }

    override func tearDownWithError() throws {
        RemoteKeeper.sshExecutable = savedSSH
        try? FileManager.default.removeItem(at: root)
        for record in SessionPaths.records() { kill(record.childPID, SIGKILL); kill(record.keeperPID, SIGKILL) }
        try? FileManager.default.removeItem(at: SessionPaths.runDirectory)
        unsetenv("SIDE_SESSIONS_DIR")
    }

    private func script(_ url: URL, _ body: String) throws {
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func bundledKeeper(version: String = "3bb813057f0ffa20") throws -> RemoteKeeper.Bundled {
        let archive = root.appendingPathComponent("SideSessionKeeper.xz")
        try "#!/bin/sh\necho keeper\n".write(to: archive, atomically: true, encoding: .utf8)
        return RemoteKeeper.Bundled(arch: "aarch64", archive: archive, version: version)
    }

    private var calls: [String] {
        ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testTheProbeIgnoresALoginsOwnLinesAndNamesArmAsLinuxDoes() {
        let output = "Welcome to Ubuntu 24.04\nside-os Linux\nside-arch arm64\nside-xz\n"
            + "side-have /home/me/.side/bin/3bb813057f0ffa20/SideSessionKeeper\nside-have /home/me/.side/bin/0011/SideSessionKeeper\n"
        XCTAssertEqual(RemoteKeeper.host(fromProbe: output),
                       RemoteKeeper.Host(os: "Linux", arch: "aarch64", hasXZ: true, versions: ["3bb813057f0ffa20", "0011"]))
        XCTAssertNil(RemoteKeeper.host(fromProbe: "Permission denied\n"))
    }

    func testAHostWithoutTheKeeperGetsItOnceAndRunsIt() throws {
        let keeper = try bundledKeeper()
        let path = try RemoteKeeper.ensureInstalled(on: "pc") { $0 == "aarch64" ? keeper : nil }
        XCTAssertEqual(path, ".side/bin/3bb813057f0ffa20/SideSessionKeeper")
        let installed = root.appendingPathComponent("home").appendingPathComponent(path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.path))
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "#!/bin/sh\necho keeper\n")
        XCTAssertEqual(calls.count, 2, "a probe, then the install")
        // Nothing half written left beside it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), ["SideSessionKeeper"])

        // Already there: only the probe.
        XCTAssertEqual(try RemoteKeeper.ensureInstalled(on: "pc") { _ in keeper }, path)
        XCTAssertEqual(calls.count, 3)

        // A new version goes beside the old, which a running keeper may still be.
        let newer = try bundledKeeper(version: "4cc9")
        XCTAssertEqual(try RemoteKeeper.ensureInstalled(on: "pc") { _ in newer }, ".side/bin/4cc9/SideSessionKeeper")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.path))
    }

    func testAHostWithoutXZGetsTheKeeperUnpacked() throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("bin/xz"))
        let body = Data("#!/bin/sh\necho keeper\n".utf8)
        let archive = root.appendingPathComponent("real.xz")
        try (body as NSData).compressed(using: .lzma).write(to: archive)
        let keeper = RemoteKeeper.Bundled(arch: "aarch64", archive: archive, version: "5dd0")
        let path = try RemoteKeeper.ensureInstalled(on: "pc") { _ in keeper }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("home").appendingPathComponent(path)), body)
        XCTAssertTrue(calls.last?.contains("cat >") == true, "sent whole, not through xz")
    }

    func testAHostThatIsntLinuxIsLeftToTmux() throws {
        let keeper = try bundledKeeper()
        setenv("FAKE_OS", "Darwin", 1)
        XCTAssertThrowsError(try RemoteKeeper.ensureInstalled(on: "mac") { _ in keeper }) { error in
            XCTAssertEqual(error as? RemoteKeeper.Failure, .unsupported("Side's keeper runs on Linux; this is Darwin."))
        }
        unsetenv("FAKE_OS")
        XCTAssertThrowsError(try RemoteKeeper.ensureInstalled(on: "pc") { _ in nil }) { error in
            XCTAssertEqual(error as? RemoteKeeper.Failure, .unsupported("This Side has no keeper for aarch64."))
        }
    }

    func testAHostSshCantReachWithoutAskingSaysWhy() throws {
        try script(root.appendingPathComponent("ssh"), "echo 'me@pc: Permission denied (publickey,password).' >&2; exit 255")
        XCTAssertThrowsError(try RemoteKeeper.ensureInstalled(on: "pc") { _ in nil }) { error in
            XCTAssertEqual(error as? RemoteKeeper.Failure, .ssh("me@pc: Permission denied (publickey,password)."))
        }
    }

    /// The whole way, with this Mac's own keeper as the host's: a session started through ssh,
    /// reached through ssh's input and output, typed into, let go of, and still running.
    @MainActor
    func testARemoteSessionIsStartedAndReachedThroughSSH() throws {
        let keeper = try XCTUnwrap(SessionKeepers.keeperURL, "no keeper in the test host's bundle").path
        let id = try RemoteKeeper.start(RemoteKeeper.spec(cols: 80, rows: 24, client: ["project": "p"]), on: "pc", keeper: keeper)
        let link = try KeeperLink.connect(id, on: "pc", keeper: keeper)
        var text = ""
        link.onSnapshot = { text += String(decoding: $0, as: UTF8.self) }
        link.onOutput = { text += String(decoding: Array($0), as: UTF8.self) }
        link.attach(cols: 80, rows: 24, history: 1000)
        // Typed at the prompt: a starting zsh drops what came before it.
        XCTAssertTrue(waitUntil { text.contains("home") }, text)
        link.input(Array("echo remote-$((6*7)) in $PWD\r".utf8))
        XCTAssertTrue(waitUntil { text.contains("remote-42 in /") && text.contains("\(self.root.lastPathComponent)/home\r\n") }, text)
        XCTAssertEqual(link.record?.client["project"], "p", "the host's record comes back in the welcome")
        link.detach()
        XCTAssertTrue(waitUntil { link.remoteRelayEnded }, "ssh ends when the tab lets go")
        XCTAssertTrue(SessionPaths.records().contains { $0.id == id }, "the session goes on")
    }

    /// A Run tab on "pc" (this Mac, through the stand-in ssh): its shell runs in the host's
    /// keeper; a dropped connection says so and a key brings it back with its screen; closing
    /// the tab ends the session there.
    @MainActor
    func testARemoteTabRunsInTheHostsKeeperAndSurvivesADroppedConnection() throws {
        let keeper = try XCTUnwrap(SessionKeepers.keeperURL, "no keeper in the test host's bundle").path
        let (manager, session) = try remoteTab(install: { _ in keeper })
        defer { manager.teardownAll() }
        let vc = session.viewController
        let screen = { vc.terminalView.bufferText() }
        XCTAssertTrue(waitUntil { screen().contains("home %") || screen().contains("home $") }, screen())
        XCTAssertEqual(vc.remote?.keeper, keeper, "the host's keeper, for reconnecting")
        let id = try XCTUnwrap(vc.keeperID)
        vc.terminalView.send(text: "echo remote-$((6*7))\r")
        XCTAssertTrue(waitUntil { screen().contains("remote-42") }, screen())

        // The network drops: the host's end of ssh goes away.
        let relays = Process()
        relays.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        relays.arguments = ["-f", "connect \(id)"]
        try relays.run(); relays.waitUntilExit()
        XCTAssertTrue(waitUntil { screen().contains("Lost the connection to pc. Press a key to reconnect.") }, screen())
        XCTAssertTrue(vc.rejoinIfTaken())
        XCTAssertTrue(waitUntil { vc.terminalView.keeper != nil && screen().contains("remote-42") && !screen().contains("Lost the connection") }, screen())

        manager.removeSession(session)
        XCTAssertTrue(waitUntil { !SessionPaths.records().contains { $0.id == id } }, "closing the tab ends the session on the host")
    }

    /// A remembered remote tab whose session the host no longer has (it ended while Side was
    /// away): ended, not a connection to retry, and nothing started in its place.
    @MainActor
    func testARememberedRemoteTabWhoseSessionIsGoneSaysItEnded() throws {
        let keeper = try XCTUnwrap(SessionKeepers.keeperURL, "no keeper in the test host's bundle").path
        let (manager, session) = try remoteTab(remote: RemoteKeeper.Tab(destination: "pc", keeper: keeper)) { _ in keeper }
        defer { manager.teardownAll() }
        let screen = { session.viewController.terminalView.bufferText() }
        XCTAssertTrue(waitUntil { screen().contains("session ended unexpectedly") }, screen())
        XCTAssertFalse(screen().contains("Press a key to reconnect"))
        XCTAssertTrue(SessionPaths.records().isEmpty, "nothing started")
    }

    /// The host restarts under a remote tab: its keeper saves the screen and goes. Reconnecting
    /// finds no session, so it starts again there, below its old screen, and the command the
    /// program reported (OSC 7577) runs, through the host's keeper, as a Mac's does.
    @MainActor
    func testARemoteTabWhoseHostRestartedComesBackAndResumesItsProgram() throws {
        let keeper = try XCTUnwrap(SessionKeepers.keeperURL, "no keeper in the test host's bundle").path
        let (manager, session) = try remoteTab(install: { _ in keeper })
        defer { manager.teardownAll() }
        let vc = session.viewController
        let screen = { vc.terminalView.bufferText() }
        XCTAssertTrue(waitUntil { screen().contains("home %") || screen().contains("home $") }, screen())
        let id = try XCTUnwrap(vc.keeperID)
        // The shell reports how to resume: sh -c 'echo resumed-$((6*7)) in "$PWD"; sleep 30'.
        // `${$}`: in zsh, `$$:t` is `$$` with its tail taken.
        let argv = ["sh", "-c", "echo resumed-$((6*7)) in \"$PWD\"; sleep 30"].map { Data($0.utf8).base64EncodedString() }.joined(separator: ",")
        vc.terminalView.send(text: "echo before-$((6*7)); b=\"pid=${$}:time=$(date +%s):argv=\(argv)\"; "
                             + "printf '\\033]7577;%s:mac=%s\\007' \"$b\" \"$(printf '%s:%s' \"$b\" \"$OSC7577_TOKEN\" | shasum -a 256 | cut -c1-64)\"\r")
        XCTAssertTrue(waitUntil { screen().contains("before-42") && SessionPaths.records().first { $0.id == id }?.resume.isEmpty == false }, screen())

        // The host shuts down: its keeper saves the screen and goes, the shell with the machine.
        let old = try XCTUnwrap(SessionPaths.records().first { $0.id == id })
        kill(old.keeperPID, SIGTERM)
        XCTAssertTrue(waitUntil { kill(old.keeperPID, 0) != 0 })
        kill(old.childPID, SIGKILL)
        XCTAssertTrue(waitUntil { screen().contains("Lost the connection to pc. Press a key to reconnect.") }, screen())

        XCTAssertTrue(vc.rejoinIfTaken())
        XCTAssertTrue(waitUntil(20) { screen().contains("resumed-42 in /") && screen().contains("\(self.root.lastPathComponent)/home") }, screen())
        let text = screen()
        let order = ["before-42", SessionKeepers.restartBanner, "resumed-42 in"].compactMap { text.range(of: $0)?.lowerBound }
        XCTAssertEqual(order.count, 3, text)
        XCTAssertEqual(order, order.sorted(), "out of order:\n\(text)")
        XCTAssertNotEqual(SessionPaths.records().first { $0.id == id }?.keeperPID, old.keeperPID, "a new keeper, same session")
        XCTAssertFalse(FileManager.default.fileExists(atPath: SessionPaths.resume(id).path), "read once")
    }

    /// A host Side's keeper can't run on: the tab is a local shell running ssh into tmux, below a
    /// line saying why.
    @MainActor
    func testARemoteTabFallsBackToTmuxWhereTheKeeperCantRun() throws {
        let (manager, session) = try remoteTab(destination: "side-test.invalid") { _ in
            throw RemoteKeeper.Failure.unsupported("Side's keeper runs on Linux; this is Darwin.")
        }
        defer { manager.teardownAll() }
        let screen = { session.viewController.terminalView.bufferText() }
        XCTAssertTrue(waitUntil { screen().contains("so this tab uses tmux there") }, screen())
        XCTAssertNil(session.viewController.remote)
    }

    /// A started remote tab in a fresh run directory, with keepers on and `install` standing in
    /// for the real one.
    @MainActor
    private func remoteTab(destination: String = "pc", remote: RemoteKeeper.Tab? = nil,
                           install: @escaping (String) throws -> String) throws -> (TerminalSessionManager, TerminalSession) {
        SessionKeepers.enabledForTesting = true
        let savedInstall = RemoteKeeper.install
        RemoteKeeper.install = install
        addTeardownBlock {
            RemoteKeeper.install = savedInstall
            SessionKeepers.enabledForTesting = false
        }
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let manager = TerminalSessionManager(projectRoot: project) { _ in project }
        let session = manager.makeSession(forTrackKey: "t", remote: remote ?? RemoteKeeper.Tab(destination: destination))
        manager.setSessions([session], forTrackKey: "t")
        let vc = session.viewController
        vc.loadViewIfNeeded()
        vc.view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        vc.view.layoutSubtreeIfNeeded()
        vc.start()
        return (manager, session)
    }

    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    func testTheKeeperSideCarriesIsFoundInItsResources() throws {
        let folder = root.appendingPathComponent("Resources/LinuxKeeper/x86_64")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "3efc06608bc5a5fb\n".write(to: folder.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        XCTAssertNil(RemoteKeeper.bundled(arch: "x86_64", resources: root.appendingPathComponent("Resources")), "no archive yet")
        try Data().write(to: folder.appendingPathComponent("SideSessionKeeper.xz"))
        XCTAssertEqual(RemoteKeeper.bundled(arch: "x86_64", resources: root.appendingPathComponent("Resources"))?.version, "3efc06608bc5a5fb")
        XCTAssertNil(RemoteKeeper.bundled(arch: "aarch64", resources: root.appendingPathComponent("Resources")))
    }
}
