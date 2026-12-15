import AppKit
import SideAgents

/// How a change reads, in words (SIDE_RFC_CHANGES_LEDGER.md, phase 2). Pure, so it's tested
/// without a window. Evidence is said literally: what ran and how it ended, never "correct".
enum ChangeWords {
    static func verdict(_ change: Change) -> (text: String, state: DS.StatusState) {
        let prefix = change.inProgress ? "In progress \u{00B7} " : ""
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
        let tested = fresh.filter { $0.session != nil && $0.verdict == .tested }.count
        let nothing = fresh.filter { $0.session != nil && $0.verdict == .nothingRun }.count
        let failing = fresh.filter { $0.session != nil && $0.verdict == .failing }.count
        let after = fresh.filter { $0.session != nil && $0.verdict == .editedAfterTest }.count
        var parts: [String] = []
        if tested > 0 { parts.append("\(tested) \(tested == 1 ? "was" : "were") tested after \(tested == 1 ? "its" : "their") last edit") }
        if failing > 0 { parts.append("\(failing) \(failing == 1 ? "has" : "have") failing tests") }
        if after > 0 { parts.append("\(after) \(after == 1 ? "was" : "were") edited after \(after == 1 ? "its" : "their") last test") }
        if nothing > 0 { parts.append("\(nothing) ran nothing") }
        if !parts.isEmpty { sentence += " " + parts.joined(separator: "; ") + "." }
        return sentence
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
        parts.append(change.inProgress ? "not committed" : "committed " + change.commits.map { String($0.sha.prefix(7)) }.joined(separator: " "))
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
/// diff one switch away. Shown in place of the review stage while `changes.ledger` is set.
final class ChangesLedgerViewController: NSViewController, StageChromeProviding {
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: "changes.ledger") }
    /// The widest the list and a page's text run: past this a line is too long to read.
    static let columnWidth: CGFloat = 760
    static let listLimit = 200

    var topRowContent: NSView? { nil }
    var scrollViewUnderTopRow: NSScrollView? { nil }
    func setAccessoriesDocked(_ docked: Bool) {}

    private var root: URL?
    private var changes: [Change] = []
    private var footprints: [String: Footprint] = [:]
    private var seenUntil: Date?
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
        for item in [backButton, spacer, modeControl] as [NSView] { pageBar.addArrangedSubview(item) }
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
        opened = nil
        seenUntil = folder.flatMap(ChangesSeen.shared.date(for:))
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
        let known = footprints
        let committed = Set(changes.filter { !$0.inProgress }.map(\.id))
        DispatchQueue.global(qos: .userInitiated).async {
            let changes = Array(ChangeLedgerStore.shared.changes(in: root).prefix(Self.listLimit))
            var footprints: [String: Footprint] = [:]
            for change in changes {
                if !change.inProgress, committed.contains(change.id), let footprint = known[change.id] { footprints[change.id] = footprint } else {
                    footprints[change.id] = ChangeLedgerStore.shared.footprint(of: change, in: root)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, self.root == root else { return }
                let same = changes == self.changes && footprints == self.footprints
                self.changes = changes
                self.footprints = footprints
                if let opened = self.opened { self.opened = changes.first { $0.id == opened.id } ?? opened }
                if !same { self.render() }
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
                add(LedgerRow(time: ChangeWords.time(change.endedAt), title: change.title, verdict: verdict.text, state: verdict.state,
                              size: ChangeWords.size(footprints[change.id])) { [weak self] in self?.open(change) }, to: listStack)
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
        }

        if let footprint, !footprint.files.isEmpty {
            section("Footprint")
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
        if modeControl.selectedSegment == 1 { loadDiff(change) }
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
            let text = ChangeLedgerStore.shared.diff(of: change, in: root)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.diffGeneration == generation, self.opened?.id == change.id else { return }
                self.diffViewer.render(diffText: text, emptyMessage: change.inProgress ? "Nothing differs from when this change began." : "These commits changed no text.")
            }
        }
    }

    // MARK: Tests

    /// Each row as "title | verdict | size", top to bottom; "(seen)" where the seen line is.
    var rowsForTesting: [String] {
        listStack.arrangedSubviews.compactMap { view in
            if view is LedgerSeenRule { return "(seen)" }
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
        if !diffViewer.isHidden { return "diff files=\(diffViewer.diff.files.count)" }
        return pageStack.arrangedSubviews.map { ($0 as? NSTextField)?.stringValue ?? ($0 as? LedgerDescribed)?.summary ?? "" }.joined(separator: "\n")
    }
    func reloadForTesting() { seenUntil = root.flatMap(ChangesSeen.shared.date(for:)); reload() }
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

    init(time: String, title: String, verdict: String, state: DS.StatusState, size: String, action: @escaping () -> Void) {
        summary = [title, verdict, size].joined(separator: " | ")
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
        for view in [when, name, status, lines] as [NSView] { addSubview(view) }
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
            status.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: DS.Spacing.xl),
            status.centerYAnchor.constraint(equalTo: centerYAnchor),
            lines.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: DS.Spacing.xl),
            lines.widthAnchor.constraint(greaterThanOrEqualToConstant: 84),
            lines.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            lines.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title), \(verdict), \(size), \(time)")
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
