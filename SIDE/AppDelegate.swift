import AppKit
import SideSessionsKit
import SideAgents
import os.signpost

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// Set once in `applicationDidFinishLaunching` — lets `ShellViewController` (one per window,
    /// no reference to its siblings) ask for a dock-badge refresh without `AppDelegate` having
    /// to reach back into every window's Tracks state itself.
    static private(set) var shared: AppDelegate?

    private var windows: [NSWindow] = []
    /// Purely for tests and instrumentation to observe that the deferred restore ran.
    private(set) var didFinishRestoring = false
    private var preferencesWindow: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A run under test keeps its terminals out of the person's own (SessionKeepers.testRunDirectory);
        // set before anything reads SessionPaths.runDirectory, and inherited by keepers and helpers.
        if let run = SessionKeepers.testRunDirectory(bundleID: Bundle.main.bundleIdentifier ?? "", underTest: HookPaths.isUnderTest,
                                                     environment: ProcessInfo.processInfo.environment) {
            setenv("SIDE_SESSIONS_DIR", run.path, 1)
        }
        // Under XCTest, the shells tests start read none of the person's startup files: Side's
        // zsh wrapper takes them from ZDOTDIR, here a folder of empty ones (with none at all,
        // zsh runs its new-user setup). A test shell ended mid `pyenv rehash` (the owner's
        // .zshrc) left pyenv's lock behind, and every zsh after waited a minute (2026-11-12).
        if HookPaths.isUnderTest, !UserDefaults.standard.bool(forKey: "SideUITesting") {
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("SideTestZDOTDIR", isDirectory: true)
            try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
                FileManager.default.createFile(atPath: empty.appendingPathComponent(name).path, contents: Data())
            }
            setenv("ZDOTDIR", empty.path, 1)
        }
        // Every pipe write goes through `PipeWriting`, which turns a vanished reader into an
        // error for that descriptor; this is the backstop for any write that doesn't. A child
        // exiting must never end Side (2026-09-30 audit, H1).
        signal(SIGPIPE, SIG_IGN)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Side's tools for agents in any terminal, when the person has them on.
        ProjectContextRegistry.serveTerminalAgents(ClaudeMCP.isRegistered)
        Self.shared = self
        TextScaleFollower.start()
        SystemNotifier.shared.start()
        DiskSpace.shared.start()
        // This run is unfinished until a normal quit; the next launch offers a crash only then.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !Self.isUITesting { CrashReports.runStarted() }
        // Which agents are installed, off the main thread: the default agent new tracks take.
        if DefaultAgent.detects { AgentAvailability.refresh {} }
        // Persistence failures used to be swallowed by `try?` — a full disk or a revoked
        // permission lost the user's tracks and conversations without a word. They arrive here
        // now and get said out loud, once per file.
        NotificationCenter.default.addObserver(
            self, selector: #selector(persistenceFailed(_:)),
            name: PersistenceFailureReporter.failureNotification, object: nil
        )
        LaunchSignposts.begin("firstFrame")
        LaunchSignposts.begin("makeWindow")
        let window = makeWindow()
        LaunchSignposts.end("makeWindow")
        windows.append(window)
        window.center()
        LaunchSignposts.begin("orderFront")
        window.makeKeyAndOrderFront(nil)
        LaunchSignposts.end("orderFront")
        LaunchSignposts.begin("activate")
        NSApp.activate(ignoringOtherApps: true)
        LaunchSignposts.end("activate")

        // UI tests launch with `-SideUITesting YES` (which lands in UserDefaults' argument
        // domain). Restoring the developer's real last project would make a test run poke at
        // their working tree — and make the tests depend on whatever was open last.
        guard !Self.isUITesting else {
            LaunchSignposts.end("firstFrame")
            LaunchSignposts.reportProcessStart()
            // A test that needs a project passes its own throwaway one — without it the stages
            // are empty shells, and "the terminal is in the AX tree" is unfalsifiable.
            // Tracks a UI test creates put their worktrees somewhere temporary, not in the
            // person's Application Support.
            GitPaths.worktreesSupportDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("SideUITests", isDirectory: true)
            let volatileSuite = "side.uitesting.volatile" + Self.uiTestingChannelSuffix
            let volatile = UserDefaults(suiteName: volatileSuite) ?? .standard
            volatile.removePersistentDomain(forName: volatileSuite)
            HeronDefaults.store = volatile
            ClaudeHooks.defaults = volatile
            SessionSwitcherOverlay.offerDefaults = volatile
            GitLaunchProbe.defaults = volatile
            ProjectRules.defaults = volatile
            MakeWorkspaceViewController.preferences = volatile
            StagePins.defaults = volatile
            ProjectSpaces.defaults = volatile
            Shortcuts.defaults = volatile
            LanguageSettings.defaults = volatile
            DS.Surfaces.defaults = volatile
            ReviewViewedStore.shared = ReviewViewedStore(defaults: volatile)
            DispatchQueue.main.async { [weak self] in
                (window.contentViewController as? ShellViewController)?.presentFirstRunIfNeeded()
                // Nothing to restore here, and done: a side:// link (a notification's click)
                // waits for this, and under UI testing it never came, so the link was dropped.
                self?.didFinishRestoring = true
            }
            // Measurement scripts drive Make directly (opening through the UI with synthetic
            // events proved unreliable): "open <path>" and "close-all", UI testing only.
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("side.uitesting.command" + Self.uiTestingChannelSuffix), object: nil, queue: .main) { note in
                guard let command = note.object as? String else { return }
                MainActor.assumeIsolated {
                    guard let shell = window.contentViewController as? ShellViewController else { return }
                    if command.hasPrefix("open ") { shell.revealFile(URL(fileURLWithPath: String(command.dropFirst(5)))) }
                    if command == "close-all" { shell.closeAllMakeTabsForTesting() }
                    if command == "run-close-tab" { shell.closeActiveRunTabForTesting() }
                    if command == "run-new-tab" { shell.runNewTabForTesting() }
                    if command.hasPrefix("tab-click-title "), let index = Int(command.dropFirst(16)) { shell.clickTabTitleForTesting(index) }
                    // "tab-x 2": a click on the third tab's X, in Editor or Terminal, whichever shows.
                    if command.hasPrefix("tab-x "), let index = Int(command.dropFirst(6)) { shell.clickTabCloseForTesting(index) }
                    if command == "tab-solo-hover" { shell.hoverSoloTabForTesting() }
                    if command == "duplicate-dump" { FileHandle.standardError.write(Data("[duplicate] \(shell.duplicateNoticeForTesting)\n".utf8)) }
                    if command == "duplicate-end" { shell.endDuplicateForTesting() }
                    // "disk 3200000000": free space as if the disk had that much; "disk real" goes back.
                    if command.hasPrefix("disk ") { DiskSpace.shared.setForTesting(bytes: Int64(command.dropFirst(5))) }
                    if command == "disk-hover" { shell.diskPillForTesting?.view.setHovered(true) }
                    if command == "floating-dump" { FileHandle.standardError.write(Data("[floating] \(shell.floatingStateForTesting)\n".utf8)) }
                    if command == "tabs-dump" {
                        FileHandle.standardError.write(Data("[tabs] \(shell.tabsDumpForTesting)\n".utf8))
                    }
                    if command == "activity-open" { shell.activityPillForTesting?.clickForTesting() }
                    if command.hasPrefix("project-switch ") { shell.switchProject(to: URL(fileURLWithPath: String(command.dropFirst(15)))) }
                    if command.hasPrefix("project-step ") { shell.switchProject(offset: Int(command.dropFirst(13)) ?? 1) }
                    if command.hasPrefix("activity-go "), let index = Int(command.dropFirst(12)), ActivityCenter.shared.items.indices.contains(index) {
                        ActivityCenter.shared.go(to: ActivityCenter.shared.items[index])
                    }
                    // The list's row actions: "activity-hover 1" (what it offers), "activity-review 1",
                    // "activity-dismiss 1", as the popover's buttons do.
                    if command.hasPrefix("activity-hover "), let index = Int(command.dropFirst(15)),
                       let list = shell.activityPillForTesting?.popoverForTesting?.contentViewController as? ActivityListViewController,
                       list.rows.indices.contains(index) {
                        list.rows.forEach { $0.hoverForTesting(false) }
                        list.rows[index].hoverForTesting(true)
                        FileHandle.standardError.write(Data("[activity-hover] \(list.rows[index].actionsForTesting.joined(separator: ","))\n".utf8))
                    }
                    if command.hasPrefix("activity-review "), let index = Int(command.dropFirst(16)), ActivityCenter.shared.items.indices.contains(index) {
                        ActivityCenter.shared.review(ActivityCenter.shared.items[index])
                    }
                    if command.hasPrefix("activity-dismiss "), let index = Int(command.dropFirst(17)), ActivityCenter.shared.items.indices.contains(index) {
                        ActivityCenter.shared.dismiss(ActivityCenter.shared.items[index])
                    }
                    if command == "activity-dump" {
                        ActivityCenter.shared.refresh()
                        let sessions = ProjectContextRegistry.openContexts().flatMap { $0.terminals.everySession() }
                        let lines = sessions.map { "session \($0.title) working=\($0.viewController.isProgramWorking) program=\($0.viewController.runningProgramName ?? "-") unseen=\($0.hasUnseenOutput)" }
                            + ActivityCenter.shared.items.map { "item \($0.title) \($0.state) \($0.place) word=\($0.stateWord) reason=\($0.reason)" }
                            + ["stage \(shell.currentStageForTesting ?? "-")", "pill \(shell.activityPillForTesting?.view.isShown == true ? (shell.activityPillForTesting?.view.title ?? "") + " " + (shell.activityPillForTesting?.view.countForTesting ?? "") : "-")",
                               "popover \(shell.activityPillForTesting?.popoverForTesting?.isShown == true)",
                               "marks \(shell.activityPillForTesting?.projectsForTesting.joined(separator: ",") ?? "-")",
                               "project \(shell.projectRootURL?.lastPathComponent ?? "-")",
                               "windows \(self.shellViewControllers.count)"]
                        FileHandle.standardError.write(Data(("[activity]\n" + lines.joined(separator: "\n") + "\n").utf8))
                    }
                    // "stage-badge 3 needsYou": a status dot on a stage, as attention would set it.
                    if command.hasPrefix("stage-badge ") {
                        let parts = command.split(separator: " ").map(String.init)
                        let states: [String: DS.StatusState] = ["needsYou": .needsYou, "failed": .failed, "unread": .unread, "verified": .verified]
                        if parts.count == 3, let index = Int(parts[1]) { shell.stageBadgeForTesting(index, state: states[parts[2]]) }
                    }
                    if command == "hints on" || command == "hints off" { TabShortcutHints.setShowingForTesting(command == "hints on") }
                    if command.hasPrefix("window-size ") {
                        let parts = command.split(separator: " ").compactMap { Double($0) }
                        if parts.count == 2 { window.setContentSize(NSSize(width: parts[0], height: parts[1])) }
                    }
                    // "update downloading 0.05", "update ready": the update pill's stages.
                    if command.hasPrefix("update ") {
                        let parts = command.split(separator: " ").map(String.init)
                        switch parts[1] {
                        case "available": Updates.shared.driver.setStageForTesting(.available(version: "9.9.9"))
                        case "downloading": Updates.shared.driver.setStageForTesting(.downloading(fraction: parts.count > 2 ? Double(parts[2]) : nil))
                        case "preparing": Updates.shared.driver.setStageForTesting(.preparing)
                        case "ready": Updates.shared.driver.setStageForTesting(.ready)
                        case "checking": Updates.shared.driver.setStageForTesting(.checking)
                        case "uptodate": Updates.shared.driver.setStageForTesting(.upToDate)
                        case "failed": Updates.shared.driver.setStageForTesting(.failed(reason: "The network connection was lost."))
                        case "hover": shell.updatePillForTesting?.view.setHovered(parts.count < 3 || parts[2] != "off")
                        default: Updates.shared.driver.setStageForTesting(.none)
                        }
                    }
                    // The window as composited, animations in flight included: "snapshot <path>",
                    // or "snapshots <dir> <count> <ms>" for frames of a motion. An app may capture
                    // its own windows without screen-recording permission.
                    if command.hasPrefix("snapshot ") { Self.snapshot(window, to: String(command.dropFirst(9))) }
                    // With what's behind the window composited under it (Translucent background):
                    // "snapshot-screen <path>".
                    if command.hasPrefix("snapshot-screen ") { Self.snapshot(window, to: String(command.dropFirst(16)), withBackground: true) }
                    // With what floats over the window (a popover, a menu): "snapshot-above <path>".
                    if command.hasPrefix("snapshot-above "), let screen = NSScreen.screens.first {
                        let frame = window.frame
                        let bounds = CGRect(x: frame.minX, y: screen.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
                        Self.snapshot(windowNumber: UInt32(window.windowNumber), to: String(command.dropFirst(15)), bounds: bounds,
                                      list: CGWindowListOption.optionOnScreenAboveWindow.rawValue | CGWindowListOption.optionIncludingWindow.rawValue)
                    }
                    // "snapshot-last <path>": the newest window (one opened from Finder, say).
                    if command.hasPrefix("snapshot-last "), let last = self.shellViewControllers.last?.view.window { Self.snapshot(last, to: String(command.dropFirst(14))) }
                    // Every window on screen (Settings, popovers, sheets): "snapshot-all <dir>".
                    if command.hasPrefix("snapshot-all ") {
                        let dir = String(command.dropFirst(13))
                        for (index, each) in NSApp.windows.enumerated() where each.isVisible && each.frame.width > 40 {
                            let name = String(describing: type(of: each)).replacingOccurrences(of: " ", with: "")
                            Self.snapshot(each, to: "\(dir)/\(index)-\(name).png")
                        }
                    }
                    if command.hasPrefix("appearance ") {
                        let name = String(command.dropFirst(11))
                        NSApp.appearance = name == "dark" ? NSAppearance(named: .darkAqua) : name == "light" ? NSAppearance(named: .aqua) : nil
                    }
                    if command.hasPrefix("snapshots ") {
                        let parts = command.split(separator: " ").map(String.init)
                        if parts.count == 4, let count = Int(parts[2]), let ms = Int(parts[3]) {
                            // Off the main thread: what happens while it's busy (a stage loading)
                            // is what these are for.
                            let number = UInt32(window.windowNumber)
                            for frame in 0..<count {
                                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(frame * ms)) {
                                    Self.snapshot(windowNumber: number, to: "\(parts[1])/frame-\(String(format: "%03d", frame)).png")
                                }
                            }
                        }
                    }
                    if command == "loose-dump", let loose = self.shellViewControllers.first(where: { $0.isLooseFileWindow && $0.looseFile?.pathExtension == "md" }) {
                        let inProjects = ProjectSpaces.shared.spaces.contains { $0.url.lastPathComponent == "loose" }
                        FileHandle.standardError.write(Data("[loose] \(loose.looseChromeForTesting) preview=\(loose.markdownPreviewShownForTesting)\(inProjects ? " loose-in-projects" : "")\n".utf8))
                    }
                    // The loose window in front (the one the check last opened), not whichever is first.
                    if command == "loose-open-folder" {
                        let front = NSApp.orderedWindows.first { ($0.contentViewController as? ShellViewController)?.isLooseFileWindow == true }
                        ((front?.contentViewController as? ShellViewController) ?? self.shellViewControllers.first { $0.isLooseFileWindow })?.openLooseFolderAsProject()
                    }
                    if command == "dock-dump", let menu = self.applicationDockMenu(NSApp) {
                        func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "—" : ($0.attributedTitle?.string ?? $0.title) + ($0.submenu.map { "[" + titles($0).joined(separator: ", ") + "]" } ?? "") } }
                        FileHandle.standardError.write(Data("[dock] \(titles(menu).joined(separator: " | "))\n".utf8))
                    }
                    if command == "windows-dump" {
                        let lines = self.shellViewControllers.map { other in
                            "\(other.projectRootURL?.lastPathComponent ?? "-")\(other.isLooseFileWindow ? "(loose)" : "")\(other.view.window?.isKeyWindow == true ? "*" : "") \(other.tabsDumpForTesting)"
                        }
                        FileHandle.standardError.write(Data("[windows] \(lines.joined(separator: " || "))\n".utf8))
                    }
                    if command == "tracks-dump" { FileHandle.standardError.write(Data("[tracks] \(shell.tracksForTesting)\n".utf8)) }
                    if command == "changes-dump" { FileHandle.standardError.write(Data("[changes] \(shell.changesForTesting)\n".utf8)) }
                    if command == "tracks-refresh" { shell.refreshTracksForTesting() }
                    // Branches lands a branch ("tracks-promote <branch>", without its sheet).
                    if command.hasPrefix("tracks-promote ") { shell.promoteForTesting(branch: String(command.dropFirst(15))) }
                    if command.hasPrefix("tracks-menu ") { FileHandle.standardError.write(Data("[tracks-menu] \(shell.tracksMenuForTesting(branch: String(command.dropFirst(12))))\n".utf8)) }
                    if command == "tracks-status" { FileHandle.standardError.write(Data("[tracks-status] \(shell.tracksStatusForTesting)\n".utf8)) }
                    if command.hasPrefix("track-switch ") { shell.focusTrack(key: String(command.dropFirst(13))) }
                    if command.hasPrefix("pr-fake ") { shell.pullRequestsForTesting(String(command.dropFirst(8))) }
                    if command.hasPrefix("select-track ") { shell.selectTrackForTesting(String(command.dropFirst(13))) }
                    if command == "detail-dump" { FileHandle.standardError.write(Data("[detail] \(shell.trackDetailForTesting)\n".utf8)) }
                    if command == "board-frames" { FileHandle.standardError.write(Data("[board-frames]\n\((shell.children.compactMap { $0 as? TracksWorkspaceViewController }.first?.boardFramesForTesting ?? "not on Branches"))\n[board-frames-end]\n".utf8)) }
                    if command == "board-dump" { FileHandle.standardError.write(Data("[board] \(shell.boardForTesting)\n".utf8)) }
                    if command == "agent-chats" { shell.agentChatsForTesting() }
                    if command == "jump-dump" { FileHandle.standardError.write(Data("[jump]\n\(shell.jumpRailForTesting)\n[jump-end]\n".utf8)) }
                    if command == "jump-previous" { shell.jumpForTesting(next: false) }
                    if command == "jump-next" { shell.jumpForTesting(next: true) }
                    if command == "rich-dump" { FileHandle.standardError.write(Data("[rich]\n\(shell.richBlocksForTesting)\n[rich-end]\n".utf8)) }
                    if command.hasPrefix("rich-action ") { shell.richBlockActionForTesting(String(command.dropFirst(12))) }
                    if command == "agent-margin-dump" { FileHandle.standardError.write(Data("[agent-margin]\n\(shell.agentMarginForTesting)\n[agent-margin-end]\n".utf8)) }
                    if command.hasPrefix("agent-margin-open ") { shell.agentMarginOpenForTesting(String(command.dropFirst(18))) }
                    if command == "agent-chats-show" { shell.agentChatsShowForTesting() }
                    if command.hasPrefix("agent-open-chat ") { shell.agentOpenChatForTesting(String(command.dropFirst(16))) }
                    if command == "agent-continue-terminal" { shell.agentContinueInTerminalForTesting() }
                    if command == "terminal-open-in-agent" { shell.terminalOpenInAgentForTesting() }
                    if command == "agent-dump" { FileHandle.standardError.write(Data("[agent]\n\(shell.agentForTesting)\n".utf8)) }
                    if command == "pdf-dump" { FileHandle.standardError.write(Data("[pdf] \(shell.pdfStateForTesting)\n".utf8)) }
                    if command.hasPrefix("find ") { shell.findForTesting(String(command.dropFirst(5))) }
                    if command.hasPrefix("think-track ") { shell.thinkTrackForTesting(agentId: String(command.dropFirst(12))) }
                    if command.hasPrefix("think-send ") { shell.thinkSendForTesting(String(command.dropFirst(11))) }
                    if command.hasPrefix("think-type ") { shell.thinkTypeForTesting(String(command.dropFirst(11))) }
                    if command == "question-dump" { FileHandle.standardError.write(Data("[question] \(shell.questionForTesting)\n".utf8)) }
                    if command.hasPrefix("question-pick ") { shell.questionPickForTesting(String(command.dropFirst(14))) }
                    if command == "report-details" { shell.thinkReportDetailsForTesting() }
                    if command == "think-status" { shell.thinkStatusForTesting() }
                    if command == "report-toggle-trace" { shell.thinkTraceReportToggleForTesting { FileHandle.standardError.write(Data("[trace]\n\($0)\n[trace-end]\n".utf8)) } }
                    if command.hasPrefix("think-edit "), let n = Int(command.dropFirst(11)) { shell.thinkEditForTesting(n) }
                    if command.hasPrefix("question-hover ") { shell.questionHoverForTesting(String(command.dropFirst(15))) }
                    if command.hasPrefix("question-type ") { shell.questionTypeForTesting(String(command.dropFirst(14))) }
                    if command.hasPrefix("think-attach ") { shell.thinkAttachForTesting(String(command.dropFirst(13))) }
                    if command.hasPrefix("think-steer ") { shell.thinkSteerForTesting(String(command.dropFirst(12))) }
                    if command == "agent-queue-dump" { FileHandle.standardError.write(Data("[queue]\n\(shell.queueForTesting)\n[queue-end]\n".utf8)) }
                    if command.hasPrefix("menu-key ") { shell.menuKeyForTesting(String(command.dropFirst(9))) }
                    if command == "plus-menu" { shell.showPlusMenuForTesting() }
                    if command == "blocks-dump" { FileHandle.standardError.write(Data("[blocks] \(shell.thinkBlocksForTesting.joined(separator: ", "))\n".utf8)) }
                    // Streaming measured (StreamProbe): cleared before a reply, read after it.
                    if command == "stream-probe-reset" { StreamProbe.shared.reset() }
                    if command == "stream-probe-dump" { FileHandle.standardError.write(Data("[probe]\n\(StreamProbe.shared.summary)\n[probe-end]\n".utf8)) }
                    if command == "scroll-dump" { FileHandle.standardError.write(Data("[scroll] \(shell.thinkScrollStateForTesting)\n".utf8)) }
                    if command.hasPrefix("transcript-scroll-up ") { shell.thinkScrollUpForTesting(CGFloat(Double(command.dropFirst(21)) ?? 300)) }
                    // A key as the keyboard sends it, through the app's event queue (its monitors
                    // included): "key return", "key escape".
                    if command.hasPrefix("key ") {
                        let key = String(command.dropFirst(4)), code: UInt16 = key == "return" ? 36 : 53, characters = key == "return" ? "\r" : "\u{1b}"
                        for type in [NSEvent.EventType.keyDown, .keyUp] {
                            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                                NSApp.postEvent(event, atStart: false)
                            }
                        }
                    }
                    if command == "groups-expand" { shell.expandWorkGroupsForTesting() }
                    if command == "tools-dump" { FileHandle.standardError.write(Data("[tools]\n\(shell.toolLinesForTesting)\n[tools-end]\n".utf8)) }
                    if command == "menu-dump" { FileHandle.standardError.write(Data("[menu]\n\(shell.suggestionsForTesting)\n[menu-end]\n".utf8)) }
                    if command.hasPrefix("stage ") { shell.showStageForTesting(String(command.dropFirst(6))) }
                    if command == "toggle-preview" { shell.toggleMarkdownPreviewForTesting() }
                    // Where a click on the preview lands: each letter's place, clicked through the
                    // window as the mouse is, against the letter drawn there.
                    // What takes a point of the window (from its top-left), and the views above it.
                    if command.hasPrefix("hit-view "), let content = window.contentView {
                        let parts = command.split(separator: " ").compactMap { Double($0) }
                        if parts.count == 2 {
                            let point = NSPoint(x: parts[0], y: content.bounds.height - parts[1])
                            var chain: [String] = []
                            var view = content.hitTest(point)
                            while let each = view, chain.count < 8 { chain.append(String(describing: type(of: each))); view = each.superview }
                            FileHandle.standardError.write(Data("[hit-view] \(chain.joined(separator: " < "))\n".utf8))
                        }
                    }
                    if command == "cursor-dump" {
                        let current = NSCursor.currentSystem
                        let name = current.map { $0.image.tiffRepresentation == NSCursor.iBeam.image.tiffRepresentation ? "iBeam" : $0.image.tiffRepresentation == NSCursor.arrow.image.tiffRepresentation ? "arrow" : "other \($0.image.size)" } ?? "none"
                        FileHandle.standardError.write(Data("[cursor] \(name)\n".utf8))
                    }
                    if command == "preview-hit" {
                        for each in self.shellViewControllers {
                            FileHandle.standardError.write(Data("[preview-hit] \(each.isLooseFileWindow ? "loose" : "project") \(each.makeForTesting.previewHitsForTesting)\n".utf8))
                        }
                    }
                    if command == "switcher" { shell.toggleTrackPopover(nil) }
                    if command == "projects" { shell.toggleProjectSwitcher() }
                    // The switcher open: "switcher-type <text>", "switcher-key down|up|left|right|return", its layout.
                    if command.hasPrefix("switcher-type ") { shell.projectSwitcherForTesting?.typeForTesting(String(command.dropFirst(14))) }
                    if command.hasPrefix("switcher-key "), let overlay = shell.projectSwitcherForTesting {
                        let selectors: [String: Selector] = ["down": #selector(NSResponder.moveDown(_:)), "up": #selector(NSResponder.moveUp(_:)),
                                                             "left": #selector(NSResponder.moveLeft(_:)), "right": #selector(NSResponder.moveRight(_:)),
                                                             "return": #selector(NSResponder.insertNewline(_:)), "escape": #selector(NSResponder.cancelOperation(_:)),
                                                             "putaway": #selector(NSResponder.deleteToBeginningOfLine(_:))]
                        if let selector = selectors[String(command.dropFirst(13))] { overlay.commandForTesting(selector) }
                    }
                    if command.hasPrefix("switcher-layout "), let layout = ProjectSwitcherOverlay.Layout(rawValue: String(command.dropFirst(16))) {
                        ProjectSwitcherOverlay.layout = layout
                        if shell.projectSwitcherForTesting != nil { shell.toggleProjectSwitcher(); shell.toggleProjectSwitcher() }
                    }
                    if command == "switcher-dump" { FileHandle.standardError.write(Data("[switcher] \(shell.projectSwitcherForTesting?.framesForTesting ?? "closed") entries=\(shell.projectSwitcherForTesting?.entryNamesForTesting ?? []) selected=\(shell.projectSwitcherForTesting?.selectedNameForTesting ?? "-")\n".utf8)) }
                    if command.hasPrefix("switcher-hover "), let index = Int(command.dropFirst(15)) { shell.projectSwitcherForTesting?.hoverForTesting(index) }
                    if command == "indicator-dump" {
                        let indicator = shell.projectIndicatorForTesting, pill = shell.trackPillForTesting
                        FileHandle.standardError.write(Data("[indicator] shown=\(indicator.isShowingForTesting) layout=\(indicator.layoutForTesting) width=\(indicator.widthForTesting) pill=\(pill.title) pillWidth=\(pill.width)\n".utf8))
                    }
                    if command == "cycle-dump" {
                        let strip = shell.cycleStripForTesting
                        let described = strip.map { strip -> String in
                            let drawn = strip.subviews.first?.frame ?? .zero
                            let visible = strip.visibleTileFramesForTesting.filter { !$0.isEmpty }.count
                            let selected = strip.selected?.space.name ?? "-"
                            return "shown=\(!strip.isHidden) entries=\(strip.entries.map(\.space.name)) selected=\(selected) caption=\(strip.captionForTesting) frame=\(strip.frame) drawn=\(drawn) tile=\(strip.tileWidthForTesting) visible=\(visible) pickShows=\(strip.selectionVisibleForTesting)"
                        }
                        FileHandle.standardError.write(Data("[cycle] \(described ?? "closed")\n".utf8))
                    }
                    // The switcher's ⋯ menu for its nth entry: "switcher-menu-shot <n> <dir>" draws each
                    // picker in it to <dir>/grid-<i>.png; "switcher-menu-choose <n> <grid> <cell>" picks.
                    if command.hasPrefix("switcher-menu-"), let overlay = shell.projectSwitcherForTesting {
                        let parts = command.split(separator: " ").map(String.init)
                        let grids = (parts.count > 1 ? Int(parts[1]) : nil).flatMap { overlay.menuForTesting($0) }?.items.compactMap { $0.view as? MenuChoiceGrid } ?? []
                        if parts[0] == "switcher-menu-shot", parts.count == 3 {
                            for (index, grid) in grids.enumerated() {
                                guard let rep = grid.bitmapImageRepForCachingDisplay(in: grid.bounds) else { continue }
                                window.effectiveAppearance.performAsCurrentDrawingAppearance { grid.cacheDisplay(in: grid.bounds, to: rep) }
                                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(parts[2])/grid-\(index).png"))
                            }
                        }
                        if parts[0] == "switcher-menu-choose", parts.count == 4, let grid = Int(parts[2]), let cell = Int(parts[3]), grids.indices.contains(grid) {
                            grids[grid].chooseForTesting(cell)
                        }
                    }
                    if command == "cycle" { shell.cycleForTesting(back: false) }
                    if command == "cycle-back" { shell.cycleForTesting(back: true) }
                    if command == "cycle-release" { shell.cycleReleaseForTesting() }
                    // The pointer on the ⌃⇥ strip: "cycle-hover <n>", "cycle-click <n>".
                    if command.hasPrefix("cycle-hover "), let index = Int(command.dropFirst(12)) { shell.cycleStripForTesting?.hoverForTesting(index) }
                    if command.hasPrefix("cycle-click "), let index = Int(command.dropFirst(12)) { shell.cycleStripForTesting?.clickForTesting(index) }
                    // "key cmd+2", "key ctrl+shift+tab": a chord as the menu bar receives it; "… repeat",
                    // as a held key's repeats arrive.
                    if command.hasPrefix("key ") {
                        let words = String(command.dropFirst(4)).split(separator: " ")
                        let isRepeat = words.dropFirst().contains("repeat")
                        let parts = (words.first.map(String.init) ?? "").split(separator: "+").map { String($0).lowercased() }
                        var flags: NSEvent.ModifierFlags = []
                        for part in parts.dropLast() {
                            switch part {
                            case "cmd": flags.insert(.command)
                            case "ctrl": flags.insert(.control)
                            case "opt", "alt": flags.insert(.option)
                            case "shift": flags.insert(.shift)
                            default: break
                            }
                        }
                        // Named keys carry their key codes ("down", "return", "escape"), which some views read.
                        // A space is "space": the command splits on spaces.
                        let named: [String: (String, UInt16)] = ["tab": ("\t", 48), "return": ("\r", 36), "escape": ("\u{1B}", 53),
                                                                 "space": (" ", 49), "delete": ("\u{7F}", 51),
                                                                 "down": (String(UnicodeScalar(NSDownArrowFunctionKey)!), 125), "up": (String(UnicodeScalar(NSUpArrowFunctionKey)!), 126)]
                        let name = parts.last ?? ""
                        let (key, code) = named[name] ?? (name, 0)
                        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: isRepeat, keyCode: code) {
                            // Through the event queue, as a real one comes: then it's the current event.
                            NSApp.postEvent(event, atStart: false)
                        }
                    }
                    // "open-url side://run/<id>": a link as macOS hands one over (a notification's click).
                    if command.hasPrefix("open-url "), let url = URL(string: String(command.dropFirst(9))) { self.application(NSApp, open: [url]) }
                    if command == "stage-tips" { FileHandle.standardError.write(Data("[stage-tips] \(shell.stageControlForTesting.toolTipsForTesting.joined(separator: " | "))\n".utf8)) }
                    if command == "agent-pill" { FileHandle.standardError.write(Data("[agent-pill] \(shell.agentPillTitleForTesting)\n".utf8)) }
                    if command.hasPrefix("stage-hover ") { shell.stageControlForTesting.hoverForTesting(Int(command.dropFirst(12))) }
                    if command.hasPrefix("theme-light ") { EditorThemes.lightThemeID = String(command.dropFirst(12)) }
                    if command.hasPrefix("theme-dark ") { EditorThemes.darkThemeID = String(command.dropFirst(11)) }
                    if command.hasPrefix("theme-import "), let data = FileManager.default.contents(atPath: String(command.dropFirst(13))),
                       let theme = try? EditorThemes.importVSCodeTheme(data, fallbackName: "imported") {
                        if theme.isDark { EditorThemes.darkThemeID = theme.id } else { EditorThemes.lightThemeID = theme.id }
                    }
                    if command.hasPrefix("keymap "), let keymap = Shortcuts.Keymap(rawValue: String(command.dropFirst(7))) { Shortcuts.keymap = keymap }
                    if command.hasPrefix("pin-only ") { StagePins.pinned = [ShellViewController.Stage(rawValue: String(command.dropFirst(9)))].compactMap { $0 }.reduce(into: Set()) { $0.insert($1) } }
                    if command.hasPrefix("run-type ") { shell.runTypeForTesting(String(command.dropFirst(9))) }
                    // The terminal on screen's background, as "r g b" (0–255): checks a light/dark change.
                    if command == "terminal-colors" { FileHandle.standardError.write(Data("[terminal] background \(shell.terminalBackgroundForTesting)\n".utf8)) }
                    // Settings' own light/dark choice ("appearance" sets NSApp's directly), and a
                    // window taken off screen and back, as another Space does.
                    if command.hasPrefix("appearance-pref "), let preference = DS.Appearance.Preference(rawValue: String(command.dropFirst(16))) { DS.Appearance.preference = preference }
                    // Customization: the accent, the interface theme, and the tokens they change, as
                    // "r g b" (0–255) in the window's appearance.
                    if command.hasPrefix("accent "), let accent = DS.Accent(rawValue: String(command.dropFirst(7))) { DS.Accent.chosen = accent }
                    if command.hasPrefix("interface-theme ") { DS.InterfaceTheme.followsEditorTheme = command.hasSuffix(" on") }
                    // Translucent background: "translucent on|off", "translucent-editor on|off".
                    if command.hasPrefix("translucent ") { DS.Translucency.chosen = command.hasSuffix(" on") }
                    if command.hasPrefix("translucent-editor ") { DS.Translucency.editorChosen = command.hasSuffix(" on") }
                    // A loud pattern just behind the window, so a capture shows what translucency lets
                    // through without reading other apps' windows: "behind on|black|off".
                    if command.hasPrefix("minimap ") { EditorPreferences.minimapShown = command.hasSuffix(" on") }
                    if command.hasPrefix("behind ") { Self.testBehindWindow(under: window, show: !command.hasSuffix(" off"), black: command.hasSuffix(" black")) }
                    if command == "tokens" {
                        func rgb(_ color: NSColor) -> String {
                            var resolved = color
                            window.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) ?? color }
                            return [resolved.redComponent, resolved.greenComponent, resolved.blueComponent].map { String(Int(($0 * 255).rounded())) }.joined(separator: " ")
                        }
                        FileHandle.standardError.write(Data("[tokens] canvas \(rgb(DS.Color.canvas)) | raised \(rgb(DS.Color.raised)) | accent \(rgb(DS.Color.accent))\n".utf8))
                    }
                    // A window with no project (File › New Window), and the front window captured.
                    if command == "new-window" { self.newWindow() }
                    if command.hasPrefix("snapshot-front "), let front = NSApp.orderedWindows.first(where: { $0.contentViewController is ShellViewController }) { Self.snapshot(front, to: String(command.dropFirst(15))) }
                    if command.hasPrefix("front-stage "), let front = NSApp.orderedWindows.first(where: { $0.contentViewController is ShellViewController })?.contentViewController as? ShellViewController {
                        front.showStageForTesting(String(command.dropFirst(12)))
                    }
                    // Sessions (SIDE_RFC_SESSIONS.md): the registry as it stands, a line each.
                    if command == "session-switcher" { shell.toggleSessionSwitcher() }
                    if command.hasPrefix("session-switcher-type ") { shell.sessionSwitcherForTesting?.typeForTesting(String(command.dropFirst(22))) }
                    if command == "session-switcher-pick" { shell.sessionSwitcherForTesting?.pickSelectedForTesting() }
                    if command == "session-switcher-dump" {
                        let rows = shell.sessionSwitcherForTesting?.rowsForTesting.joined(separator: "\n") ?? "closed"
                        FileHandle.standardError.write(Data("[switcher]\n\(rows)\nselected \(shell.sessionSwitcherForTesting?.selectedForTesting ?? "-")\n[switcher-end]\n".utf8))
                    }
                    // Claude Code's hooks (phase 2): where they'd go, whether they're in, events read now.
                    if command == "hooks-dump" {
                        FileHandle.standardError.write(Data("[hooks] inbox=\(HookPaths.inbox.path) settings=\(ClaudeHooks.userSettings.path) status=\(ClaudeHooks.status(at: ClaudeHooks.userSettings)) offer=\(shell.sessionSwitcherForTesting?.hooksOfferShownForTesting ?? false)\n".utf8))
                    }
                    if command == "hooks-read" { HookInbox.shared.start(); HookInbox.shared.read() }
                    // Changes' review queue (phase 4): its entries, one chosen ("queue-select 1",
                    // "queue-select branch").
                    // Changes as the record of work: its digest and rows, a change opened
                    // ("ledger-open 0", "ledger-open back"), its brief or its diff.
                    if command == "ledger-dump" { FileHandle.standardError.write(Data("[ledger]\n\(shell.ledgerForTesting)\n[ledger-end]\n".utf8)) }
                    if command == "ledger-page" { FileHandle.standardError.write(Data("[ledger-page]\n\(shell.ledgerPageForTesting)\n[ledger-page-end]\n".utf8)) }
                    if command.hasPrefix("ledger-open ") { shell.ledgerOpenForTesting(Int(command.dropFirst(12))) }
                    if command.hasPrefix("ledger-mode ") { shell.ledgerModeForTesting(diff: command.hasSuffix("diff")) }
                    if command == "ledger-reload" { shell.ledgerReloadForTesting() }
                    // A change's actions ("ledger-act understood", "undo", "commit <message>", "ask <text>").
                    if command == "ledger-actions" { FileHandle.standardError.write(Data("[ledger-actions] \(shell.ledgerActionsForTesting)\n".utf8)) }
                    if command.hasPrefix("ledger-act ") { shell.ledgerActForTesting(String(command.dropFirst(11))) }
                    if command == "ledger-push" { FileHandle.standardError.write(Data("[ledger-push]\n\(shell.ledgerPushWarningForTesting)\n[ledger-push-end]\n".utf8)) }
                    if command == "queue-dump" { FileHandle.standardError.write(Data("[queue]\n\(shell.reviewQueueForTesting.joined(separator: "\n"))\n[queue-end]\n".utf8)) }
                    if command.hasPrefix("queue-select ") { shell.selectReviewQueueForTesting(Int(command.dropFirst(13))) }
                    if command == "queue-approvals" { FileHandle.standardError.write(Data("[approvals] \(shell.reviewApprovalsForTesting)\n".utf8)) }
                    if command.hasPrefix("queue-approve "), case let parts = command.dropFirst(14).split(separator: " ").compactMap({ Int($0) }), parts.count == 2 {
                        shell.toggleReviewHunkForTesting(file: parts[0], hunk: parts[1])
                    }
                    if command == "queue-approve-all" { shell.approveAllForTesting() }
                    if command == "queue-actions" { FileHandle.standardError.write(Data("[queue-actions] \(shell.reviewQueueActionsForTesting)\n".utf8)) }
                    if command.hasPrefix("queue-commit ") { shell.reviewCommitForTesting(String(command.dropFirst(13))) }
                    if command == "queue-discard" { shell.reviewDiscardForTesting() }
                    if command.hasPrefix("queue-ask ") { shell.reviewAskForTesting(String(command.dropFirst(10))) }
                    // Who wrote a line of the Editor's file (phase 3): "attribution <line>".
                    if command.hasPrefix("attribution "), let line = Int(command.dropFirst(12)) {
                        let authors = shell.attributionForTesting(line: line).joined(separator: " | ")
                        FileHandle.standardError.write(Data("[attribution] \(line): \(authors.isEmpty ? "-" : authors)\n".utf8))
                    }
                    if command == "session-switcher-hooks-on" { shell.sessionSwitcherForTesting?.turnOnHooksForTesting() }
                    // What's running (phase 3): the servers found, and the shown tab's link.
                    if command == "servers-dump" {
                        RunningServers.shared.scan {
                            let lines = RunningServers.shared.servers.map { "\($0.program) \($0.ports) \($0.url ?? "-") session=\($0.session)" }
                            FileHandle.standardError.write(Data("[servers]\n\(lines.joined(separator: "\n"))\nlink=\(shell.serverLinkForTesting ?? "-")\n[servers-end]\n".utf8))
                        }
                    }
                    if command == "sessions-dump" {
                        SessionRegistry.shared.refresh()
                        FileHandle.standardError.write(Data("[sessions]\n\(SessionRegistry.shared.stateForTesting)\n[sessions-end]\n".utf8))
                    }
                    // The welcome: shown at a page, its state, closed.
                    if command.hasPrefix("welcome-show") { WelcomeWindowController.present(from: Int(command.split(separator: " ").last ?? "") ?? 0) }
                    if command.hasPrefix("welcome-go ") { WelcomeWindowController.goForTesting(Int(command.dropFirst(11)) ?? 0) }
                    if command == "welcome-state" { FileHandle.standardError.write(Data("[welcome] shown=\(WelcomeWindowController.isShownForTesting) page=\(WelcomeWindowController.pageForTesting)\n".utf8)) }
                    if command == "welcome-close" { WelcomeWindowController.closeForTesting() }
                    if command.hasPrefix("welcome-snapshot "), let welcome = NSApp.windows.first(where: { $0.title == "Welcome to Side" }) { Self.snapshot(welcome, to: String(command.dropFirst(17))) }
                    if command == "window-out" { window.orderOut(nil) }
                    if command == "window-in" { window.makeKeyAndOrderFront(nil) }
                    if command.hasPrefix("run-select "), let index = Int(command.dropFirst(11)) { shell.runSelectForTesting(index) }
                    // Any menu action, down the responder chain: "action foldAll:".
                    if command.hasPrefix("action ") { NSApp.sendAction(NSSelectorFromString(String(command.dropFirst(7))), to: nil, from: nil) }
                    // Settings → Shortcuts: "shortcuts-search <text>", "shortcuts-keys cmd k" (or "none"),
                    // "shortcuts-filter changed|conflicts|none".
                    if command.hasPrefix("shortcuts-"),
                       let shortcuts = ((NSApp.delegate as? AppDelegate)?.preferencesWindow?.contentViewController as? SettingsSplitViewController)?.currentPaneForTesting as? ShortcutsViewController {
                        if command.hasPrefix("shortcuts-search ") { shortcuts.searchForTesting(String(command.dropFirst(17))) }
                        if command.hasPrefix("shortcuts-keys ") {
                            let parts = command.dropFirst(15).split(separator: " ").map(String.init)
                            var mods: NSEvent.ModifierFlags = []
                            for part in parts.dropLast() {
                                if part == "cmd" { mods.insert(.command) }
                                if part == "opt" { mods.insert(.option) }
                                if part == "ctrl" { mods.insert(.control) }
                                if part == "shift" { mods.insert(.shift) }
                            }
                            shortcuts.keysForTesting(parts.last == "none" ? nil : parts.last.map { KeyChord($0, mods) })
                        }
                        if command.hasPrefix("shortcuts-toggle "), let area = Shortcuts.Area.allCases.first(where: { $0.rawValue == String(command.dropFirst(17)) }) {
                            shortcuts.toggleForTesting(area)
                        }
                        if command == "shortcuts-foldall" { shortcuts.foldAllForTesting() }
                        if command.hasPrefix("shortcuts-filter ") {
                            let which = command.dropFirst(17)
                            shortcuts.filterForTesting(changed: which == "changed", conflicts: which == "conflicts")
                        }
                    }
                    if command.hasPrefix("settings-size ") {
                        let parts = command.split(separator: " ").compactMap { Double($0) }
                        if parts.count == 2 { (NSApp.delegate as? AppDelegate)?.preferencesWindow?.setContentSize(NSSize(width: parts[0], height: parts[1])) }
                    }
                    if command.hasPrefix("settings "), let pane = SettingsSplitViewController.Pane(rawValue: String(command.dropFirst(9))) {
                        (NSApp.delegate as? AppDelegate)?.showPreferences()
                        ((NSApp.delegate as? AppDelegate)?.preferencesWindow?.contentViewController as? SettingsSplitViewController)?.select(pane)
                    }
                    // What's scheduled on the main run loop (timers and their callouts): for finding idle wakeups.
                    if command == "runloop" { FileHandle.standardError.write(Data("\(String(describing: CFRunLoopGetMain()))\n".utf8)) }
                    if command.hasPrefix("project ") { shell.openProject(at: URL(fileURLWithPath: String(command.dropFirst(8))), focusingTrackKey: nil) }
                    if command.hasPrefix("scroll ") { shell.scrollForTesting(pages: Int(command.dropFirst(7)) ?? 1) }
                    // Settings: "settings-end" scrolls its page to the bottom; "settings-popup <label> <n>"
                    // picks the nth item of the popup with that accessibility label, as a click would.
                    // "settings-switch <label>": clicks the switch with that accessibility label, and
                    // logs "[switch] <label> on|off" afterwards (Editor too snapped back, 2026-11-08).
                    if command.hasPrefix("settings-switch "), let root = self.preferencesWindow?.contentView {
                        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
                        let label = String(command.dropFirst(16))
                        if let control = all(root).compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == label }) {
                            control.performClick(nil)
                            FileHandle.standardError.write(Data("[switch] \(label) \(control.state == .on ? "on" : "off")\n".utf8))
                        }
                    }
                    if command == "settings-end" || command.hasPrefix("settings-popup "), let root = self.preferencesWindow?.contentView {
                        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
                        if command == "settings-end" {
                            for scroll in all(root).compactMap({ $0 as? NSScrollView }) {
                                guard let document = scroll.documentView else { continue }
                                document.scroll(NSPoint(x: 0, y: document.isFlipped ? document.bounds.maxY : 0))
                            }
                        } else {
                            let words = command.dropFirst(15).split(separator: " ")
                            if let index = words.last.flatMap({ Int($0) }) {
                                let label = words.dropLast().joined(separator: " ")
                                if let popup = all(root).compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == label }) {
                                    popup.selectItem(at: index)
                                    _ = popup.sendAction(popup.action, to: popup.target)
                                }
                            }
                        }
                    }
                }
            }
            if let fixture = UserDefaults.standard.string(forKey: "SideUITestingProject") {
                DispatchQueue.main.async {
                    (window.contentViewController as? ShellViewController)?.openProject(at: URL(fileURLWithPath: fixture), focusingTrackKey: nil)
                }
            }
            return
        }

        // Restoring is deferred one run-loop turn, and that single line is the whole point.
        //
        // AppKit commits a frame at the end of a run-loop iteration. The window was ordered
        // front above, but calling restore *here* means this method never returns, the loop
        // never turns, and the user stares at an empty window frame for however long the
        // restore takes. Side was showing a window in half a bounce and then holding it blank
        // — the launch looked fast and felt slow, which is the worst combination.
        //
        // Handing the work to the next turn inverts that: the first frame — the real, correct,
        // no-project state Side already ships — is committed, and the project arrives into a
        // live window. That is the "prep a single frame" shape: minimize what must be true
        // before one frame can be committed, rather than minimizing total work.
        //
        // What makes this honest rather than a trick is that the deferred work is now *fast*
        // (see GitLaunchProbe: six subprocesses became one, or zero when cached). Deferring
        // slow main-thread work only trades a blank window for a hitching one.
        DispatchQueue.main.async { [weak self] in
            LaunchSignposts.end("firstFrame")
            LaunchSignposts.reportProcessStart()
            LaunchSignposts.begin("restoreSession")
            (window.contentViewController as? ShellViewController)?.restoreLastSessionIfAvailable()
            LaunchSignposts.end("restoreSession")
            (window.contentViewController as? ShellViewController)?.presentFirstRunIfNeeded()
            self?.didFinishRestoring = true
            // Not while hosting unit tests: a real crash on this Mac would put a sheet over them.
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { CrashReports.offer(in: window) }
        }
    }

    @objc private func persistenceFailed(_ notification: Notification) {
        guard let failure = notification.object as? PersistenceFailureReporter.Failure else { return }
        let isWrite = failure.operation == .write
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isWrite
            ? "Side couldn't save \(failure.url.lastPathComponent)"
            : "Side couldn't read \(failure.url.lastPathComponent)"
        let consequence = isWrite
            ? "Recent changes may not have been saved."
            : "That file's contents were skipped."
        alert.informativeText = "\(failure.error.localizedDescription)\n\n\(failure.url.path)\n\n\(consequence)"
        alert.addButton(withTitle: "OK")
        // A sheet, never `runModal()`: a store that saves on every change can fail repeatedly,
        // and a modal run loop here blocks the whole app (including whatever is mid-save) until
        // someone clicks. With no window yet — a failure during launch — the log line
        // `PersistenceFailureReporter` already wrote is the only report available.
        guard let window = NSApp.keyWindow ?? windows.first else { return }
        alert.beginSheetModal(for: window)
    }

    /// The key window's shell, or the first one if none is key — File-menu project commands
    /// act on whichever window the user is actually looking at.
    private var activeShell: ShellViewController? {
        (NSApp.keyWindow?.contentViewController as? ShellViewController)
            ?? (windows.first?.contentViewController as? ShellViewController)
    }

    /// Each UI-test build listens on a channel of its own (uitest.sh sets `SIDE_UIT_CHANNEL` from
    /// its folder), so two sessions' builds never take each other's commands or settings.
    static var uiTestingChannelSuffix: String {
        ProcessInfo.processInfo.environment["SIDE_UIT_CHANNEL"].map { $0.isEmpty ? "" : "." + $0 } ?? ""
    }

    /// UI tests launch with `-SideUITesting YES`. Everything that would persist the developer's
    /// state consults this: the test's fixture project must never become the last-opened project,
    /// a recent, or a cached probe — the first UI run did exactly that.
    nonisolated static let isUITesting = UserDefaults.standard.bool(forKey: "SideUITesting")

    /// About Side, with the open-source components' notices (ThirdPartyNotices.txt, written by
    /// scripts/third-party-notices.py): their MIT and BSD licenses require them to ship with the
    /// app. In the label color, so they read in dark mode, where imported text stays black.
    @objc func showAboutPanel(_ sender: Any?) {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let notices = Self.thirdPartyNotices {
            options[.credits] = NSAttributedString(string: notices, attributes: [
                .font: DS.Text.caption(),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    static var thirdPartyNotices: String? {
        Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    @objc func openProjectFromMenu() {
        if activeShell == nil { presentNewWindow() }
        activeShell?.presentOpenProject()
    }

    @objc func newProjectFromMenu() {
        if activeShell == nil { presentNewWindow() }
        activeShell?.presentNewProject()
    }

    /// A terminal in the home folder: shown by a window with no project, or a new one.
    func revealHomeTerminal(_ id: UUID) {
        let shell = shellViewControllers.first { !$0.hasProject } ?? (presentNewWindow().contentViewController as? ShellViewController)
        shell?.view.window?.makeKeyAndOrderFront(nil)
        shell?.revealTerminalSession(id)
    }

    /// Help › Welcome to Side.
    @objc func showWelcome() { WelcomeWindowController.present() }

    /// Help › Reset and Show Welcome (debug builds): as on a new install, from the first page.
    @objc func resetAndShowWelcome() {
        // Closed first: closing marks it seen.
        WelcomeWindowController.closeForTesting()
        FirstRun.seen = false
        WelcomeWindowController.present()
    }

    @objc func newWindow() {
        presentNewWindow()
    }

    /// Tracks' "Open in New Window" — a fresh window on the same project, landed directly on one
    /// specific track rather than whatever this project's globally-active track happens to be,
    /// so two tracks can be watched or worked on side by side without either window's track
    /// switch disturbing the other.
    /// `soleFile` / `soleSession`: a tab or terminal torn out of another window — the new
    /// window holds it alone.
    func openTrackInNewWindow(projectRoot: URL, trackKey: String?, focusingFile: URL? = nil, soleFile: URL? = nil, soleSession: TerminalSession? = nil, at screenPoint: NSPoint? = nil) {
        let window = presentNewWindow()
        if let screenPoint {
            // A torn-out tab lands where it was dropped, not wherever the cascade would put it —
            // but always wholly on a screen: a drop near the bottom edge used to put the new
            // window mostly off it.
            window.setFrameTopLeftPoint(screenPoint)
            let screen = NSScreen.screens.first { $0.frame.contains(screenPoint) } ?? window.screen ?? NSScreen.main
            if let visible = screen?.visibleFrame {
                var frame = window.frame
                frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
                frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
                window.setFrame(frame, display: false)
            }
        }
        let shell = window.contentViewController as? ShellViewController
        shell?.openProject(at: projectRoot, focusingTrackKey: trackKey, soleFile: soleFile, soleSession: soleSession)
        if let focusingFile, soleFile == nil { shell?.revealFile(focusingFile) }
    }

    @discardableResult
    private func presentNewWindow() -> NSWindow {
        let window = makeWindow()
        windows.append(window)
        window.center()
        // Cascade so new windows don't stack exactly on top of existing ones.
        let offset = CGFloat((windows.count - 1) % 8) * 24
        var frame = window.frame
        frame.origin.x += offset
        frame.origin.y -= offset
        window.setFrame(frame, display: false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return window
    }

    typealias PreferencesPane = SettingsSplitViewController.Pane

    /// Opens Preferences on a given pane: "Set Up an Agent…" lands on Agents (§6).
    func openPreferences(on pane: PreferencesPane) {
        showPreferences()
        (preferencesWindow?.contentViewController as? SettingsSplitViewController)?.select(pane)
    }

    /// Library for the frontmost project window (⇧⌘L).
    /// side://run/<session id>, from a notification a terminal's keeper posted: Side comes to
    /// that tab, opening its project first if no window has it.
    func application(_ application: NSApplication, open urls: [URL]) {
        // side://settings: the menu bar's Settings… while Side was closed.
        if urls.contains(where: { $0.scheme == "side" && $0.host == "settings" }) { openSettings(at: .general) }
        for url in urls where url.scheme == "side" && url.host == "run" {
            let id = url.lastPathComponent
            guard !id.isEmpty, id != "/" else { continue }
            revealTerminal(id, attempts: 50)
        }
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { openFiles(files, attempts: 50) }
    }

    /// The menu bar's list of what's still running (Helpers/SideNotifier, `--menu`), started as
    /// Side quits with terminals left running. What the hooks said until now goes with it, since
    /// Side has read, and removed, those events; the helper decides whether anything is worth
    /// showing, and goes when Side opens again.
    func startMenuBar(run: URL = SessionPaths.runDirectory) {
        guard SessionKeepers.isEnabled, SessionKeepers.keepsRunningOnQuit,
              UserDefaults.standard.object(forKey: BackgroundSessions.showKey) as? Bool ?? true,
              let notifier = SessionKeepers.notifierURL,
              !SessionPaths.records().filter(SessionKeepers.isRunning).isEmpty else { return }
        HookInbox.shared.read()
        let agents = HookInbox.shared.sessions.sessions.values.map { session in
            BackgroundSessions.Agent(id: session.id, pid: session.pid, state: BackgroundSessions.State(session.state),
                                     request: session.request, message: session.message, updatedAt: session.updatedAt, ended: session.ended)
        }
        BackgroundSessions.writeSnapshot(agents, to: BackgroundSessions.snapshotURL(run: run))
        let process = Process()
        process.executableURL = notifier
        process.arguments = ["--menu", "--side", Bundle.main.bundleURL.path, "--defaults", Bundle.main.bundleIdentifier ?? "com.shahi.side", "--run", run.path]
        try? process.run()
    }

    /// Quits and opens Side again (a setting that applies at launch): a shell waits for this
    /// process to end, up to a minute, then opens the app. Quitting asks about unsaved work as
    /// it always does; terminals carry on in their keepers and come back.
    func relaunch() {
        // The waiter starts only once quitting is certain (applicationWillTerminate): started
        // here, a quit cancelled at the unsaved-work prompt left it waiting, and the next quit
        // within a minute reopened Side.
        relaunchWhenQuit = true
        NSApp.terminate(nil)
    }
    private var relaunchWhenQuit = false

    private func startRelaunchWaiter() {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = ["-c", "for _ in $(seq 1 300); do kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null || exec open \"$0\"; sleep 0.2; done", Bundle.main.bundlePath]
        try? waiter.run()
    }

    // MARK: - The Dock icon's menu (2026-11-06)

    /// Right-clicking Side in the Dock: the projects open now, each with what it's doing, then
    /// the recent ones, then New Window and Open Project…. macOS adds the windows and its own
    /// items around these.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let current = (NSApp.keyWindow?.contentViewController as? ShellViewController)?.projectRootURL
        let entries = ProjectSwitcherModel.entries(current: current)
        let open = entries.filter(\.isOpen)
        for entry in open { menu.addItem(Self.dockItem(for: entry, target: self)) }
        let recent = entries.filter { !$0.isOpen }.prefix(8)
        if !recent.isEmpty {
            let item = NSMenuItem(title: "Recent Projects", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for entry in recent { submenu.addItem(Self.dockItem(for: entry, target: self)) }
            item.submenu = submenu
            if !open.isEmpty { menu.addItem(.separator()) }
            menu.addItem(item)
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        menu.addItem(withTitle: "New Window", action: #selector(newWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open Project\u{2026}", action: #selector(openProjectFromMenu), keyEquivalent: "").target = self
        return menu
    }

    /// A project in the Dock menu: its mark, its name, and what it's doing ("Claude Code
    /// finished") when there's something to say.
    private static func dockItem(for entry: ProjectSwitcherEntry, target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: entry.space.name, action: #selector(openProjectFromDock(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = entry.space.url
        item.image = ProjectSpaces.mark(for: entry.space, size: 16)
        if let activity = entry.activity {
            let line = NSMutableAttributedString(string: entry.space.name, attributes: [.font: DS.Text.body()])
            line.append(NSAttributedString(string: "  \u{25CF} \(activity.title) \(activity.state.word.lowercased())",
                                           attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: DS.Text.body()]))
            item.attributedTitle = line
        }
        return item
    }

    /// The window on that project, or the one holding it, or a new one: as the switcher goes.
    @objc private func openProjectFromDock(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        revealProject(url) { shell in shell.view.window?.makeKeyAndOrderFront(nil) }
        NSApp.activate()
    }

    /// Files and folders from Finder's Open With or the Dock icon (2026-11-06). Like a side://
    /// link, they wait for the last session to be restored, so they don't open a second window
    /// on a project that was about to come back. A folder opens as a project; a file opens in
    /// the window whose project holds it, else the project it belongs to (`projectRoot(for:)`).
    private func openFiles(_ urls: [URL], attempts: Int) {
        guard attempts > 0 else { return }
        guard didFinishRestoring else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.openFiles(urls, attempts: attempts - 1) }
            return
        }
        for url in urls.map({ $0.standardizedFileURL }) {
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let projects = shellViewControllers.filter { !$0.isLooseFileWindow }.compactMap(\.projectRootURL)
            guard let project = isFolder ? url : Self.projectRoot(for: url, open: projects, known: ProjectSpaces.shared.spaces.map(\.url)) else {
                openLooseFile(url)
                continue
            }
            revealProject(project) { shell in
                shell.view.window?.makeKeyAndOrderFront(nil)
                if !isFolder { shell.revealFile(url) }
            }
        }
        NSApp.activate()
    }

    /// A file in no project, in a window of its own: the one already showing it, else a window
    /// with nothing open, else a new one.
    private func openLooseFile(_ file: URL) {
        let path = file.resolvingSymlinksInPath().path
        if let shown = shellViewControllers.first(where: { $0.looseFile?.resolvingSymlinksInPath().path == path }) {
            shown.view.window?.makeKeyAndOrderFront(nil)
            return
        }
        let shell = shellViewControllers.first { !$0.hasProject } ?? (presentNewWindow().contentViewController as? ShellViewController)
        shell?.view.window?.makeKeyAndOrderFront(nil)
        shell?.openLooseFile(file)
    }

    /// The project a file opened from outside belongs to: the deepest open project holding it,
    /// else the deepest project Side knows, else its git repository; nil for a loose file.
    nonisolated static func projectRoot(for file: URL, open: [URL], known: [URL]) -> URL? {
        let path = file.standardizedFileURL.resolvingSymlinksInPath().path
        func holding(_ roots: [URL]) -> URL? {
            roots.filter { root in
                let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
                return path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
            }.max { $0.path.count < $1.path.count }
        }
        if let root = holding(open) ?? holding(known) { return root }
        var folder = file.deletingLastPathComponent()
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        while folder.path != "/" && folder.standardizedFileURL.path != home {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) { return folder }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    /// A click that launched Side arrives before the last project is restored (a turn after the
    /// first frame), so this waits for that first: opening the project again then would put it
    /// in a second window. Then the window with the session among its tabs (a torn-out one
    /// included), else one on its project, else a window with no project, else a new one.
    /// Brings the tab of the terminal `keeperID` forward, wherever it is.
    func revealTerminal(keeperID: String) { revealTerminal(keeperID, attempts: 1) }

    private func revealTerminal(_ id: String, attempts: Int) {
        guard attempts > 0 else { return }
        guard didFinishRestoring else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.revealTerminal(id, attempts: attempts - 1) }
            return
        }
        let record = SessionRecord.read(from: SessionPaths.record(id))
        let project = record?.client[SessionKeepers.Fact.project].map { URL(fileURLWithPath: $0) }
        let track = record?.client[SessionKeepers.Fact.track]
        let shells = shellViewControllers.sorted { $0.listsTerminal(keeperID: id) && !$1.listsTerminal(keeperID: id) }
        if shells.contains(where: { $0.revealTerminal(keeperID: id, inProject: project, trackKey: track) }) { return }
        guard let project else { return }
        // Held in the background by a window that switched away: that window comes back to it,
        // as `revealProject` does, rather than a new one opening.
        if ProjectSpaces.shared.isHeld(project),
           let front = (NSApp.keyWindow?.contentViewController as? ShellViewController) ?? shellViewControllers.first {
            front.view.window?.makeKeyAndOrderFront(nil)
            front.switchProject(to: project) { _ = $0.revealTerminal(keeperID: id, inProject: project, trackKey: track) }
            return
        }
        // Opened on the project's active track; revealing switches to the session's, landing on
        // Run (opening on that track would land on Make, and race the switch).
        if let empty = shellViewControllers.first(where: { !$0.hasProject }) {
            empty.openProject(at: project, focusingTrackKey: nil)
        } else {
            openTrackInNewWindow(projectRoot: project, trackKey: nil)
        }
        _ = shellViewControllers.contains(where: { $0.revealTerminal(keeperID: id, inProject: project, trackKey: track) })
    }

    nonisolated(unsafe) private static var behindWindow: NSWindow?

    /// UI testing: stripes of color behind `window`, for judging Translucent background.
    static func testBehindWindow(under window: NSWindow, show: Bool, black: Bool = false) {
        behindWindow?.orderOut(nil)
        behindWindow = nil
        guard show else { return }
        let behind = NSWindow(contentRect: window.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        behind.isReleasedWhenClosed = false
        let stripes = NSImage(size: window.frame.size, flipped: false) { rect in
            let colors: [NSColor] = black ? [.black] : [.white, .systemOrange, .systemBlue, .black, .systemGreen, .white]
            let width = rect.width / CGFloat(colors.count)
            for (index, color) in colors.enumerated() {
                color.setFill()
                NSRect(x: CGFloat(index) * width, y: 0, width: width, height: rect.height).fill()
            }
            if !black {
                NSColor.systemPink.setFill()
                NSRect(x: 0, y: rect.height * 0.45, width: rect.width, height: rect.height * 0.1).fill()
            }
            return true
        }
        behind.contentView = NSImageView(image: stripes)
        behind.order(.below, relativeTo: window.windowNumber)
        behindWindow = behind
    }

    /// UI testing: the window as the window server composites it, to a PNG.
    static func snapshot(_ window: NSWindow, to path: String, withBackground: Bool = false) {
        guard withBackground, let screen = NSScreen.screens.first else { snapshot(windowNumber: UInt32(window.windowNumber), to: path); return }
        // The window's frame in the window server's coordinates (top-left origin), and every
        // window from Side's down.
        let frame = window.frame
        let bounds = CGRect(x: frame.minX, y: screen.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
        snapshot(windowNumber: UInt32(window.windowNumber), to: path, bounds: bounds, list: CGWindowListOption.optionOnScreenBelowWindow.rawValue | CGWindowListOption.optionIncludingWindow.rawValue)
    }

    nonisolated static func snapshot(windowNumber: UInt32, to path: String, bounds: CGRect = .null, list: UInt32 = CGWindowListOption.optionIncludingWindow.rawValue) {
        // Looked up at run time: the SDK marks it unavailable (ScreenCaptureKit instead, which
        // needs screen-recording permission even for an app's own windows). Test-only.
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        let options = CGWindowImageOption.boundsIgnoreFraming.rawValue | CGWindowImageOption.bestResolution.rawValue
        guard let image = create(bounds, list, windowNumber, options)?.takeRetainedValue() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// The window on `project`, or a new one opened on it, then `then` on its shell.
    func revealProject(_ project: URL, then: @escaping (ShellViewController) -> Void) {
        let path = project.standardizedFileURL.path
        if let shell = shellViewControllers.first(where: { $0.projectRootURL?.standardizedFileURL.path == path }) { then(shell); return }
        // Held in the background by a window that switched away: the front window switches back,
        // as the project chip would. A new window opened for it instead (2026-11-04).
        if ProjectSpaces.shared.isHeld(project),
           let front = (NSApp.keyWindow?.contentViewController as? ShellViewController) ?? shellViewControllers.first {
            front.view.window?.makeKeyAndOrderFront(nil)
            front.switchProject(to: project) { then($0) }
            return
        }
        if let empty = shellViewControllers.first(where: { !$0.hasProject }) {
            empty.openProject(at: project, focusingTrackKey: nil)
            then(empty)
            return
        }
        openTrackInNewWindow(projectRoot: project, trackKey: nil)
        if let shell = shellViewControllers.last { then(shell) }
    }

    @objc func showRunningTerminals() {
        RunningTerminalsWindowController.shared.show()
    }

    @objc func showLibrary() {
        LibraryWindowController.shared.show(for: nil)
    }

    /// Settings, at one of its panes.
    func openSettings(at pane: SettingsSplitViewController.Pane) {
        showPreferences()
        (preferencesWindow?.contentViewController as? SettingsSplitViewController)?.select(pane)
    }

    @objc func showPreferences() {
        if preferencesWindow == nil {
            // System Settings' shape: full-height floating sidebar, no visible title bar.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Preferences"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.toolbar = NSToolbar(identifier: "SidePreferences")
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.contentViewController = SettingsSplitViewController()
            window.setContentSize(NSSize(width: 980, height: 680))
            window.minSize = NSSize(width: 900, height: 420)
            window.backgroundColor = DS.Color.canvas
            window.setFrameAutosaveName("SidePreferences")
            preferencesWindow = window
        }
        if preferencesWindow?.isVisible != true { preferencesWindow?.center() }
        preferencesWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow() -> NSWindow {
        // The seamless frame (Direction 02 §3.2): full-size content, no toolbar, the title bar
        // transparent and undrawn — `installChrome` finishes the job before the window shows.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Side"
        window.minSize = NSSize(width: 760, height: 560)
        // Appearance is a preference (Match System / Light / Dark) applied at the application
        // level, not forced dark per window as it was while dark was the only palette. Every
        // token is dynamic, so the window follows whatever NSApp.appearance resolves to.
        DS.Appearance.bootstrap()
        window.backgroundColor = DS.Color.canvas
        window.titlebarAppearsTransparent = true
        let shell = ShellViewController()
        window.contentViewController = shell
        shell.installChrome(in: window)
        window.delegate = self
        // We manage window lifetime ourselves via `windows`, not an NSWindowController — the
        // default `true` has AppKit *also* drop its own ownership on close, which races our
        // array's cleanup and produces exactly the garbage-address EXC_BAD_ACCESS this was
        // causing on window close.
        window.isReleasedWhenClosed = false
        return window
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windows.first?.makeKeyAndOrderFront(nil) }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let shell = sender.contentViewController as? ShellViewController else { return true }
        guard shell.hasUnsavedChanges else {
            shell.prepareForClose()
            return true
        }
        shell.confirmCloseAllUnsaved { [weak self] proceed in
            guard proceed else { return }
            shell.prepareForClose()
            self?.windows.removeAll { $0 === sender }
            sender.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows.removeAll { $0 === window }
    }

    /// Always runs every shell's `prepareForClose()` before actually terminating — not just on
    /// the individual-window-close path (`windowShouldClose`). Without this, quitting with no
    /// unsaved *editor* changes (the only thing `hasUnsavedChanges` checks) skipped
    /// `prepareForClose()` entirely, so `ProjectContextRegistry` never released and an
    /// `AgentRunner` mid-approval-pause never got the chance to write its synthetic "closed
    /// before decided" tool results — leaving `think.json` with an orphaned `tool_use` the
    /// Messages API rejects outright on the next launch.
    func applicationWillTerminate(_ notification: Notification) {
        ProjectContextRegistry.serveTerminalAgents(false)
        if relaunchWhenQuit { startRelaunchWaiter() }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !Self.isUITesting, !relaunchWhenQuit { startMenuBar() }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !Self.isUITesting { CrashReports.runEnded() }
        // Debugger servers (js-debug's node, Delve) don't end with their client.
        DAPSocketTransport.terminateAllServers()
        // The session index and usage are written a moment after they change; not after quit.
        JSONStore.flushPendingWrites()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let shells = windows.compactMap { $0.contentViewController as? ShellViewController }
        let dirtyShells = shells.filter { $0.hasUnsavedChanges }
        guard !dirtyShells.isEmpty else {
            shells.forEach { $0.prepareForClose() }
            return .terminateNow
        }
        confirmAll(dirtyShells) { proceed in
            if proceed { shells.forEach { $0.prepareForClose() } }
            // Cancelled at the prompt: no relaunch waits for a later quit.
            if !proceed { self.relaunchWhenQuit = false }
            NSApp.reply(toApplicationShouldTerminate: proceed)
        }
        return .terminateLater
    }

    /// The only signal that survives the app not being frontmost at all — everything else
    /// (stage badge, Tracks' pinned section, notifications) requires the app or a specific
    /// window/stage to already be in view. Summed across every open window; two windows on the
    /// same project double-count its tracks, an acceptable imprecision for a cosmetic badge.
    /// Every window's shell — the track pill's "Other projects" section reads across them.
    /// View › Toggle File Explorer, for the window in front, wherever its focus is.
    @objc func toggleFileExplorer(_ sender: Any?) {
        // The main window, wherever its focus is (the explorer included).
        (NSApp.mainWindow?.contentViewController as? ShellViewController)?.toggleFileExplorer()
    }

    var shellViewControllers: [ShellViewController] { windows.compactMap { $0.contentViewController as? ShellViewController } }

    func refreshDockBadge() {
        let total = windows.compactMap { $0.contentViewController as? ShellViewController }.reduce(0) { $0 + $1.needsYouCount }
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil
    }

    private func confirmAll(_ shells: [ShellViewController], completion: @escaping (Bool) -> Void) {
        var remaining = shells
        guard !remaining.isEmpty else { completion(true); return }
        let first = remaining.removeFirst()
        first.confirmCloseAllUnsaved { [weak self] proceed in
            guard proceed else { completion(false); return }
            self?.confirmAll(remaining, completion: completion)
        }
    }
}

@main
@MainActor
enum SideApplication {
    private static let appDelegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = appDelegate
        app.run()
    }
}
