import AppKit
import SideAgents

/// How a change reads, in words (SIDE_RFC_CHANGES_LEDGER.md, phase 2). Pure, so it's tested
/// without a window. Evidence is said literally: what ran and how it ended, never "correct".
enum ChangeWords {
    static func verdict(_ change: Change) -> (text: String, state: DS.StatusState) {
        let prefix = change.inProgress && !change.plain ? "In progress \u{00B7} " : ""
        if change.session == nil { return ("By commit only", .idle) }
        switch change.verdict {
        case .tested: return (prefix + "Tested", .verified)
        case .failing: return (prefix + "Tests failing", .failed)
        case .editedAfterTest: return (prefix + "Edited after its last test", .needsYou)
        case .built: return (prefix + "Built, not tested", .idle)
        case .nothingRun: return (prefix + "Nothing was run", .needsYou)
        }
    }

    /// "+856 −1,113", or "3 files" when no lines are counted (binary files, nothing yet).
    static func size(_ footprint: Footprint?) -> String {
        guard let footprint, !footprint.files.isEmpty else { return "" }
        if footprint.added + footprint.removed == 0 { return count(footprint.files.count, "file") }
        return "+\(footprint.added.formatted()) \u{2212}\(footprint.removed.formatted())"
    }

    static func fileList(_ paths: [String]) -> String {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        switch names.count {
        case 0: return "these files"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more"
        }
    }

    /// "About your change to Session.swift, lines 40–52: …"
    static func lineComment(_ comment: String, path: String, lines: ClosedRange<Int>) -> String {
        let place = lines.count == 1 ? "line \(lines.lowerBound)" : "lines \(lines.lowerBound)\u{2013}\(lines.upperBound)"
        return "About your change to \(path), \(place): \(comment.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// Explain it back: the person's account of a change, for its agent to correct.
    static func explanation(_ text: String, about change: Change) -> String {
        "Here is what I understand your change \u{201C}\(change.title)\u{201D} to do: \(text)\nCorrect anything I got wrong and say what I missed, briefly; if it\u{2019}s right, say so. Don\u{2019}t change any code."
    }

    /// What another agent is asked for a second reading: the change, where to read it, what was
    /// asked for, and what to say. Not the author's own account, which it would tend to agree
    /// with; and nothing that changes a file.
    static func secondReading(_ change: Change, summary: Bool, files: [String]) -> String {
        var prompt = "Read one change in this folder and tell me what you make of it. Do not edit, stage or commit anything, and run nothing that changes files.\n\nThe change: \u{201C}\(change.title)\u{201D}. "
        if !change.commits.isEmpty {
            prompt += "\(change.commits.count == 1 ? "Its commit is" : "Its commits are") \(change.commits.map { String($0.sha.prefix(12)) }.joined(separator: " ")): read \(change.commits.count == 1 ? "it" : "them") with git show."
        } else if change.plain {
            prompt += "This folder has no git repository. Its files are \(files.isEmpty ? "not recorded; ask me which" : files.joined(separator: ", "))."
        } else {
            prompt += "It isn\u{2019}t committed\(files.isEmpty ? ": read it with git status and git diff." : ". Its files are \(files.joined(separator: ", ")): read them with git diff.")"
        }
        if let asked = change.requests.first?.text, !asked.isEmpty { prompt += "\nWhat was asked for: \u{201C}\(asked.count > 600 ? String(asked.prefix(600)) + "\u{2026}" : asked)\u{201D}" }
        prompt += summary
            ? "\n\nSay in a few plain sentences what it does and why, then list what a person should look at first, with file and line."
            : "\n\nSay, briefly: what it does; anything that looks wrong, risky or unfinished, with file and line; and what it leaves untested. If you find nothing, say so plainly. This is a second opinion for the person, who decides."
        return prompt
    }

    /// "a, b, c and 4 more".
    static func names(_ items: [String]) -> String {
        items.count <= 4 ? items.joined(separator: ", ") : items.prefix(3).joined(separator: ", ") + " and \(items.count - 3) more"
    }

    static func count(_ number: Int, _ noun: String) -> String { "\(number.formatted()) \(noun)\(number == 1 ? "" : "s")" }

    /// One line per kind of evidence: "Tests", "4 runs, 1 failed along the way; the last
    /// succeeded at 14:02", and the last run's command.
    static func evidence(_ change: Change, time: (Date) -> String = ChangeWords.time) -> [(kind: String, text: String, command: String, ok: Bool)] {
        let names: [(Change.Evidence.Kind, String)] = [(.test, "Tests"), (.build, "Builds"), (.check, "Checks")]
        return names.compactMap { kind, name in
            let runs = change.evidence.filter { $0.kind == kind }
            guard let last = runs.last else { return nil }
            let failed = runs.dropLast().filter { !$0.ok }.count
            var text = count(runs.count, "run")
            if failed > 0 { text += ", \(failed) failed along the way" }
            text += runs.count == 1 ? "; it \(last.ok ? "succeeded" : "failed") at \(time(last.at))" : "; the last \(last.ok ? "succeeded" : "failed") at \(time(last.at))"
            if kind == .test, last.ok, let edit = change.lastEditAt, edit > last.at { text += ", before the last edit" }
            return (name, text, ChangeLedger.firstLine(last.command), last.ok)
        }
    }

    /// What the agent says it did: its commits' subjects after their titles, else its last reply.
    static func account(_ change: Change) -> String {
        let told = change.commits.compactMap { commit in
            commit.subject.range(of: ": ").map { String(commit.subject[$0.upperBound...]) }
        }.filter { !$0.isEmpty }
        // A commit's subject reads "What changed: why", so what follows the colon starts small.
        if !told.isEmpty { return told.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: "\n\n") }
        if !change.account.isEmpty { return change.account }
        return change.session == nil ? "Committed by \(change.commits.first?.author ?? "someone") outside any session Side saw." : "It left no account."
    }

    /// The sentence above the list. `since` nil (the first look): everything listed.
    static func digest(_ changes: [Change], since: Date?) -> String {
        let fresh = since.map { date in changes.filter { $0.endedAt > date } } ?? changes
        guard !fresh.isEmpty else { return since == nil ? "" : "Nothing new since you last looked." }
        let sessions = Set(fresh.compactMap(\.session)).count
        var sentence = (since == nil ? "" : "Since you last looked: ") + count(fresh.count, "change")
        if sessions > 0 { sentence += " from \(count(sessions, "session"))" }
        sentence += "."
        return sentence + checked(fresh)
    }

    /// " 2 were tested after their last edit; 1 ran nothing.": how sessions' changes were checked.
    static func checked(_ changes: [Change]) -> String {
        let tested = changes.filter { $0.session != nil && $0.verdict == .tested }.count
        let nothing = changes.filter { $0.session != nil && $0.verdict == .nothingRun }.count
        let failing = changes.filter { $0.session != nil && $0.verdict == .failing }.count
        let after = changes.filter { $0.session != nil && $0.verdict == .editedAfterTest }.count
        var parts: [String] = []
        if tested > 0 { parts.append("\(tested) \(tested == 1 ? "was" : "were") tested after \(tested == 1 ? "its" : "their") last edit") }
        if failing > 0 { parts.append("\(failing) \(failing == 1 ? "has" : "have") failing tests") }
        if after > 0 { parts.append("\(after) \(after == 1 ? "was" : "were") edited after \(after == 1 ? "its" : "their") last test") }
        if nothing > 0 { parts.append("\(nothing) ran nothing") }
        return parts.isEmpty ? "" : " " + parts.joined(separator: "; ") + "."
    }

    // MARK: Pushing (phase 3): the one step Side can't take back, so it says what's leaving.

    /// The changes a push would publish: those with a commit the remote doesn't have.
    static func unpushed(_ changes: [Change], commits: [String]) -> [Change] {
        let leaving = Set(commits)
        return changes.filter { change in change.commits.contains { leaving.contains($0.sha) } }
    }

    /// Those worth a look before they leave: a session's, never opened here, and either not
    /// tested after its last edit or with something Side flags (`signals`, by change).
    static func unlooked(_ changes: [Change], opened: Set<String>, signals: [String: [ChangeSignal]] = [:]) -> [Change] {
        changes.filter { $0.session != nil && !opened.contains($0.id) && ($0.verdict != .tested || signals[$0.id]?.isEmpty == false) }
    }

    /// "Tested · removes tests": how it was checked, then what's flagged in it.
    static func verdict(_ change: Change, signals: [ChangeSignal]) -> String {
        ([verdict(change).text] + signals.map(\.label)).joined(separator: " \u{00B7} ")
    }

    /// The line under the digest; empty when there's nothing to push. `changes` are the unpushed.
    static func push(_ state: ChangeActions.PushState, changes: [Change], opened: Set<String>, signals: [String: [ChangeSignal]] = [:]) -> String {
        let commits = state.unpushed.count
        guard commits > 0 else { return "" }
        if state.remoteOnly > 0 {
            return "\(state.remote) has \(count(state.remoteOnly, "commit")) \(state.branch) doesn\u{2019}t. Bring \(state.remoteOnly == 1 ? "it" : "them") in before pushing."
        }
        guard !changes.isEmpty else { return "\(count(commits, "commit")) \(commits == 1 ? "isn\u{2019}t" : "aren\u{2019}t") on \(state.remote) yet." }
        var sentence = "\(count(changes.count, "change")) \(changes.count == 1 ? "isn\u{2019}t" : "aren\u{2019}t") on \(state.remote) yet." + checked(changes)
        let unlooked = unlooked(changes, opened: opened, signals: signals)
        if !unlooked.isEmpty {
            let one = unlooked.count == 1
            // Said of the untested alone when that is all of them; else of both kinds.
            let why = unlooked.allSatisfy { $0.verdict != .tested } ? "that \(one ? "wasn\u{2019}t" : "weren\u{2019}t") tested" : "worth a look first"
            sentence += " You haven\u{2019}t opened \(unlooked.count) \(why)."
        }
        return sentence
    }

    /// What the push's sheet says: how much leaves, for where, and which changes nobody checked.
    static func pushWarning(_ state: ChangeActions.PushState, changes: [Change], opened: Set<String>, inProgress: Int, signals: [String: [ChangeSignal]] = [:]) -> String {
        let commits = count(state.unpushed.count, "commit")
        var text = "Publishes \(changes.isEmpty ? commits : "\(count(changes.count, "change")) (\(commits))") to \(state.destination). Anyone with access to that repository can see them, and Side can\u{2019}t take a push back."
        let unlooked = unlooked(changes, opened: opened, signals: signals)
        if !unlooked.isEmpty {
            text += unlooked.allSatisfy { $0.verdict != .tested }
                ? "\n\nNot tested after \(unlooked.count == 1 ? "its" : "their") last edit, and not opened by you:"
                : "\n\nWorth a look first, and not opened by you:"
            for change in unlooked.prefix(5) { text += "\n\u{2022} \(change.title) (\(verdict(change, signals: signals[change.id] ?? []).lowercased()))" }
            if unlooked.count > 5 { text += "\n\u{2022} and \(unlooked.count - 5) more" }
        }
        if inProgress > 0 { text += "\n\n\(count(inProgress, "change")) in progress \(inProgress == 1 ? "isn\u{2019}t" : "aren\u{2019}t") committed and \(inProgress == 1 ? "stays" : "stay") here." }
        return text
    }

    /// The changes by day, newest first: "Today", "Yesterday", then the date.
    static func days(_ changes: [Change], now: Date = Date(), calendar: Calendar = .current) -> [(title: String, changes: [Change])] {
        var days: [(title: String, changes: [Change])] = []
        var last: Date?
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        for change in changes {
            let day = calendar.startOfDay(for: change.endedAt)
            if day != last {
                let ago = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day ?? 0
                days.append((ago == 0 ? "Today" : ago == 1 ? "Yesterday" : formatter.string(from: day), []))
                last = day
            }
            days[days.count - 1].changes.append(change)
        }
        return days
    }

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// "Today 14:02–14:31 · Claude Code · committed 6eb7438 · +274 −11 in 5 files".
    static func meta(_ change: Change, footprint: Footprint?) -> String {
        let began = time(change.startedAt), ended = time(change.endedAt)
        var parts = [began == ended ? ended : "\(began)\u{2013}\(ended)"]
        parts.append(change.agent.map(ProgramMarks.displayName) ?? change.commits.first?.author ?? "")
        if !change.plain { parts.append(change.inProgress ? "not committed" : "committed " + change.commits.map { String($0.sha.prefix(7)) }.joined(separator: " ")) }
        if let footprint, !footprint.files.isEmpty {
            let lines = footprint.added + footprint.removed == 0 ? "" : "\(size(footprint)) in "
            parts.append(lines + count(footprint.files.count, "file"))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
    }
}

/// Changes as the record of work (SIDE_RFC_CHANGES_LEDGER.md, phase 2): every change made in the
/// checkout, newest first, under a sentence saying what's new; a change opens as a page (what
/// was asked, what the agent says it did, what was run to check it, what it touched) with its
/// diff one switch away. In a folder with no repository a change is a session's whole work
/// there, measured in a history Side keeps outside the folder.
final class ChangesLedgerViewController: NSViewController, StageChromeProviding {
    /// The widest the list and a page's text run: past this a line is too long to read.
    static let columnWidth: CGFloat = 760
    static let listLimit = 200

    var topRowContent: NSView? { nil }
    var scrollViewUnderTopRow: NSScrollView? { nil }
    func setAccessoriesDocked(_ docked: Bool) {}

    private var root: URL?
    private var changes: [Change] = []
    private var footprints: [String: Footprint] = [:]
    /// What's worth a look in each change (`ChangeSignals`), read with its footprint.
    private var signals: [String: [ChangeSignal]] = [:]
    /// Each change's files and which of them needn't be read (`ChangeReading`).
    private var reading: [String: ChangeLook] = [:]
    private var seenUntil: Date?
    private var understood: Set<String> = []
    private var looked: Set<String> = []
    private var pushState: ChangeActions.PushState?
    /// Why a folder with no repository has no record: too many files for Side to keep.
    private var historyRefusal: String?
    /// What the last push said, in the line's place until the stage is left.
    private var pushNote: String?
    private var opened: Change?
    private var generation = 0
    private var reloadScheduled = false

    private let listScroll = NSScrollView()
    private let listStack = NSStackView()
    private let pageScroll = NSScrollView()
    private let pageStack = NSStackView()
    private let pageBar = NSStackView()
    private let backButton = NSButton(title: "Changes", target: nil, action: nil)
    private let modeControl = NSSegmentedControl(labels: ["Brief", "Diff"], trackingMode: .selectOne, target: nil, action: nil)
    private let askButton = ChangesLedgerViewController.actionButton("Ask\u{2026}", help: "Ask its agent about this change, explain it back, or get a second reading")
    private let undoButton = ChangesLedgerViewController.actionButton("Undo\u{2026}", help: "Take this change back out")
    private let commitButton = ChangesLedgerViewController.actionButton("Commit\u{2026}", help: "Commit this change\u{2019}s files")
    private let understoodButton = ChangesLedgerViewController.actionButton("Mark Understood", help: "Mark this change as one you\u{2019}ve understood")
    private let pushButton = ChangesLedgerViewController.actionButton("Push\u{2026}", help: "Push this branch\u{2019}s commits to its remote")
    private(set) var lastFailure: String?
    private(set) var lastAsked: String?
    private let diffViewer = DiffDocumentView()
    private let emptyState: DS.EmptyState = {
        let state = DS.EmptyState()
        state.symbol = ShellViewController.Stage.review.symbol
        return state
    }()
    private var topConstraints: [NSLayoutConstraint] = []
    private var topObstruction = ChromeHost.rowHeight
    private var diffGeneration = 0

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.bindLayerBackground(DS.Translucency.under(DS.Color.canvas))
        Self.prepare(listScroll, holding: listStack, in: view)
        Self.prepare(pageScroll, holding: pageStack, in: view)

        backButton.isBordered = false
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        backButton.imagePosition = .imageLeading
        backButton.font = DS.Text.body(.medium)
        backButton.contentTintColor = .secondaryLabelColor
        backButton.target = self
        backButton.action = #selector(back)
        backButton.setAccessibilityLabel("Back to all changes")
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityLabel("A change as its brief or its diff")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pageBar.orientation = .horizontal
        pageBar.alignment = .centerY
        pageBar.spacing = DS.Spacing.m
        for (button, action) in [(askButton, #selector(askTapped)), (undoButton, #selector(undoTapped)), (commitButton, #selector(commitTapped)), (understoodButton, #selector(understoodTapped)), (pushButton, #selector(pushTapped))] {
            button.target = self
            button.action = action
        }
        for item in [backButton, spacer, askButton, undoButton, commitButton, understoodButton, modeControl] as [NSView] { pageBar.addArrangedSubview(item) }
        pageBar.setCustomSpacing(DS.Spacing.xl + DS.Spacing.m, after: understoodButton)
        for item in [pageBar, diffViewer, emptyState] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        topConstraints = [
            listScroll.topAnchor.constraint(equalTo: view.topAnchor, constant: topObstruction),
            pageBar.topAnchor.constraint(equalTo: view.topAnchor, constant: topObstruction + DS.Spacing.m),
        ]
        NSLayoutConstraint.activate(topConstraints + [
            listScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            listScroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            pageBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: DS.Spacing.xl * 2),
            pageBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -DS.Spacing.xl * 2),
            pageBar.heightAnchor.constraint(equalToConstant: 28),
            pageScroll.topAnchor.constraint(equalTo: pageBar.bottomAnchor, constant: DS.Spacing.m),
            pageScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageScroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            diffViewer.topAnchor.constraint(equalTo: pageScroll.topAnchor),
            diffViewer.leadingAnchor.constraint(equalTo: pageBar.leadingAnchor),
            diffViewer.trailingAnchor.constraint(equalTo: pageBar.trailingAnchor),
            diffViewer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            emptyState.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(ledgerChanged), name: ChangeLedgerStore.didChangeNotification, object: nil)
        showMode()
    }

    /// A scroll view whose content is one centred column, as wide as reads well.
    private static func prepare(_ scroll: NSScrollView, holding stack: NSStackView, in view: NSView) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = LedgerFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        let width = stack.widthAnchor.constraint(equalToConstant: columnWidth)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: DS.Spacing.xl * 2),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -DS.Spacing.xl * 3),
            stack.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: document.leadingAnchor, constant: DS.Spacing.xl * 2),
            width,
        ])
    }

    // MARK: Wiring

    /// The checkout whose changes are shown.
    func show(checkout folder: URL?) {
        guard folder?.standardizedFileURL != root?.standardizedFileURL else { return }
        root = folder
        changes = []
        footprints = [:]
        signals = [:]
        reading = [:]
        opened = nil
        seenUntil = folder.flatMap(ChangesSeen.shared.date(for:))
        understood = folder.map(ChangesSeen.shared.understood(in:)) ?? []
        looked = folder.map(ChangesSeen.shared.opened(in:)) ?? []
        pushState = nil
        pushNote = nil
        historyRefusal = nil
        if isViewLoaded { showMode(); reload() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        // What's new is counted from the last look, which leaving the stage moved on.
        let seen = root.flatMap(ChangesSeen.shared.date(for:))
        if seen != seenUntil {
            seenUntil = seen
            render()
        }
        reload()
    }

    /// Leaving the stage is having looked: what's listed now is seen.
    override func viewDidDisappear() {
        super.viewDidDisappear()
        if let root, !changes.isEmpty { ChangesSeen.shared.look(at: root) }
        pushNote = nil
    }

    func setBottomObstruction(_ height: CGFloat) {
        for scroll in [listScroll, pageScroll] { scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: height, right: 0) }
        diffViewer.bottomInset = height
    }

    func setTopObstruction(_ height: CGFloat) {
        topObstruction = height
        guard topConstraints.count == 2 else { return }
        topConstraints[0].constant = height
        topConstraints[1].constant = height + DS.Spacing.m
    }

    @objc private func ledgerChanged() {
        // A working agent sends several events a second; one reload covers a burst.
        guard view.window != nil, !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.reloadScheduled = false
            self?.reload()
        }
    }

    private func reload() {
        guard isViewLoaded, let root else { return render() }
        generation += 1
        let generation = generation
        // A committed change's files don't change: only what's new or in progress is read again.
        let known = footprints, knownSignals = signals, knownReading = reading
        let committed = Set(changes.filter { !$0.inProgress }.map(\.id))
        DispatchQueue.global(qos: .userInitiated).async {
            // A folder with no repository: Side starts a history of its own for it, outside
            // the folder (the first time reads the whole folder), or says why it can't.
            var refusal: String?
            if Attribution.checkout(of: root.appendingPathComponent("x")) == nil, case .failure(let refused) = ShadowHistory.ensure(root) { refusal = refused.message }
            let changes = Array(ChangeLedgerStore.shared.changes(in: root).prefix(Self.listLimit))
            var footprints: [String: Footprint] = [:]
            var signals: [String: [ChangeSignal]] = [:]
            var reading: [String: ChangeLook] = [:]
            for change in changes {
                if !change.inProgress, committed.contains(change.id), let footprint = known[change.id] {
                    footprints[change.id] = footprint
                    signals[change.id] = knownSignals[change.id]
                    reading[change.id] = knownReading[change.id]
                } else {
                    let footprint = ChangeLedgerStore.shared.footprint(of: change, in: root)
                    footprints[change.id] = footprint
                    let look = ChangeLedgerStore.shared.look(of: change, in: root, lines: footprint.added + footprint.removed)
                    if !look.signals.isEmpty { signals[change.id] = look.signals }
                    if !look.skipped.isEmpty || !look.newTests.isEmpty { reading[change.id] = look }
                }
            }
            let pushState = ChangeActions.pushState(cwd: root.path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, self.root == root else { return }
                let same = changes == self.changes && footprints == self.footprints && pushState == self.pushState && refusal == self.historyRefusal && signals == self.signals && reading == self.reading
                self.historyRefusal = refusal
                self.changes = changes
                self.footprints = footprints
                self.signals = signals
                self.reading = reading
                self.pushState = pushState
                if let opened = self.opened { self.opened = changes.first { $0.id == opened.id } ?? opened }
                if !same { self.render() }
                if let pending = self.pendingSession { self.pendingSession = nil; if let change = changes.first(where: { $0.session == pending }) { self.open(change) } }
            }
        }
    }

    // MARK: Rendering

    private func showMode() {
        let page = opened != nil
        let diff = page && modeControl.selectedSegment == 1
        listScroll.isHidden = page
        pageBar.isHidden = !page
        pageScroll.isHidden = !page || diff
        diffViewer.isHidden = !diff
        if !diff { diffViewer.releaseDocument() }
    }

    private func render() {
        guard isViewLoaded else { return }
        emptyState.isHidden = !changes.isEmpty
        if changes.isEmpty {
            opened = nil
            emptyState.configure(root == nil ? "Open a project to see what changed in it."
                                 : historyRefusal != nil ? historyRefusal!
                                 : ClaudeHooks.isInstalledAnywhere ? "No changes recorded here yet. What an agent asks, runs and commits in this folder will be listed."
                                 : "No changes recorded here yet. Side records what agents do once Claude Code\u{2019}s hooks are on (Settings \u{203A} Agents).",
                                 action: nil, handler: nil)
        }
        showMode()
        renderList()
        if let opened { renderPage(opened) }
    }

    private func renderList() {
        listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !changes.isEmpty else { return }
        let digest = ChangeWords.digest(changes, since: seenUntil)
        if !digest.isEmpty {
            let sentence = Self.label(digest, font: DS.Text.heading(.regular), color: .labelColor, wraps: true)
            add(sentence, to: listStack)
            listStack.setCustomSpacing(DS.Spacing.xl, after: sentence)
        }
        let leaving = pushState.map { ChangeWords.push($0, changes: ChangeWords.unpushed(changes, commits: $0.unpushed), opened: looked, signals: signals) } ?? ""
        if !leaving.isEmpty || pushNote != nil {
            if let last = listStack.arrangedSubviews.last { listStack.setCustomSpacing(DS.Spacing.s, after: last) }
            let canPush = !leaving.isEmpty && pushState?.remoteOnly == 0
            add(LedgerPushLine(text: leaving.isEmpty ? pushNote ?? "" : leaving, button: canPush ? pushButton : nil), to: listStack)
        }
        var markedSeen = seenUntil == nil || !changes.contains { $0.endedAt > seenUntil! }
        for day in ChangeWords.days(changes) {
            let header = Self.sectionLabel(day.title)
            if let last = listStack.arrangedSubviews.last { listStack.setCustomSpacing(DS.Spacing.xl + DS.Spacing.m, after: last) }
            add(header, to: listStack)
            listStack.setCustomSpacing(DS.Spacing.s, after: header)
            for change in day.changes {
                if !markedSeen, let seenUntil, change.endedAt <= seenUntil {
                    markedSeen = true
                    add(LedgerSeenRule(), to: listStack)
                }
                let verdict = ChangeWords.verdict(change)
                add(LedgerRow(time: ChangeWords.time(change.endedAt), title: change.title, verdict: ChangeWords.verdict(change, signals: signals[change.id] ?? []), state: verdict.state,
                              size: ChangeWords.size(footprints[change.id]), understood: understood.contains(change.id)) { [weak self] in self?.open(change) }, to: listStack)
            }
        }
    }

    private func renderPage(_ change: Change) {
        pageStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let footprint = footprints[change.id]
        let title = Self.label(change.title, font: DS.Text.title(), color: .labelColor, wraps: true)
        add(title, to: pageStack)
        pageStack.setCustomSpacing(DS.Spacing.s, after: title)
        let dayTitle = ChangeWords.days([change]).first?.title ?? ""
        add(Self.label(dayTitle + " " + ChangeWords.meta(change, footprint: footprint), font: DS.Text.body(), color: .secondaryLabelColor, wraps: true), to: pageStack)

        if !change.requests.isEmpty {
            section("Asked")
            for request in change.requests {
                let quote = LedgerQuote(text: request.text)
                add(quote, to: pageStack)
                pageStack.setCustomSpacing(DS.Spacing.m, after: quote)
            }
        }
        section(change.session == nil ? "What it is" : "What it says it did")
        add(Self.label(ChangeWords.account(change), font: DS.Text.body(), color: .labelColor, wraps: true, selectable: true), to: pageStack)

        let notes = ChangeSignals.notes(change)
        if !notes.isEmpty {
            section("What it chose or left undone")
            for note in notes {
                let quote = LedgerQuote(text: note)
                add(quote, to: pageStack)
                pageStack.setCustomSpacing(DS.Spacing.s, after: quote)
            }
        }
        let flagged = signals[change.id] ?? []
        if !flagged.isEmpty {
            section("Worth a look")
            for signal in flagged {
                let name: String
                switch signal.kind {
                case .claim: name = "Its account"
                case .testsRemoved, .testsSkipped: name = "Tests"
                case .dependency: name = "Dependencies"
                }
                add(LedgerFactRow(name: name, text: signal.text, detail: signal.detail, textColor: .labelColor), to: pageStack)
            }
        }
        if change.session != nil {
            section("Evidence")
            let lines = ChangeWords.evidence(change)
            if lines.isEmpty {
                add(Self.label("Nothing was run: no test, build or check.", font: DS.Text.body(), color: DS.Color.statusNeedsYou, wraps: true), to: pageStack)
            }
            for line in lines {
                let row = LedgerFactRow(name: line.kind, text: line.text, detail: line.command, textColor: line.ok ? .labelColor : DS.Color.statusFailed)
                add(row, to: pageStack)
                pageStack.setCustomSpacing(DS.Spacing.xs, after: row)
            }
            // What it adds to what checks the code, beside what it ran.
            if let tests = reading[change.id]?.newTests, !tests.isEmpty {
                add(LedgerFactRow(name: "New tests", text: "It adds \(ChangeWords.count(tests.count, "test")).", detail: ChangeWords.names(tests), textColor: .labelColor), to: pageStack)
            }
        }

        if let footprint, !footprint.files.isEmpty {
            section("Footprint")
            let worth = reading[change.id].map { ChangeReading.sentence(files: $0.files, skipped: $0.skipped) } ?? ""
            if !worth.isEmpty {
                let line = Self.label(worth, font: DS.Text.body(), color: .secondaryLabelColor, wraps: true)
                add(line, to: pageStack)
                pageStack.setCustomSpacing(DS.Spacing.m, after: line)
            }
            let most = footprint.areas.map(\.files.count).max() ?? 1
            for area in footprint.areas {
                let row = LedgerAreaRow(area: area, share: CGFloat(area.files.count) / CGFloat(most))
                add(row, to: pageStack)
                pageStack.setCustomSpacing(DS.Spacing.xs, after: row)
            }
        } else if change.inProgress, !change.editedFiles.isEmpty {
            section("Footprint")
            add(Self.label(change.editedFiles.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "), font: DS.Text.body(), color: .secondaryLabelColor, wraps: true), to: pageStack)
        }
        refreshActions(change)
        if modeControl.selectedSegment == 1 { loadDiff(change) }
    }

    // MARK: Acting on a change (phase 3)

    private static func actionButton(_ title: String, help: String) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.font = DS.Text.caption(.medium)
        button.toolTip = help
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    /// Ask needs a session to ask; Commit, something not committed; Undo, something to take out.
    private func refreshActions(_ change: Change) {
        commitButton.isHidden = !change.inProgress || change.plain
        undoButton.isHidden = change.inProgress && change.startSnapshot == nil
        understoodButton.title = understood.contains(change.id) ? "Understood \u{2713}" : "Mark Understood"
    }

    @objc private func understoodTapped() {
        guard let opened, let root else { return }
        let now = !understood.contains(opened.id)
        ChangesSeen.shared.setUnderstood(opened.id, now, in: root)
        understood = ChangesSeen.shared.understood(in: root)
        refreshActions(opened)
        renderList()
    }

    /// Ask…: the change's own agent (a question, or your account of the change for it to
    /// correct), or another agent for a second reading.
    @objc private func askTapped() {
        guard let opened else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let own = opened.agent.map(ProgramMarks.displayName) ?? "Its Agent"
        for (title, action, needsAuthor) in [("Ask \(own)\u{2026}", #selector(askAuthorTapped), true), ("Explain It Back\u{2026}", #selector(explainTapped), true),
                                             ("Get a Second Reading\u{2026}", #selector(secondReadingTapped), false)] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = !needsAuthor || opened.session != nil
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: askButton.bounds.height + 4), in: askButton)
    }

    /// A sheet that takes a few lines of text and hands them on.
    private func askFor(_ title: String, detail: String, button: String, then send: @escaping (String) -> Void) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 96))
        let text = NSTextView(frame: scroll.bounds)
        text.font = DS.Text.body()
        text.isRichText = false
        text.allowsUndo = true
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        alert.accessoryView = scroll
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { send(text.string) }
        }
    }

    /// Where a message to the change's agent goes, said before it's sent.
    private func delivery(to change: Change) -> (detail: String, button: String) {
        SessionTabs.terminalTab(of: author(of: change)) != nil
            ? ("It\u{2019}s sent to its terminal tab, about this change.", "Send")
            : ("Its session isn\u{2019}t in a Side terminal: this is copied for you to paste there, and kept for it to read with Side\u{2019}s tools.", "Copy")
    }

    @objc private func askAuthorTapped() {
        guard let opened, opened.session != nil else { return }
        let how = delivery(to: opened)
        askFor("What do you want to ask \(opened.agent.map(ProgramMarks.displayName) ?? "its agent")?", detail: how.detail, button: how.button) { [weak self] text in
            self?.ask(opened, text)
        }
    }

    /// Explain it back (phase 6): you say what the change does, its agent corrects you.
    /// Understanding is something done, not a box ticked.
    @objc private func explainTapped() {
        guard let opened, opened.session != nil else { return }
        let how = delivery(to: opened)
        askFor("What does this change do, in your own words?", detail: "Its agent is asked to correct what you got wrong and say what you missed. " + how.detail, button: how.button) { [weak self] text in
            self?.explain(opened, text)
        }
    }

    private func explain(_ change: Change, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        deliver(ChangeWords.explanation(text, about: change), to: change)
    }

    /// A second reading (phase 6): another agent session of your own, started in a Terminal
    /// tab you can see, reads the change and says what it makes of it. An opinion, said so.
    @objc private func secondReadingTapped() {
        guard let opened, let window = view.window else { return }
        let installed = AgentStarts.shared.agents.filter { AgentStarts.shared.resolve($0.value.binary) != nil }.sorted { $0.key < $1.key }
        guard !installed.isEmpty else { return report("No agent Side can start is installed here (Claude Code, Codex or Antigravity).") }
        let alert = NSAlert()
        alert.messageText = "Get a second reading of this change?"
        alert.informativeText = "Side starts a new agent session in this folder, in a Terminal tab, as you: its usage is yours. It\u{2019}s told to read the change and change nothing, and it isn\u{2019}t shown what the change\u{2019}s own agent said. What it says is another model\u{2019}s opinion, not a verdict."
        let agent = NSPopUpButton(frame: NSRect(x: 0, y: 30, width: 360, height: 24), pullsDown: false)
        for (id, each) in installed {
            agent.addItem(withTitle: each.name)
            agent.lastItem?.representedObject = id
        }
        // A different agent from the one that wrote it, when there is one: a second pair of eyes.
        if let other = installed.firstIndex(where: { $0.key != opened.agent }) { agent.selectItem(at: other) }
        let kind = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 24), pullsDown: false)
        kind.addItems(withTitles: ["Review it: what looks wrong, risky or untested", "Summarize it: what it does, and where to look first"])
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 54))
        fields.addSubview(agent)
        fields.addSubview(kind)
        alert.accessoryView = fields
        alert.addButton(withTitle: "Start")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let id = agent.selectedItem?.representedObject as? String, let chosen = AgentStarts.shared.agents[id] else { return }
            self?.secondReading(opened, by: chosen, summary: kind.indexOfSelectedItem == 1)
        }
    }

    private func secondReading(_ change: Change, by agent: AgentStarts.Agent, summary: Bool) {
        guard let root, let context = ProjectContextRegistry.project(holding: root) else { return report("Side has no project open for this folder.") }
        let prompt = ChangeWords.secondReading(change, summary: summary, files: footprints[change.id]?.files.map(\.path) ?? change.editedFiles)
        let command = ([agent.binary] + agent.arguments(prompt)).map(SessionKeepers.shellQuoted).joined(separator: " ")
        let label = (summary ? "Summary: " : "Second reading: ") + change.title
        let session = context.terminals.startAgentSession(directory: root.path, command: command, label: label.count > 48 ? String(label.prefix(47)) + "\u{2026}" : label)
        lastAsked = "started \(agent.name): " + prompt
        onOpenSessionRequested?(session.id)
    }

    /// The Terminal, on a tab this stage started.
    var onOpenSessionRequested: ((UUID) -> Void)?

    private func author(of change: Change) -> Author { Author(kind: .session, sessionID: change.session, agent: change.agent) }

    /// "About your change “Login retries twice” (Login.swift): …"
    static func question(_ text: String, about change: Change, files: [String]) -> String {
        "About your change \u{201C}\(change.title)\u{201D}" + (files.isEmpty ? "" : " (\(ChangeWords.fileList(files)))") + ": \(text)"
    }

    private func ask(_ change: Change, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        deliver(Self.question(text, about: change, files: footprints[change.id]?.files.map(\.path) ?? change.editedFiles), to: change)
    }

    /// "Instruct…" on lines of the diff, which the window's popover answers.
    var onInstructRequested: ((String, ClosedRange<Int>, NSView) -> Void)? { didSet { diffViewer.onInstruct = onInstructRequested } }

    /// Who a comment on the opened change's lines goes to: its agent, when a session made it.
    var commentTarget: String? {
        guard let opened, opened.session != nil else { return nil }
        return opened.agent.map(ProgramMarks.displayName) ?? "its agent"
    }

    /// A comment on lines of the opened change's diff, sent to its agent as a question is.
    func comment(_ text: String, path: String, lines: ClosedRange<Int>) {
        guard let opened else { return }
        deliver(ChangeWords.lineComment(text, path: path, lines: lines), to: opened)
    }

    /// The newest change of agent session `id`, opened (the activity list's Review); the list
    /// when it has none.
    func open(session id: String) {
        guard isViewLoaded, let change = changes.first(where: { $0.session == id }) else { pendingSession = id; return }
        pendingSession = nil
        open(change)
    }
    private var pendingSession: String?

    /// Into the session's tab when Side has it, as a paste then Return; else copied, and kept for
    /// the agent to collect with `read_review`.
    private func deliver(_ message: String, to change: Change) {
        guard let session = change.session else { return }
        if let tab = SessionTabs.terminalTab(of: author(of: change)) {
            tab.viewController.terminalView.paste(text: message)
            tab.viewController.terminalView.send(text: "\r")
            lastAsked = "terminal: " + message
        } else {
            // A UI test never takes the person's clipboard.
            if !AppDelegate.isUITesting {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message, forType: .string)
            }
            ReviewComments.shared.add(message, forSession: session)
            lastAsked = "copied: " + message
        }
    }

    @objc private func undoTapped() {
        guard let opened, let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Undo \u{201C}\(opened.title)\u{201D}?"
        alert.informativeText = opened.inProgress
            ? "Its changes are taken out of the files, as if never written. This can\u{2019}t be undone from Side. It\u{2019}s refused if later work changed the same lines."
            : "\(opened.commits.count == 1 ? "Its commit is" : "Its \(opened.commits.count) commits are") reverted by \(opened.commits.count == 1 ? "a new commit" : "new commits"); nothing is rewritten. It\u{2019}s refused if later work changed the same lines."
        alert.addButton(withTitle: "Undo")
        alert.buttons.first?.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.undo(opened)
        }
    }

    private func undo(_ change: Change) {
        run(thenBack: true) { root in ChangeLedgerStore.shared.undo(change, in: root) }
    }

    @objc private func commitTapped() {
        guard let opened, opened.inProgress, let window = view.window else { return }
        let files = footprints[opened.id]?.files.count ?? 0
        let alert = NSAlert()
        alert.messageText = "Commit this change?"
        alert.informativeText = "\(files == 0 ? "Its files are" : files == 1 ? "Its file is" : "Its \(files) files are") committed as they are now; nothing else in the folder is."
        let field = NSTextField(string: opened.title)
        field.placeholderString = "Commit message"
        field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Commit")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.commit(opened, message: field.stringValue)
        }
    }

    private func commit(_ change: Change, message: String) {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return report("A commit needs a message.") }
        run(thenBack: true) { root in ChangeLedgerStore.shared.commit(change, message: message, in: root) }
    }

    /// The checkpoint before the step that can't be taken back: what leaves, and which of it
    /// nobody checked. Those come first, ahead of pushing anyway.
    @objc private func pushTapped() {
        guard let state = pushState, state.remoteOnly == 0, !state.unpushed.isEmpty, let window = view.window else { return }
        let leaving = ChangeWords.unpushed(changes, commits: state.unpushed)
        let unlooked = ChangeWords.unlooked(leaving, opened: looked, signals: signals)
        let alert = NSAlert()
        alert.messageText = "Push \u{201C}\(state.branch)\u{201D} to \(state.remote)?"
        alert.informativeText = ChangeWords.pushWarning(state, changes: leaving, opened: looked, inProgress: changes.filter(\.inProgress).count, signals: signals)
        if !unlooked.isEmpty { alert.addButton(withTitle: "Look First") }
        alert.addButton(withTitle: unlooked.isEmpty ? "Push" : "Push Anyway")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            let push: NSApplication.ModalResponse = unlooked.isEmpty ? .alertFirstButtonReturn : .alertSecondButtonReturn
            if response == push { self?.push(state) } else if response == .alertFirstButtonReturn, let first = unlooked.last { self?.open(first) }
        }
    }

    private func push(_ state: ChangeActions.PushState) {
        guard let root else { return }
        pushButton.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Publishing.push(branch: state.branch, remote: state.remote, cwd: root.path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pushButton.isEnabled = true
                if result.succeeded {
                    self.lastFailure = nil
                    self.pushNote = result.message
                } else {
                    self.report(result.message)
                }
                self.reload()
            }
        }
    }

    /// Off the main thread; then the ledger again, or what stopped it.
    private func run(thenBack: Bool, _ action: @escaping @Sendable (URL) -> Result<Void, ChangeActions.Refusal>) {
        guard let root else { return }
        for button in [askButton, undoButton, commitButton] { button.isEnabled = false }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = action(root)
            DispatchQueue.main.async {
                guard let self else { return }
                for button in [self.askButton, self.undoButton, self.commitButton] { button.isEnabled = true }
                switch result {
                case .success:
                    self.lastFailure = nil
                    if thenBack { self.back() }
                case .failure(let refusal):
                    self.report(refusal.message)
                }
                self.reload()
            }
        }
    }

    private func report(_ message: String) {
        lastFailure = message
        guard let window = view.window, !AppDelegate.isUITesting else { return }
        let alert = NSAlert()
        alert.messageText = "That wasn\u{2019}t done"
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    private func section(_ name: String) {
        if let last = pageStack.arrangedSubviews.last { pageStack.setCustomSpacing(DS.Spacing.xl * 2, after: last) }
        let header = Self.sectionLabel(name)
        add(header, to: pageStack)
        pageStack.setCustomSpacing(DS.Spacing.m, after: header)
    }

    private func add(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private static func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text.uppercased())
        label.font = DS.Text.custom(11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityRole(.staticText)
        return label
    }

    fileprivate static func label(_ text: String, font: NSFont, color: NSColor, wraps: Bool = false, selectable: Bool = false) -> NSTextField {
        let label = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.isSelectable = selectable
        label.translatesAutoresizingMaskIntoConstraints = false
        if !wraps { label.lineBreakMode = .byTruncatingTail }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    // MARK: A change, opened

    private func open(_ change: Change) {
        opened = change
        if let root, !looked.contains(change.id) {
            ChangesSeen.shared.setOpened(change.id, in: root)
            looked.insert(change.id)
            renderList()
        }
        modeControl.selectedSegment = 0
        DS.Motion.crossfade(view)
        showMode()
        renderPage(change)
        pageScroll.contentView.scroll(to: .zero)
        view.window?.makeFirstResponder(self)
    }

    @objc private func back() {
        guard opened != nil else { return }
        opened = nil
        DS.Motion.crossfade(view)
        showMode()
    }

    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { back() }

    @objc private func modeChanged() {
        showMode()
        if modeControl.selectedSegment == 1, let opened { loadDiff(opened) }
    }

    private func loadDiff(_ change: Change) {
        guard let root else { return }
        diffGeneration += 1
        let generation = diffGeneration
        diffViewer.renderLoading()
        DispatchQueue.global(qos: .userInitiated).async {
            // The files worth reading first; what's mechanical after them, folded.
            let plan = ChangeReading.plan(ChangeLedgerStore.shared.diff(of: change, in: root))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.diffGeneration == generation, self.opened?.id == change.id else { return }
                self.diffViewer.render(diffText: plan.text, emptyMessage: change.inProgress ? "Nothing differs from when this change began." : "These commits changed no text.") { _ in plan.folded }
            }
        }
    }

    // MARK: Tests

    /// Each row as "title | verdict | size", top to bottom; "(seen)" where the seen line is.
    var rowsForTesting: [String] {
        listStack.arrangedSubviews.compactMap { view in
            if view is LedgerSeenRule { return "(seen)" }
            if let line = view as? LedgerPushLine { return "(push) " + line.summary }
            return (view as? LedgerRow)?.summary
        }
    }
    var digestForTesting: String { (listStack.arrangedSubviews.first as? NSTextField)?.stringValue ?? "" }
    func openForTesting(_ index: Int) { if changes.indices.contains(index) { open(changes[index]) } }
    func backForTesting() { back() }
    func setModeForTesting(_ diff: Bool) { modeControl.selectedSegment = diff ? 1 : 0; modeChanged() }
    /// The opened page's text, a line per view; the diff's file count when it shows.
    var pageForTesting: String {
        guard opened != nil else { return "" }
        if !diffViewer.isHidden {
            let folded = diffViewer.diff.files.indices.filter(diffViewer.isFolded).map { (diffViewer.diff.files[$0].path as NSString).lastPathComponent }
            return "diff files=\(diffViewer.diff.files.count)" + (folded.isEmpty ? "" : " folded=\(folded.joined(separator: ","))")
        }
        return pageStack.arrangedSubviews.map { ($0 as? NSTextField)?.stringValue ?? ($0 as? LedgerDescribed)?.summary ?? "" }.joined(separator: "\n")
    }
    func reloadForTesting() { seenUntil = root.flatMap(ChangesSeen.shared.date(for:)); reload() }
    /// The opened change's actions, what was last refused, what was last asked.
    var actionsForTesting: String {
        [askButton, undoButton, commitButton, understoodButton].filter { !$0.isHidden }.map(\.title).joined(separator: ", ")
            + (lastFailure.map { " | refused: \($0)" } ?? "") + (lastAsked.map { " | asked \($0)" } ?? "")
    }
    /// What the push's sheet would say.
    var pushWarningForTesting: String {
        guard let state = pushState else { return "" }
        return ChangeWords.pushWarning(state, changes: ChangeWords.unpushed(changes, commits: state.unpushed), opened: looked, inProgress: changes.filter(\.inProgress).count, signals: signals)
    }
    /// The actions without their sheets: "understood", "undo", "commit <message>", "ask <text>",
    /// "explain <text>", "second" or "second summary", and, from the list, "push".
    func actForTesting(_ action: String) {
        if action == "push", let pushState { return push(pushState) }
        guard let opened else { return }
        let parts = action.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first {
        case "understood": understoodTapped()
        case "undo": undo(opened)
        case "commit": commit(opened, message: parts.count > 1 ? parts[1] : "")
        case "ask": ask(opened, parts.count > 1 ? parts[1] : "")
        case "explain": explain(opened, parts.count > 1 ? parts[1] : "")
        // A stand-in for an agent: what would be its prompt is echoed in the tab it starts.
        case "second": secondReading(opened, by: AgentStarts.Agent(name: "Echo", binary: "echo") { [$0] }, summary: parts.count > 1 && parts[1] == "summary")
        default: break
        }
    }
}

private final class LedgerFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private protocol LedgerDescribed {
    var summary: String { get }
}

/// One change in the list: when, what, how it was checked, how big. The fainter capsule under
/// the pointer, as every clicked row has.
private final class LedgerRow: NSView, LedgerDescribed {
    let summary: String
    private let action: () -> Void
    private var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            if isHovered { bindLayerBackground(DS.Color.hoverCapsule) } else { unbindLayerBackground() }
        }
    }

    init(time: String, title: String, verdict: String, state: DS.StatusState, size: String, understood: Bool, action: @escaping () -> Void) {
        summary = ([title, verdict, size] + (understood ? ["understood"] : [])).joined(separator: " | ")
        self.action = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.control + 2
        let when = ChangesLedgerViewController.label(time, font: .monospacedDigitSystemFont(ofSize: DS.Text.body().pointSize, weight: .regular), color: .tertiaryLabelColor)
        let name = ChangesLedgerViewController.label(title, font: DS.Text.body(), color: .labelColor)
        let status = DS.StatusLabel(state: state, text: verdict)
        let lines = ChangesLedgerViewController.label(size, font: .monospacedDigitSystemFont(ofSize: DS.Text.caption().pointSize, weight: .regular), color: .tertiaryLabelColor)
        lines.alignment = .right
        // Understood: a quiet tick after the title, and the title steps back.
        let tick = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Understood") ?? NSImage())
        tick.symbolConfiguration = .init(pointSize: DS.Text.caption().pointSize, weight: .semibold)
        tick.contentTintColor = .tertiaryLabelColor
        tick.translatesAutoresizingMaskIntoConstraints = false
        tick.isHidden = !understood
        tick.setContentCompressionResistancePriority(.required, for: .horizontal)
        if understood { name.textColor = .secondaryLabelColor }
        for view in [when, name, tick, status, lines] as [NSView] { addSubview(view) }
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        lines.setContentCompressionResistancePriority(.required, for: .horizontal)
        when.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            when.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.m),
            when.widthAnchor.constraint(equalToConstant: Self.timeWidth(when.font)),
            when.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: when.trailingAnchor, constant: DS.Spacing.m),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            tick.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: DS.Spacing.s),
            tick.centerYAnchor.constraint(equalTo: centerYAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: tick.trailingAnchor, constant: DS.Spacing.xl),
            status.centerYAnchor.constraint(equalTo: centerYAnchor),
            lines.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: DS.Spacing.xl),
            lines.widthAnchor.constraint(greaterThanOrEqualToConstant: 84),
            lines.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            lines.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title), \(verdict), \(size), \(time)" + (understood ? ", understood" : ""))
        toolTip = title
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The time column: as wide as the widest time reads here ("12:45" or "12:45 AM"), so the
    /// titles line up.
    private static func timeWidth(_ font: NSFont?) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? DS.Text.body()]
        let widths = [12, 22].compactMap { Calendar.current.date(bySettingHour: $0, minute: 48, second: 0, of: Date()) }
            .map { (ChangeWords.time($0) as NSString).size(withAttributes: attributes).width }
        // A label draws its text a little inside its frame.
        return ceil(widths.max() ?? 48) + DS.Spacing.m
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
}

/// What a push would publish, and the button that does it; or what the last push said.
private final class LedgerPushLine: NSView, LedgerDescribed {
    let summary: String

    init(text: String, button: NSButton?) {
        summary = text + (button == nil ? "" : " [\(button!.title)]")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = ChangesLedgerViewController.label(text, font: DS.Text.body(), color: .secondaryLabelColor, wraps: true)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        guard let button else {
            label.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
            return
        }
        button.removeFromSuperview()
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -DS.Spacing.xl),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Between what's new and what was there when you last looked.
private final class LedgerSeenRule: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = ChangesLedgerViewController.label("Seen up to here", font: DS.Text.caption(.medium), color: DS.Color.accent)
        let left = NSBox(), right = NSBox()
        for rule in [left, right] {
            rule.boxType = .custom
            rule.borderWidth = 0
            rule.fillColor = DS.Color.accent.withAlphaComponent(0.35)
            rule.translatesAutoresizingMaskIntoConstraints = false
        }
        for view in [left, label, right] as [NSView] { addSubview(view) }
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.m),
            left.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -DS.Spacing.l),
            right.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: DS.Spacing.l),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            left.heightAnchor.constraint(equalToConstant: 1), right.heightAnchor.constraint(equalToConstant: 1),
            left.centerYAnchor.constraint(equalTo: centerYAnchor), right.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityLabel("Seen up to here")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// What was asked, set off by a rule at its leading edge; long requests stop after a few lines.
private final class LedgerQuote: NSView, LedgerDescribed {
    let summary: String

    init(text: String) {
        summary = "> " + ChangeLedger.firstLine(text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = DS.Color.hairlineStrong
        rule.translatesAutoresizingMaskIntoConstraints = false
        let label = ChangesLedgerViewController.label(text, font: DS.Text.body(), color: .secondaryLabelColor, wraps: true, selectable: true)
        label.maximumNumberOfLines = 6
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text.count > 300 ? text : nil
        addSubview(rule)
        addSubview(label)
        NSLayoutConstraint.activate([
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.widthAnchor.constraint(equalToConstant: 2),
            rule.topAnchor.constraint(equalTo: topAnchor), rule.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.leadingAnchor.constraint(equalTo: rule.trailingAnchor, constant: DS.Spacing.l),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A named fact and a quieter detail after it: a kind of evidence, what happened, the command.
private final class LedgerFactRow: NSView, LedgerDescribed {
    static let nameWidth: CGFloat = 150
    let summary: String

    init(name: String, text: String, detail: String, textColor: NSColor) {
        summary = "\(name): \(text) (\(detail))"
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let nameLabel = ChangesLedgerViewController.label(name, font: DS.Text.body(), color: .secondaryLabelColor)
        let textLabel = ChangesLedgerViewController.label(text, font: DS.Text.body(), color: textColor, wraps: true)
        let detailLabel = ChangesLedgerViewController.label(detail, font: DS.Text.code(11), color: .tertiaryLabelColor)
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.toolTip = detail
        for view in [nameLabel, textLabel, detailLabel] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            nameLabel.widthAnchor.constraint(equalToConstant: Self.nameWidth),
            nameLabel.firstBaselineAnchor.constraint(equalTo: textLabel.firstBaselineAnchor),
            textLabel.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            textLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            textLabel.topAnchor.constraint(equalTo: topAnchor),
            detailLabel.leadingAnchor.constraint(equalTo: textLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: textLabel.bottomAnchor, constant: 1),
            detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.xs),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A folder the change touched: a bar for its share of the files, then the files.
private final class LedgerAreaRow: NSView, LedgerDescribed {
    let summary: String
    private static let barHeight: CGFloat = 4

    init(area: Footprint.Area, share: CGFloat) {
        let name = area.name.isEmpty ? "Project root" : area.name
        let files = area.files.map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
        summary = "\(name): \(files)"
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let nameLabel = ChangesLedgerViewController.label(name, font: DS.Text.body(), color: .labelColor)
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.bindLayerBackground(DS.Color.scrimStrong)
        bar.layer?.cornerRadius = DS.Radius.capsule(height: Self.barHeight)
        let filesLabel = ChangesLedgerViewController.label(files, font: DS.Text.body(), color: .secondaryLabelColor)
        filesLabel.toolTip = area.files.map { "\($0.path)  +\($0.added) \u{2212}\($0.removed)" }.joined(separator: "\n")
        for view in [nameLabel, bar, filesLabel] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            nameLabel.widthAnchor.constraint(equalToConstant: LedgerFactRow.nameWidth - DS.Spacing.xl),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LedgerFactRow.nameWidth),
            bar.widthAnchor.constraint(equalToConstant: 8 + 72 * share),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            filesLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LedgerFactRow.nameWidth + 80 + DS.Spacing.xl),
            filesLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            filesLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityLabel("\(name), \(ChangeWords.count(area.files.count, "file")): \(files)")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
