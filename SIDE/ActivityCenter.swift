import AppKit
import SideAgents

/// The activity pill (prototype, 2026-11-04): "a glorified notification center" (the owner).
/// Whatever is happening, or wants you, somewhere you aren't looking, in any project and any
/// stage, gathered in one place you can jump from. It's in the bar only while there's something:
/// an agent working in a Terminal tab you're not on, one that finished there, an Agent turn on
/// another track, an update downloading.
@MainActor
final class ActivityCenter {
    static let shared = ActivityCenter()
    static let didChangeNotification = Notification.Name("SideActivityCenterDidChange")

    struct Item: Equatable {
        enum State: Equatable {
            case working
            case needsYou
            case finished
            case failed

            var word: String {
                switch self {
                case .working: return "Working"
                case .needsYou: return "Needs you"
                case .finished: return "Finished"
                case .failed: return "Failed"
                }
            }

            /// Needs-you first, then failures, then what finished, then what's working.
            var rank: Int {
                switch self {
                case .needsYou: return 0
                case .failed: return 1
                case .finished: return 2
                case .working: return 3
                }
            }

            var status: DS.StatusState {
                switch self {
                case .working: return .working
                case .needsYou: return .needsYou
                case .finished: return .verified
                case .failed: return .failed
                }
            }
        }

        enum Target: Equatable {
            case terminal(project: URL, session: UUID)
            case agent(project: URL, trackKey: String)
            case update
        }

        let id: String
        let state: State
        /// What it is: "Claude Code", "Agent on fix-login", "Side 0.5.0".
        let title: String
        /// Where: "audit-project · Refactor the parser".
        let place: String
        let program: String?
        let target: Target
        /// The program's own word for its state, when it reported one (OSC 7501): "Needs
        /// permission", "Has a question". Nil: the state's.
        var word: String? = nil
        /// The program's own line on what it wants or is doing ("Run swift test?"); untrusted text,
        /// shown plain. Empty when it said none.
        var reason: String = ""
        /// `place` in its parts: the project ("audit-project") and the tab or task ("Refactor the
        /// parser"). Empty for what has no project (an update).
        var project: String = ""
        var session: String = ""

        var stateWord: String { word ?? state.word }

        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.state == b.state && a.title == b.title && a.place == b.place && a.word == b.word && a.reason == b.reason
        }
    }

    private(set) var items: [Item] = []
    /// Items put away from the list, by id, in the state they were in: the same item in a new
    /// state (working again, then finished again) comes back.
    private var dismissed: [String: Item.State] = [:]
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// Starts gathering: on every terminal or agent change, and once a second for what has no
    /// notification of its own (a title spinner turning, a download's progress).
    func start() {
        guard timer == nil else { return }
        RunningServers.shared.start()
        let names: [Notification.Name] = [TerminalSessionManager.didChangeNotification, UpdateDriver.didChangeNotification, ReviewRequests.didChangeNotification,
                                          RunningServers.didChangeNotification,
                                          NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        var next: [Item] = []
        // The project window in front, if Side is: what it shows is in sight. Not the key window:
        // with Settings, the switcher or a popover key, the tab you were looking at counted as
        // out of sight, and the pill came and went with them (the owner, 2026-11-05).
        let front = NSApp.isActive ? ShellViewController.frontmost : nil
        for context in ProjectContextRegistry.openContexts() {
            let project = context.projectRoot
            let projectName = project.lastPathComponent
            let sessions = context.terminals.everySession()
            // Named as their tabs are: two Claude Codes are "Claude Code" and "Claude Code 2".
            let tabTitles = RunWorkspaceViewController.distinctTitles(sessions.map(\.title))
            for (session, tabTitle) in zip(sessions, tabTitles) {
                let vc = session.viewController
                // In sight: shown in the key window of an active Side. Anything else is out of sight.
                guard front?.isShowingTerminalSession(session.id) != true else { continue }
                // What's running is asked only of a terminal with something to report: it can read
                // the keeper's record from disk, and this runs every second.
                // An agent's request for review (`request_review`): the row says so, whatever else.
                let asked = ReviewRequests.shared.requests.isEmpty ? nil
                    : ReviewWorkspaceViewController.hookSessionID(of: session).flatMap(ReviewRequests.shared.request(forSession:))
                guard vc.isProgramWorking || vc.lastBellAt != nil || vc.turnFinishedAt != nil || !vc.programStatus.records.isEmpty || asked != nil else { continue }
                if let asked {
                    var item = Item(id: "term-\(session.id)", state: .needsYou, title: Self.programName(vc.runningProgramName), place: "\(projectName) \u{00B7} \(tabTitle)",
                                    program: vc.runningProgramName, target: .terminal(project: project, session: session.id))
                    item.word = "Asks for review"
                    item.reason = asked.summary.split(whereSeparator: \.isNewline).first.map(String.init) ?? asked.summary
                    item.project = Self.projectLine(projectName, session: session.id)
                    item.session = tabTitle
                    next.append(item)
                    continue
                }
                let program = vc.runningProgramName
                let name = Self.programName(program)
                let place = "\(projectName) \u{00B7} \(tabTitle)"
                // What the program says of itself (OSC 7501) comes first, with its reason.
                let reading = SessionRegistry.state(records: vc.programStatus, working: vc.isProgramWorking, news: vc.news, program: program)
                if reading.reported {
                    let reported: Item.State?
                    switch reading.state {
                    case .working: reported = .working
                    case .needsYou: reported = .needsYou
                    case .done: reported = .finished
                    case .failed: reported = .failed
                    case .idle: reported = nil
                    }
                    if let reported {
                        var item = Item(id: "term-\(session.id)", state: reported, title: name, place: place, program: program, target: .terminal(project: project, session: session.id))
                        item.project = Self.projectLine(projectName, session: session.id)
                        item.session = tabTitle
                        if case .needsYou(.some) = reading.state { item.word = reading.state.word }
                        item.reason = reading.message
                        next.append(item)
                    }
                    continue
                }
                let state: Item.State?
                switch vc.news {
                // It rang the bell and nobody has looked since: it wants you.
                case .needsYou: state = .needsYou
                case .finished: state = .finished
                // Output alone isn't a finished turn: an idle Claude Code redraws (a resize, a
                // reattach, its own updates), and that read as "finished" with nothing done (the
                // owner, 2026-11-05). Only a turn seen ending (`turnFinishedAt`) is.
                case nil: state = vc.isProgramWorking ? .working : nil
                }
                if let state {
                    var item = Item(id: "term-\(session.id)", state: state, title: name, place: place, program: program, target: .terminal(project: project, session: session.id))
                    item.project = Self.projectLine(projectName, session: session.id)
                    item.session = tabTitle
                    next.append(item)
                }
            }
            // Servers that stopped out of sight (SIDE_RFC_AGENTS_ANYWHERE.md, phase 3): what
            // stopped, where it was, and the last line it printed.
            let projectPath = project.standardizedFileURL.path
            for gone in RunningServers.shared.stopped where gone.project == projectPath {
                guard let tab = zip(sessions, tabTitles).first(where: { $0.0.id == gone.session }) else { continue }
                var item = Item(id: "stopped-\(gone.session)-\(Int(gone.at.timeIntervalSince1970))", state: .failed, title: gone.program,
                                place: "\(projectName) \u{00B7} \(tab.1)", program: gone.program, target: .terminal(project: project, session: gone.session))
                item.word = "Stopped"
                item.project = projectName
                item.session = "\(gone.program) in \(tab.1)"
                item.reason = [gone.address, gone.lastLine].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
                next.append(item)
            }
            // The project's own conversation (the base, "") and each track's.
            let conversations = [(key: "", intent: "Agent")] + context.trackStore.tracks.map { (key: $0.branchName, intent: $0.intent) }
            for track in conversations {
                guard let runner = context.runnerManager.existingRunner(forTrackKey: track.key) else { continue }
                let state: Item.State?
                switch runner.activity {
                case .working: state = .working
                case .needsYou: state = .needsYou
                case .failed: state = .failed
                case .doneUnread: state = .finished
                default: state = nil
                }
                guard let state else { continue }
                var item = Item(id: "agent-\(project.path)-\(track.key)", state: state, title: "Agent", place: "\(projectName) \u{00B7} \(track.intent)",
                                program: nil, target: .agent(project: project, trackKey: track.key))
                item.project = projectName
                item.session = track.intent
                next.append(item)
            }
        }
        // Put away, until it's something else.
        dismissed = dismissed.filter { id, state in next.contains { $0.id == id && $0.state == state } }
        next.removeAll { dismissed[$0.id] == $0.state }
        // An update downloading isn't listed: its own pill, beside this one, says so already.
        next.sort { ($0.state.rank, $0.title) < ($1.state.rank, $1.title) }
        guard next != items else { return }
        items = next
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    /// A row's project, with who started it when another agent did ("app · started by Claude
    /// Code (Fix login)", SIDE_RFC_AGENTS_ANYWHERE.md, phase 2c).
    static func projectLine(_ project: String, session: UUID) -> String {
        AgentStarts.shared.startedBy(session: session).map { "\(project) \u{00B7} started by \($0)" } ?? project
    }

    /// What a project has to say, if anything wants you there: its most pressing item that isn't
    /// just working (the project switcher's dots).
    func attention(forProject path: String) -> DS.StatusState? { attentionItem(forProject: path)?.state.status }

    /// What a project is doing that most wants saying, working included (the switcher's cards).
    func mostPressingItem(forProject path: String) -> Item? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        return items.first { item in
            switch item.target {
            case .terminal(let project, _), .agent(let project, _): return project.standardizedFileURL.path == target
            case .update: return false
            }
        }
    }

    /// The item behind `attention`, for its own word ("Finished", not the status's generic name).
    func attentionItem(forProject path: String) -> Item? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        return items.first { item in
            guard item.state != .working else { return false }
            switch item.target {
            case .terminal(let project, _), .agent(let project, _): return project.standardizedFileURL.path == target
            case .update: return false
            }
        }
    }

    /// The program as people call it: `claude` is Claude Code.
    static func programName(_ program: String?) -> String {
        program.map(ProgramMarks.displayName) ?? "Terminal"
    }

    /// Goes to the item: the window with its project (opening it if none has it), the stage, the tab.
    func go(to item: Item) {
        guard let delegate = AppDelegate.shared else { return }
        switch item.target {
        case .terminal(let project, let session):
            delegate.revealProject(project) { $0.revealTerminalSession(session) }
        case .agent(let project, let trackKey):
            delegate.revealProject(project) { $0.revealAgent(trackKey: trackKey) }
        case .update:
            break
        }
        refresh()
    }

    // MARK: Actions on an item (the activity list's, on hover)

    /// A session another agent started can be stopped from the list (SIDE_RFC_AGENTS_ANYWHERE.md,
    /// decision 3): its tab closes, ending what runs there.
    func canStop(_ item: Item) -> Bool {
        guard case .terminal(_, let id) = item.target else { return false }
        return AgentStarts.shared.startedBy(session: id) != nil && item.state != .finished && item.state != .failed
    }

    func stop(_ item: Item) {
        guard canStop(item), case .terminal(let project, let id) = item.target else { return }
        let path = project.standardizedFileURL.path
        guard let context = ProjectContextRegistry.openContexts().first(where: { $0.projectRoot.standardizedFileURL.path == path }),
              let session = context.terminals.everySession().first(where: { $0.id == id }) else { return }
        context.terminals.removeSession(session)
        refresh()
    }

    /// Something that has ended can be put away; something working or waiting on you can't.
    func canDismiss(_ item: Item) -> Bool { item.state == .finished || item.state == .failed }

    func dismiss(_ item: Item) {
        dismissed[item.id] = item.state
        refresh()
    }

    /// The agent session behind a finished terminal item, when it changed something that's in
    /// Changes' queue: Review goes there.
    func reviewSession(of item: Item) -> (project: URL, session: String)? {
        guard item.state == .finished || item.state == .failed || item.word == "Asks for review", case .terminal(let project, let id) = item.target,
              let session = ProjectContextRegistry.openContexts().lazy.compactMap({ $0.terminals.everySession().first { $0.id == id } }).first,
              let hookID = ReviewWorkspaceViewController.hookSessionID(of: session) else { return nil }
        let folder = HookInbox.shared.sessions.sessions[hookID]?.cwd.map { URL(fileURLWithPath: $0) } ?? project
        guard Attribution.shared.hasLines(bySession: hookID, in: folder) else { return nil }
        return (project, hookID)
    }

    /// Changes, with the session's entry chosen; the item is dealt with.
    func review(_ item: Item) {
        guard let target = reviewSession(of: item), let delegate = AppDelegate.shared else { return }
        dismissed[item.id] = item.state
        ReviewRequests.shared.clear(session: target.session)
        delegate.revealProject(target.project) { $0.revealReview(ofSession: target.session) }
        refresh()
    }

    /// The project an item happens in; nil for one that's Side's own (an update).
    static func project(of item: Item) -> URL? {
        switch item.target {
        case .terminal(let project, _), .agent(let project, _): return project.standardizedFileURL
        case .update: return nil
        }
    }

    /// The projects the pill shows marks for: each once, most pressing first, at most `limit`,
    /// leaving out the window's own (you know where you are).
    static func projects(of items: [Item], except current: URL?, limit: Int = 3) -> [URL] {
        let here = current?.standardizedFileURL.path
        var seen: Set<String> = []
        var projects: [URL] = []
        for item in items {
            guard let project = project(of: item), project.path != here, seen.insert(project.path).inserted else { continue }
            projects.append(project)
            if projects.count == limit { break }
        }
        return projects
    }

    static func icon(for item: Item) -> NSImage {
        switch item.target {
        case .terminal: return ProgramMarks.image(forProgram: item.program)
        case .agent: return DS.Glyph.image(named: ShellViewController.Stage.think.symbol) ?? NSImage()
        case .update: return NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil) ?? NSImage()
        }
    }
}

/// The pill itself, beside search: the most pressing item in a few words, and its state's mark.
/// Clicking opens the list.
@MainActor
final class ActivityPill {
    let view: GlassPill
    private var popover: NSPopover?
    private var observer: NSObjectProtocol?
    /// The window's project: activity there needs no mark (the owner, 2026-11-07).
    var currentProject: (() -> URL?)?
    /// Where the activity is: the projects' marks, overlapping, before the state's mark.
    private let projectMarks = NSImageView()
    private var shownProjects: [URL] = []

    init(glass: Bool, height: CGFloat) {
        view = GlassPill(height: height, glass: glass)
        projectMarks.translatesAutoresizingMaskIntoConstraints = false
        projectMarks.imageScaling = .scaleNone
        projectMarks.isHidden = true
        view.row.insertView(projectMarks, at: 0, in: .center)
        view.setShown(false, animated: false)
        view.onClick = { [weak self] in self?.togglePopover() }
        observer = NotificationCenter.default.addObserver(forName: ActivityCenter.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(animated: true) }
        }
        ActivityCenter.shared.start()
        SessionRegistry.shared.start()
        refresh(animated: false)
    }

    /// "Claude Code finished": the most pressing item. The rest are counted beside it ("+2").
    static func summary(_ items: [ActivityCenter.Item]) -> String {
        guard let first = items.first else { return "" }
        return first.state == .working ? "\(first.title) working" : "\(first.title) \(first.stateWord.lowercased())"
    }

    func refresh(animated: Bool) {
        let items = ActivityCenter.shared.items
        // First: the room kept for the words counts the marks beside them.
        setProjects(ActivityCenter.projects(of: items, except: currentProject?()))
        if let first = items.first {
            let mark: GlassPill.Mark = first.state == .working ? .ring(fraction: nil) : .dot(first.state.status)
            view.set(title: Self.summary(items), mark: mark)
            view.setCount(items.count - 1)
            // As wide as its longest state, so "working" turning "finished" doesn't resize it.
            let states: [ActivityCenter.Item.State] = [.working, .needsYou, .finished, .failed]
            view.reserveWidth(for: states.map { Self.summary([ActivityCenter.Item(id: "", state: $0, title: first.title, place: "", program: nil, target: .update)]) }
                .max { GlassPill.measure($0) < GlassPill.measure($1) })
            view.toolTip = items.map { "\($0.title) \u{2014} \($0.stateWord), \($0.place)" + ($0.reason.isEmpty ? "" : ": \($0.reason)") }.joined(separator: "\n")
        }
        view.setShown(!items.isEmpty, animated: animated)
        if items.isEmpty { popover?.close() }
        (popover?.contentViewController as? ActivityListViewController)?.reload()
    }

    private func togglePopover() {
        if let popover, popover.isShown { popover.close(); return }
        // One thing to say: a click goes there. A list is for choosing among several.
        let items = ActivityCenter.shared.items
        if items.count == 1, let only = items.first {
            ActivityCenter.shared.go(to: only)
            return
        }
        let content = ActivityListViewController()
        content.onPick = { [weak self] item in
            self?.popover?.close()
            ActivityCenter.shared.go(to: item)
        }
        content.onReview = { [weak self] item in
            self?.popover?.close()
            ActivityCenter.shared.review(item)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = content
        self.popover = popover
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }

    private func setProjects(_ projects: [URL]) {
        guard projects != shownProjects else { return }
        shownProjects = projects
        // Marks coming, going or changing: the pill crossfades and springs to its new width.
        if view.window != nil, !view.isHidden { DS.Motion.crossfade(view.row) }
        let marks = projects.map { Self.projectMark($0) }
        projectMarks.image = marks.isEmpty ? nil : Self.stacked(marks)
        if view.window != nil, !view.isHidden, projectMarks.isHidden != marks.isEmpty {
            DS.Motion.animate(DS.Motion.snappy) {
                projectMarks.isHidden = marks.isEmpty
                view.superview?.layoutSubtreeIfNeeded()
            }
        } else {
            projectMarks.isHidden = marks.isEmpty
        }
        let names = projects.map(\.lastPathComponent)
        projectMarks.setAccessibilityLabel(names.isEmpty ? nil : "In \(ListFormatter.localizedString(byJoining: names))")
    }

    static let markSize: CGFloat = 18

    /// A project's mark: its logo, else its symbol on a tile. Looked up, never made: a project
    /// shows in the activity only once it's open, so it has a space.
    static func projectMark(_ project: URL, size: CGFloat = markSize) -> NSImage {
        let space = ProjectSpaces.shared.spaces.first { $0.url.standardizedFileURL.path == project.standardizedFileURL.path }
        let logo = space?.logoPath.flatMap { ProjectLogo.chosen(URL(fileURLWithPath: $0), size: size) } ?? ProjectLogo.image(for: project, size: size)
        guard let logo else { return tile(symbol: space?.symbol ?? "folder.fill", color: space?.color ?? .systemGray, size: size) }
        return fillsItsSquare(logo) ? logo : onTile(logo, size: size)
    }

    /// A logo whose edges are see-through (a bare glyph, not an app-style square): on the
    /// tile a symbol gets, inset a little, so it has an edge of its own. Bare, such logos ran
    /// into each other in the deck (the owner, 2026-11-23).
    static func onTile(_ logo: NSImage, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let tile = NSBezierPath(roundedRect: rect, xRadius: size * 0.225, yRadius: size * 0.225)
            DS.Color.raised.setFill()
            tile.fill()
            logo.draw(in: rect.insetBy(dx: size * 0.14, dy: size * 0.14), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    /// Whether a logo is opaque along its edges, away from the corners a rounded square leaves
    /// clear: then it's its own tile.
    static func fillsItsSquare(_ logo: NSImage) -> Bool {
        let side = 32
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return true }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        logo.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let along = [side / 3, side / 2, side * 2 / 3]
        let points = along.flatMap { [(1, $0), (side - 2, $0), ($0, 1), ($0, side - 2)] }
        return points.allSatisfy { (rep.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 0) > 0.9 }
    }

    /// The list's mark for an item: its project's, with what's running there (Claude Code's
    /// mark, the Agent's) on a small disc at the corner. Side's own items keep their icon.
    static func listMark(for item: ActivityCenter.Item, size: CGFloat = 22) -> NSImage {
        let program = ActivityCenter.icon(for: item)
        guard let project = ActivityCenter.project(of: item) else { return program }
        let base = projectMark(project, size: size)
        let badge = size * 0.55
        return NSImage(size: NSSize(width: size + 3, height: size + 3), flipped: false) { _ in
            base.draw(in: NSRect(x: 0, y: 3, width: size, height: size))
            let disc = NSRect(x: size + 3 - badge, y: 0, width: badge, height: badge)
            DS.Color.raised.setFill()
            NSBezierPath(ovalIn: disc).fill()
            let glyph = disc.insetBy(dx: badge * 0.17, dy: badge * 0.17)
            if program.isTemplate {
                // A symbol: drawn in the secondary color, as the row's icon was.
                let tinted = NSImage(size: glyph.size, flipped: false) { rect in
                    program.draw(in: rect)
                    NSColor.secondaryLabelColor.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: glyph)
            } else {
                program.draw(in: glyph)
            }
            return true
        }
    }

    /// A project with no logo: its symbol on a tile of its color, the shape a logo has, so marks
    /// overlap the same way whatever they are. Bare, two symbols ran into each other.
    static func tile(symbol: String, color: NSColor, size: CGFloat = markSize) -> NSImage {
        let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size * 0.5, weight: .semibold).applying(.init(paletteColors: [color])))
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            // Opaque, so a card behind doesn't show through it: the surface, then the tint.
            let tile = NSBezierPath(roundedRect: rect, xRadius: size * 0.225, yRadius: size * 0.225)
            DS.Color.raised.setFill()
            tile.fill()
            color.withAlphaComponent(0.2).setFill()
            tile.fill()
            if let glyph {
                let fit = glyph.size
                glyph.draw(in: NSRect(x: (size - fit.width) / 2, y: (size - fit.height) / 2, width: fit.width, height: fit.height))
            }
            return true
        }
    }
    /// How far each card behind shows past the one in front of it.
    static let markPeek: CGFloat = 6

    /// The marks as a deck (after Rex's, 2026-11-07): the most pressing in front at full size,
    /// each one behind it smaller and peeking out on the trailing side, with a soft shadow
    /// between them for depth.
    static func stacked(_ marks: [NSImage]) -> NSImage {
        let size = markSize, peek = markPeek, margin: CGFloat = 2
        let count = marks.count
        let canvas = NSSize(width: size + peek * CGFloat(max(count - 1, 0)) + 2 * margin, height: size + 2 * margin)
        return NSImage(size: canvas, flipped: false) { _ in
            for (index, mark) in marks.enumerated().reversed() {
                let side = size * (1 - 0.12 * CGFloat(index))
                let rect = NSRect(x: margin + size + peek * CGFloat(index) - side, y: margin + (size - side) / 2, width: side, height: side)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
                shadow.shadowBlurRadius = 2.5
                shadow.shadowOffset = NSSize(width: 1, height: -0.5)
                shadow.set()
                // Further back, a little fainter: the eye reads it as behind.
                mark.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1 - 0.12 * CGFloat(index))
                NSGraphicsContext.restoreGraphicsState()
            }
            return true
        }
    }

    var projectsForTesting: [String] { shownProjects.map(\.lastPathComponent) }

    var popoverForTesting: NSPopover? { popover }
    func clickForTesting() { togglePopover() }
}

/// The list the pill opens: each item with its program's mark, what it is, where, and its state.
/// A row goes there.
@MainActor
final class ActivityListViewController: NSViewController {
    var onPick: ((ActivityCenter.Item) -> Void)?
    var onReview: ((ActivityCenter.Item) -> Void)?
    private let stack = NSStackView()
    private(set) var rows: [ActivityRow] = []

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.xxs
        stack.edgeInsets = NSEdgeInsets(top: DS.Spacing.m, left: DS.Spacing.s, bottom: DS.Spacing.m, right: DS.Spacing.s)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor), stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            root.widthAnchor.constraint(equalToConstant: 340),
        ])
        view = root
        reload()
    }

    /// Each item's state at the last reload: one that went from working to finished plays
    /// its finish on the rebuilt row.
    private var lastStates: [String: ActivityCenter.Item.State] = [:]

    func reload() { reload(items: ActivityCenter.shared.items) }

    func reload(items: [ActivityCenter.Item]) {
        guard isViewLoaded else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let center = ActivityCenter.shared
        let actions = items.map { (review: center.reviewSession(of: $0) != nil, dismiss: center.canDismiss($0), stop: center.canStop($0)) }
        // One column for the states, as wide as the widest (or the actions shown in its place on
        // hover), so every dot lines up.
        // As wide as the widest state, not the hover actions: those come over the row's end
        // and the words give way to them then (the owner, 2026-12-01: room kept for buttons
        // only seen on hover was a column of white).
        let stateWidth = items.map { ActivityRow.stateLabel(for: $0).fittingSize.width }.max() ?? 0
        rows = []
        for (item, action) in zip(items, actions) {
            let row = ActivityRow(item: item, stateWidth: stateWidth, canReview: action.review, canDismiss: action.dismiss, canStop: action.stop)
            row.onPick = { [weak self] in self?.onPick?(item) }
            row.onStop = { center.stop(item) }
            row.onReview = { [weak self] in self?.onReview?(item) }
            row.onDismiss = { center.dismiss(item) }
            rows.append(row)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -DS.Spacing.s * 2).isActive = true
            if lastStates[item.id] == .working, item.state == .finished { row.resolveFromWorking() }
        }
        lastStates = Dictionary(items.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
    }
}

/// One item: mark, title over place, state on the trailing edge; the selected capsule on hover,
/// and the row's actions (Review, Dismiss) in the state's place while the pointer is on it.
@MainActor
final class ActivityRow: NSView {
    var onPick: (() -> Void)?
    var onReview: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onStop: (() -> Void)?
    private let item: ActivityCenter.Item
    private let state: DS.StatusLabel
    private let actions = NSStackView()
    private var rowTrailing: NSLayoutConstraint?
    private var hovered = false {
        didSet {
            needsDisplay = true
            let showsActions = hovered && !actions.arrangedSubviews.isEmpty
            actions.isHidden = !showsActions
            // The words make way for the actions, never running under them (the owner,
            // 2026-11-23); at rest they have the row (2026-12-01).
            rowTrailing?.constant = -DS.Spacing.m - (showsActions ? actions.fittingSize.width + DS.Spacing.s : 0)
            state.alphaValue = showsActions ? 0 : 1
        }
    }

    private static func reviewButton() -> NSButton {
        let button = NSButton(title: "Review", target: nil, action: nil)
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = DS.Text.caption()
        return button
    }
    private static let dismissDiameter: CGFloat = 18

    private static func stopButton() -> NSButton {
        let button = NSButton(title: "Stop", target: nil, action: nil)
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = DS.Text.caption()
        return button
    }

    /// The room the actions take, for the list's state column.
    static func actionsWidth(review: Bool, dismiss: Bool, stop: Bool = false) -> CGFloat {
        var parts: [CGFloat] = []
        if stop { parts.append(stopButton().fittingSize.width) }
        if review { parts.append(reviewButton().fittingSize.width) }
        if dismiss { parts.append(dismissDiameter) }
        return parts.reduce(0, +) + CGFloat(max(parts.count - 1, 0)) * DS.Spacing.s
    }

    /// The row's two lines: what it is, then where and what it last said. Named for its tab or
    /// task, not its program: the mark's corner already says Claude Code, and every row saying
    /// it again cost a line each (the owner, 2026-12-01).
    static func lines(for item: ActivityCenter.Item) -> (headline: String, detail: String) {
        let headline = item.session.isEmpty ? item.title : item.session
        let detail = [item.project.isEmpty ? item.place : item.project, item.reason].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
        return (headline, detail)
    }

    /// The state at the row's end: a dot, with a word only where the dot can't say it alone
    /// (needs you, failed, a program's own word). "Finished" on every row took the room the
    /// words wanted (the owner, 2026-12-01).
    static func stateLabel(for item: ActivityCenter.Item) -> DS.StatusLabel {
        let label = DS.StatusLabel(state: item.state.status, text: item.stateWord)
        let plain = item.word == nil && (item.state == .finished || item.state == .working)
        label.label.isHidden = plain
        label.setAccessibilityLabel(item.stateWord)
        label.toolTip = item.stateWord
        return label
    }

    init(item: ActivityCenter.Item, stateWidth: CGFloat, canReview: Bool = false, canDismiss: Bool = false, canStop: Bool = false) {
        self.item = item
        state = Self.stateLabel(for: item)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        // Where it is, with what's running there on its corner (the owner, 2026-11-07).
        let icon = NSImageView(image: ActivityPill.listMark(for: item))
        icon.imageScaling = .scaleProportionallyDown
        let lines = Self.lines(for: item)
        let title = NSTextField(labelWithString: lines.headline)
        title.font = DS.Text.body(.medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let place = NSTextField(labelWithString: lines.detail)
        place.font = DS.Text.caption()
        place.textColor = .secondaryLabelColor
        place.lineBreakMode = .byTruncatingTail
        place.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toolTip = ([item.title, item.place, item.reason].filter { !$0.isEmpty }).joined(separator: "\n")
        let words = NSStackView(views: [title, place])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 1
        // The state never gives way to a long title: it's what the row is for.
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        state.label.setContentCompressionResistancePriority(.required, for: .horizontal)
        // Its column is as wide as the list's widest state or actions; the state sits at its end.
        let stateColumn = NSView()
        stateColumn.translatesAutoresizingMaskIntoConstraints = false
        stateColumn.addSubview(state)
        NSLayoutConstraint.activate([
            stateColumn.widthAnchor.constraint(equalToConstant: ceil(stateWidth)),
            state.trailingAnchor.constraint(equalTo: stateColumn.trailingAnchor),
            state.centerYAnchor.constraint(equalTo: stateColumn.centerYAnchor),
            stateColumn.heightAnchor.constraint(greaterThanOrEqualTo: state.heightAnchor),
        ])
        // On hover, where the state was: Review, then the ×.
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = DS.Spacing.s
        actions.isHidden = true
        actions.translatesAutoresizingMaskIntoConstraints = false
        if canStop {
            let stop = Self.stopButton()
            stop.target = self
            stop.action = #selector(stopTapped)
            stop.toolTip = "Stop it: its tab closes"
            actions.addArrangedSubview(stop)
        }
        if canReview {
            let review = Self.reviewButton()
            review.target = self
            review.action = #selector(reviewTapped)
            review.toolTip = "Review what it changed"
            actions.addArrangedSubview(review)
        }
        if canDismiss {
            let dismiss = DS.CircleButton(symbol: "xmark", diameter: Self.dismissDiameter, label: "Dismiss")
            dismiss.target = self
            dismiss.action = #selector(dismissTapped)
            dismiss.toolTip = "Dismiss"
            actions.addArrangedSubview(dismiss)
        }
        let row = NSStackView(views: [icon, words, NSView(), stateColumn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DS.Spacing.m
        row.translatesAutoresizingMaskIntoConstraints = false
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(row)
        addSubview(actions)
        let trailing = row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m)
        rowTrailing = trailing
        NSLayoutConstraint.activate([
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 25), icon.heightAnchor.constraint(equalToConstant: 25),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.m),
            trailing,
            row.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.s),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.s),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(item.title), \(item.stateWord), \(item.place)" + (item.reason.isEmpty ? "" : ", \(item.reason)"))
        var custom: [NSAccessibilityCustomAction] = []
        if canStop { custom.append(NSAccessibilityCustomAction(name: "Stop") { [weak self] in self?.onStop?(); return true }) }
        if canReview { custom.append(NSAccessibilityCustomAction(name: "Review") { [weak self] in self?.onReview?(); return true }) }
        if canDismiss { custom.append(NSAccessibilityCustomAction(name: "Dismiss") { [weak self] in self?.onDismiss?(); return true }) }
        setAccessibilityCustomActions(custom)
    }

    func resolveFromWorking() { state.resolveFromWorking() }
    var dotPhaseForTesting: String { state.dot.phaseForTesting }

    @objc private func reviewTapped() { onReview?() }
    @objc private func stopTapped() { onStop?() }
    @objc private func dismissTapped() { onDismiss?() }

    /// UI testing: the pointer over the row, and what it then offers.
    func hoverForTesting(_ on: Bool) { hovered = on }
    var actionsFrameForTesting: NSRect { actions.frame }
    var linesForTesting: [String] { [Self.lines(for: item).headline, Self.lines(for: item).detail] }
    /// The state's word as shown; "" for the dot alone.
    var stateWordForTesting: String { state.label.isHidden ? "" : state.label.stringValue }
    var stateFrameForTesting: NSRect { state.convert(state.bounds, to: self) }
    var actionsForTesting: [String] {
        actions.isHidden ? [] : actions.arrangedSubviews.map { $0 is DS.CircleButton ? "Dismiss" : ($0 as? NSButton)?.title ?? "?" }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() } }
    override func accessibilityPerformPress() -> Bool { onPick?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        guard hovered else { return }
        DS.Color.selectedCapsule.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: DS.Radius.control + 2, yRadius: DS.Radius.control + 2).fill()
    }
}
