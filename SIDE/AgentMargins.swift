import AppKit
import SideAgents

/// The Agent stage's trailing margin (SIDE_RFC_AGENT_MARGINS.md): what the agent is doing now.
///
/// It lives in the space beside the conversation column and never takes width from it, so the
/// column stays where it is when the margin shows, hides or changes. No card around it: type,
/// status dots and thin bars on the stage itself. Each section hides while it has nothing to say:
/// the status while nothing is happening, the plan until the agent makes one, Running while
/// nothing runs, Context until the agent reports it.
final class AgentNowView: NSView {
    struct Content: Equatable {
        enum Status: Equatable {
            case none
            /// The turn's start, for the elapsed time, and the step running now.
            case working(since: Date?, step: String?)
            case needsYou(String)
            case failed(String)
        }
        struct Subagent: Equatable {
            let title: String
            let type: String?
        }
        struct Context: Equatable {
            let used: Int
            let window: Int
            let status: ContextBudget.Status
            var fraction: Double { window > 0 ? min(1, Double(used) / Double(window)) : 0 }
        }
        var status: Status = .none
        var plan: [AgentPlanItem] = []
        var servers: [RunningServers.AgentServer] = []
        /// Subagents still running; a finished one is in the conversation.
        var subagents: [Subagent] = []
        var context: Context?
        var isEmpty: Bool { status == .none && plan.isEmpty && servers.isEmpty && subagents.isEmpty && context == nil }
    }

    var onOpenServer: ((RunningServers.AgentServer) -> Void)?
    var onStopServer: ((RunningServers.AgentServer) -> Void)?
    /// Where a scroll over the margin goes while everything in it fits: the conversation.
    weak var scrollTarget: NSScrollView? {
        didSet { scroll.passthrough = scrollTarget }
    }

    private(set) var content = Content()
    private let scroll = PassthroughScrollView()
    private let stack = FlippedStackView()
    private var elapsedLabel: NSTextField?
    private var elapsedTimer: Timer?
    private(set) var rebuildsForTesting = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("What the agent is doing")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.section + DS.Spacing.s
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateElapsedTimer()
    }

    /// Redraws only when something it shows changed. A change of which sections there are fades
    /// from the old to the new; a step or a count changing in place doesn't.
    func show(_ content: Content) {
        guard content != self.content else { return }
        if Self.shape(of: content) != Self.shape(of: self.content), window != nil {
            DS.Motion.crossfade(scroll, duration: DS.Motion.presentDuration)
        }
        self.content = content
        rebuild()
    }

    /// Which sections show, and how many rows each: what a crossfade is for.
    private static func shape(of content: Content) -> [Int] {
        let status: Int
        switch content.status {
        case .none: status = 0
        case .working: status = 1
        case .needsYou: status = 2
        case .failed: status = 3
        }
        return [status, content.plan.count, content.servers.count, content.subagents.count, content.context == nil ? 0 : 1]
    }

    // MARK: Building

    private func rebuild() {
        rebuildsForTesting += 1
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        elapsedLabel = nil
        func add(_ section: NSView) {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        if let status = statusSection() { add(status) }
        if !content.plan.isEmpty { add(planSection()) }
        if !content.servers.isEmpty || !content.subagents.isEmpty { add(runningSection()) }
        if let context = content.context { add(contextSection(context)) }
        updateElapsedTimer()
        setAccessibilityLabel(content.isEmpty ? "What the agent is doing: nothing" : "What the agent is doing")
    }

    private func statusSection() -> NSView? {
        let state: DS.StatusState, word: String, detail: String?
        switch content.status {
        case .none: return nil
        case .working(_, let step): (state, word, detail) = (.working, "Working", step)
        case .needsYou(let text): (state, word, detail) = (.needsYou, "Needs you", text)
        case .failed(let text): (state, word, detail) = (.failed, "Stopped", text)
        }
        let status = DS.StatusLabel(state: state, text: word)
        status.label.font = DS.Text.body(.semibold)
        status.label.textColor = .labelColor
        status.label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(400), for: .horizontal)
        var head: [NSView] = [status]
        if case .working(let since?, _) = content.status {
            let elapsed = Self.label(Self.elapsed(since: since), color: .secondaryLabelColor, font: DS.Text.body())
            elapsed.setAccessibilityLabel("for \(Self.elapsed(since: since))")
            elapsedLabel = elapsed
            head.append(elapsed)
        }
        let headRow = Self.row(head, spacing: DS.Spacing.m)
        var views: [NSView] = [headRow]
        if let detail, !detail.isEmpty {
            let text = Self.wrapping(detail, color: .secondaryLabelColor, font: DS.Text.body(), lines: 2)
            views.append(text)
        }
        return Self.column(views, spacing: DS.Spacing.xs, label: word)
    }

    private func planSection() -> NSView {
        let done = content.plan.filter { $0.status == .completed }.count
        let bar = NowBar(fraction: Double(done) / Double(content.plan.count), tint: .secondaryLabelColor)
        var views: [NSView] = [Self.sectionHeader("Plan", detail: "\(done) of \(content.plan.count)"), bar]
        for item in content.plan {
            let symbol: String, tint: NSColor, color: NSColor, weight: NSFont.Weight
            switch item.status {
            case .completed: (symbol, tint, color, weight) = ("checkmark", .tertiaryLabelColor, .tertiaryLabelColor, .regular)
            case .inProgress: (symbol, tint, color, weight) = ("circle.inset.filled", .labelColor, .labelColor, .medium)
            case .pending: (symbol, tint, color, weight) = ("circle", .tertiaryLabelColor, .secondaryLabelColor, .regular)
            }
            let mark = Self.symbol(symbol, tint: tint)
            let text = Self.wrapping(item.content, color: color, font: DS.Text.body(weight), lines: 3)
            let row = Self.row([mark, text], spacing: DS.Spacing.m, alignment: .top)
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.staticText)
            row.setAccessibilityLabel("\(item.content), \(item.status == .completed ? "done" : item.status == .inProgress ? "in progress" : "to do")")
            views.append(row)
        }
        let section = Self.column(views, spacing: DS.Spacing.s, label: "Plan, \(done) of \(content.plan.count) done")
        section.setCustomSpacing(DS.Spacing.m, after: bar)
        return section
    }

    private func runningSection() -> NSView {
        var views: [NSView] = [Self.sectionHeader("Running", detail: nil)]
        for server in content.servers {
            let dot = DS.StatusDot(state: .verified)
            let command = Self.label(server.command, color: .labelColor, font: DS.Text.code(12))
            command.lineBreakMode = .byTruncatingMiddle
            command.toolTip = server.command
            command.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let address = Self.label(server.address, color: .secondaryLabelColor, font: DS.Text.caption(.medium))
            let open = Self.button("Open", label: "Open \(server.address) in the browser") { [weak self] in self?.onOpenServer?(server) }
            let stop = Self.button("Stop", label: "Stop \(server.program)") { [weak self] in self?.onStopServer?(server) }
            let actions = Self.row([address, NSView(), open, stop], spacing: DS.Spacing.s)
            let server = Self.column([Self.row([dot, command], spacing: DS.Spacing.m), actions], spacing: DS.Spacing.xxs, label: "\(server.command), serving \(server.address)")
            views.append(server)
        }
        for subagent in content.subagents {
            let dot = DS.StatusDot(state: .working)
            let name = [subagent.type, subagent.title].compactMap { $0 }.joined(separator: " \u{00B7} ")
            let text = Self.label(name, color: .labelColor, font: DS.Text.body())
            text.lineBreakMode = .byTruncatingTail
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let row = Self.row([dot, text], spacing: DS.Spacing.m)
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.staticText)
            row.setAccessibilityLabel("Subagent \(name), running")
            views.append(row)
        }
        return Self.column(views, spacing: DS.Spacing.m, label: "Running")
    }

    private func contextSection(_ context: Content.Context) -> NSView {
        let tint: NSColor
        switch context.status {
        case .comfortable: tint = .secondaryLabelColor
        case .approaching: tint = .systemOrange
        case .critical: tint = .systemRed
        }
        let percent = "\(Int((context.fraction * 100).rounded()))%"
        let bar = NowBar(fraction: context.fraction, tint: tint)
        let detail = Self.label("\(UsageFormatting.tokens(context.used)) of \(UsageFormatting.tokens(context.window)) tokens", color: .secondaryLabelColor, font: DS.Text.caption())
        return Self.column([Self.sectionHeader("Context", detail: percent), bar, detail], spacing: DS.Spacing.s, label: "Context, \(percent) used")
    }

    // MARK: Elapsed time

    /// Ticks once a second while the agent works and the margin is on screen, and changes only
    /// the elapsed label.
    private func updateElapsedTimer() {
        let ticking = elapsedLabel != nil && window != nil
        if !ticking {
            elapsedTimer?.invalidate()
            elapsedTimer = nil
        } else if elapsedTimer == nil {
            elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
    }

    private func tick() {
        guard let elapsedLabel, case .working(let since?, _) = content.status else { return }
        elapsedLabel.stringValue = Self.elapsed(since: since)
    }

    static func elapsed(since: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }

    // MARK: Pieces

    fileprivate static func sectionHeader(_ title: String, detail: String?) -> NSView {
        // Side's one uppercase: the section label, tracked (Direction 02 §2.6).
        let header = NSTextField(labelWithAttributedString: NSAttributedString(string: title.uppercased(), attributes: DS.Text.sectionLabelAttributes))
        var views: [NSView] = [header]
        if let detail {
            views.append(NSView())
            views.append(label(detail, color: .tertiaryLabelColor, font: DS.Text.caption()))
        }
        return row(views, spacing: DS.Spacing.s)
    }

    fileprivate static func row(_ views: [NSView], spacing: CGFloat, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = alignment
        row.spacing = spacing
        return row
    }

    fileprivate static func column(_ views: [NSView], spacing: CGFloat, label: String) -> NSStackView {
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        column.setAccessibilityElement(true)
        column.setAccessibilityRole(.group)
        column.setAccessibilityLabel(label)
        return column
    }

    fileprivate static func label(_ text: String, color: NSColor, font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        // Truncates before it could widen the window (whose stay-put is 500).
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(400), for: .horizontal)
        return label
    }

    fileprivate static func wrapping(_ text: String, color: NSColor, font: NSFont, lines: Int) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.maximumNumberOfLines = lines
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Wraps at whatever width the margin gives it.
        label.preferredMaxLayoutWidth = 0
        return label
    }

    private static func symbol(_ name: String, tint: NSColor) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        view.contentTintColor = tint
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 12).isActive = true
        view.heightAnchor.constraint(equalToConstant: 17).isActive = true
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    fileprivate static func button(_ title: String, label: String, action: @escaping () -> Void) -> NSButton {
        let button = ClosureButton(action: action)
        button.title = title
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.font = DS.Text.caption(.medium)
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    /// Its content's height at its current width: a popover's size.
    var contentHeight: CGFloat {
        layoutSubtreeIfNeeded()
        return stack.fittingSize.height
    }

    // MARK: Testing

    /// What it shows, a line each: the status, the plan, what runs, the context.
    var stateForTesting: String {
        var lines: [String] = []
        switch content.status {
        case .none: break
        case .working(_, let step): lines.append("status working \(step ?? "-")")
        case .needsYou(let text): lines.append("status needs-you \(text)")
        case .failed(let text): lines.append("status failed \(text)")
        }
        lines += content.plan.map { "plan \($0.status.rawValue) \($0.content)" }
        lines += content.servers.map { "server \($0.address) \($0.command)" }
        lines += content.subagents.map { "subagent \($0.title)" }
        if let context = content.context { lines.append("context \(context.used) \(context.window)") }
        return lines.joined(separator: "\n")
    }
}

/// A thin bar: how much of something is done or used.
private final class NowBar: NSView {
    private let fill = NSView()
    static let height: CGFloat = 3

    init(fraction: Double, tint: NSColor) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        bindLayerBackground(DS.Color.overlay)
        fill.wantsLayer = true
        fill.layer?.cornerRadius = Self.height / 2
        fill.bindLayerBackground(tint)
        fill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fill)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            fill.leadingAnchor.constraint(equalTo: leadingAnchor),
            fill.topAnchor.constraint(equalTo: topAnchor),
            fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            fill.widthAnchor.constraint(equalTo: widthAnchor, multiplier: max(0.001, min(1, fraction))),
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}

/// A scroll view over the stage that hands a scroll to the conversation while what it holds
/// fits: a margin that swallowed the wheel would leave the conversation stuck under the pointer.
private final class PassthroughScrollView: NSScrollView {
    weak var passthrough: NSScrollView?

    override func scrollWheel(with event: NSEvent) {
        let contentHeight = documentView?.frame.height ?? 0
        if contentHeight <= contentView.bounds.height + 0.5, let passthrough {
            passthrough.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// The Agent stage's leading margin (SIDE_RFC_AGENT_MARGINS.md, step 2): where the conversation
/// has been. A row per message you sent, its first lines, when, and how the turn went; under it,
/// what the agent changed in that turn (its checkpoints, which no longer interrupt the
/// conversation); compactions as dividers. Click a message to go to it, a change to see its files
/// and diff (and undo it). The message the conversation is showing is drawn stronger.
final class AgentOutlineView: NSView {
    struct Content: Equatable {
        enum Item: Equatable {
            /// `id`: the message's entry index.
            case message(id: Int, text: String, sentAt: Date, state: DS.StatusState?, changes: [Change])
            case compaction
        }
        struct Change: Equatable {
            let checkpoint: UUID
            let intent: String
            let files: Int
            /// Nil for a checkpoint recorded before line counts were.
            let added: Int?
            let removed: Int?
        }
        var items: [Item] = []
        var messageCount: Int { items.filter { if case .message = $0 { return true } else { return false } }.count }
    }

    var onJump: ((Int) -> Void)?
    var onOpenChange: ((UUID) -> Void)?
    weak var scrollTarget: NSScrollView? {
        didSet { scroll.passthrough = scrollTarget }
    }
    /// The message the conversation is showing.
    var current: Int? {
        didSet {
            guard current != oldValue else { return }
            for row in rows { row.isCurrent = row.id == current }
            if let row = rows.first(where: { $0.id == current }) { row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -DS.Spacing.l)) }
        }
    }

    private(set) var content = Content()
    private let scroll = PassthroughScrollView()
    private let stack = FlippedStackView()
    private var rows: [OutlineMessageRow] = []
    private(set) var rebuildsForTesting = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("This conversation")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Redraws only when something it shows changed; a new message's row fades in.
    func show(_ content: Content) {
        guard content != self.content else { return }
        let grew = content.items.count > self.content.items.count && !self.content.items.isEmpty
        self.content = content
        rebuild()
        if grew, window != nil, let last = stack.arrangedSubviews.last { DS.Motion.appear(last, distance: 0) }
    }

    private func rebuild() {
        rebuildsForTesting += 1
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        rows = []
        let header = AgentNowView.sectionHeader("Conversation", detail: content.messageCount == 1 ? "1 message" : "\(content.messageCount) messages")
        // In line with the rows' text, inside their hover shading.
        (header as? NSStackView)?.edgeInsets = NSEdgeInsets(top: 0, left: DS.Spacing.s, bottom: 0, right: DS.Spacing.s)
        add(header)
        stack.setCustomSpacing(DS.Spacing.m, after: header)
        for item in content.items {
            switch item {
            case .message(let id, let text, let sentAt, let state, let changes):
                let row = OutlineMessageRow(id: id, text: text, time: Self.time(sentAt), state: state,
                                            changes: changes.map(changeButton))
                row.onClick = { [weak self] in self?.onJump?(id) }
                row.isCurrent = id == current
                rows.append(row)
                add(row)
            case .compaction:
                add(Self.divider())
            }
        }
    }

    private func add(_ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    /// "+12 −3 · 2 files", the diff's colors on the counts; opens the checkpoint's sheet.
    private func changeButton(_ change: Content.Change) -> NSButton {
        let font = DS.Text.caption(.medium)
        let title = NSMutableAttributedString()
        if let added = change.added, let removed = change.removed {
            title.append(NSAttributedString(string: "+\(added)", attributes: [.font: font, .foregroundColor: DiffBody.addedText]))
            title.append(NSAttributedString(string: " \u{2212}\(removed)", attributes: [.font: font, .foregroundColor: DiffBody.removedText]))
            title.append(NSAttributedString(string: " \u{00B7} ", attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        title.append(NSAttributedString(string: change.files == 1 ? "1 file" : "\(change.files) files", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        let id = change.checkpoint
        let label = "Show the changes: \(change.intent)"
        let button = AgentNowView.button("", label: label) { [weak self] in self?.onOpenChange?(id) }
        button.attributedTitle = title
        button.toolTip = change.intent
        return button
    }

    private static func divider() -> NSView {
        let rule = NSBox()
        rule.boxType = .separator
        let text = AgentNowView.label("Compacted", color: .tertiaryLabelColor, font: DS.Text.caption())
        text.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = AgentNowView.row([text, rule], spacing: DS.Spacing.s)
        row.edgeInsets = NSEdgeInsets(top: DS.Spacing.s, left: DS.Spacing.s, bottom: DS.Spacing.s, right: 0)
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel("The conversation was compacted here")
        return row
    }

    /// The time alone today; the day too before that.
    static func time(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    var contentHeight: CGFloat {
        layoutSubtreeIfNeeded()
        return stack.fittingSize.height
    }

    // MARK: Testing

    var stateForTesting: String {
        (["current \(current.map(String.init) ?? "-")"] + content.items.map { item in
            switch item {
            case .message(let id, let text, _, let state, let changes):
                return "message \(id) \(state.map { "\($0)" } ?? "-") \(text)" + changes.map { " [\($0.files) +\($0.added ?? -1) -\($0.removed ?? -1)]" }.joined()
            case .compaction:
                return "compaction"
            }
        }).joined(separator: "\n")
    }

    func clickChangeForTesting(message id: Int) {
        rows.first { $0.id == id }?.changeButtons.first?.performClick(nil)
    }
}

/// A message in the outline: its first lines and time, a status dot when the turn failed or waits
/// on you, and its changes. Hover shades it; a click goes to the message.
private final class OutlineMessageRow: NSView {
    let id: Int
    let changeButtons: [NSButton]
    var onClick: (() -> Void)?
    var isCurrent = false {
        didSet {
            guard isCurrent != oldValue else { return }
            text.textColor = isCurrent ? .labelColor : .secondaryLabelColor
            setAccessibilitySelected(isCurrent)
        }
    }
    private let text: NSTextField
    private var hovered = false {
        didSet { if hovered != oldValue { bindLayerBackground(hovered ? DS.Color.hoverCapsule : .clear) } }
    }

    init(id: Int, text: String, time: String, state: DS.StatusState?, changes: [NSButton]) {
        self.id = id
        self.changeButtons = changes
        self.text = AgentNowView.wrapping(text, color: .secondaryLabelColor, font: DS.Text.body(), lines: 2)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.control
        let timeLabel = AgentNowView.label(time, color: .tertiaryLabelColor, font: DS.Text.caption())
        var head: [NSView] = [timeLabel]
        if let state {
            head.append(DS.StatusDot(state: state))
        }
        var views: [NSView] = [AgentNowView.row(head, spacing: DS.Spacing.xs), self.text]
        if !changes.isEmpty {
            let changesColumn = NSStackView(views: changes)
            changesColumn.orientation = .vertical
            changesColumn.alignment = .leading
            changesColumn.spacing = DS.Spacing.xxs
            views.append(changesColumn)
        }
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = DS.Spacing.xxs
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.s),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.s),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.s),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.s),
            self.text.widthAnchor.constraint(equalTo: column.widthAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        let status = state == .failed ? ", failed" : state == .needsYou ? ", needs you" : ""
        setAccessibilityLabel("\(text), \(time)\(status)")
        setAccessibilityHelp("Goes to this message")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

// MARK: - Narrow windows (SIDE_RFC_AGENT_MARGINS.md, step 3)

/// A margin folded to a few glyphs, on a window too narrow for it: the now margin as a status
/// dot, "2/3" for the plan, running subagents, context used; the outline as how many messages
/// and how many files changed. Click to open the margin in a popover.
final class AgentMarginGlyphs: NSView {
    struct Glyph: Equatable {
        enum Mark: Equatable {
            case symbol(String)
            case dot(DS.StatusState)
        }
        let mark: Mark
        let text: String
        let tint: NSColor
        /// What VoiceOver says for it.
        let spoken: String
    }

    static let width: CGFloat = 44
    var onClick: (() -> Void)?
    private(set) var glyphs: [Glyph] = []
    private let stack = NSStackView()
    private var hovered = false {
        didSet { if hovered != oldValue { bindLayerBackground(hovered ? DS.Color.hoverCapsule : .clear) } }
    }

    init(label: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.control
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = DS.Spacing.m
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.m),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.m),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp(label)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Hidden with none to show; redrawn only on change.
    func show(_ glyphs: [Glyph]) {
        isHidden = glyphs.isEmpty
        guard glyphs != self.glyphs else { return }
        self.glyphs = glyphs
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for glyph in glyphs {
            var views: [NSView] = []
            switch glyph.mark {
            case .symbol(let name):
                let image = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
                image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                image.contentTintColor = glyph.tint
                views.append(image)
            case .dot(let state):
                views.append(DS.StatusDot(state: state))
            }
            if !glyph.text.isEmpty {
                let label = AgentNowView.label(glyph.text, color: glyph.tint, font: DS.Text.caption(.medium))
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
                views.append(label)
            }
            let item = NSStackView(views: views)
            item.orientation = .vertical
            item.alignment = .centerX
            item.spacing = DS.Spacing.xxs
            stack.addArrangedSubview(item)
        }
        setAccessibilityLabel(glyphs.map(\.spoken).joined(separator: ", "))
    }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    var stateForTesting: String { isHidden ? "hidden" : glyphs.map { $0.spoken }.joined(separator: " | ") }
}

extension AgentNowView.Content {
    /// The now margin folded: status, plan, subagents, context. Servers stay in the strip above
    /// the composer, where they have their buttons.
    var glyphs: [AgentMarginGlyphs.Glyph] {
        var glyphs: [AgentMarginGlyphs.Glyph] = []
        switch status {
        case .none: break
        case .working: glyphs.append(.init(mark: .dot(.working), text: "", tint: .secondaryLabelColor, spoken: "Working"))
        case .needsYou: glyphs.append(.init(mark: .dot(.needsYou), text: "", tint: .secondaryLabelColor, spoken: "Needs you"))
        case .failed: glyphs.append(.init(mark: .dot(.failed), text: "", tint: .secondaryLabelColor, spoken: "Stopped"))
        }
        if !plan.isEmpty {
            let done = plan.filter { $0.status == .completed }.count
            glyphs.append(.init(mark: .symbol("checklist"), text: "\(done)/\(plan.count)", tint: .secondaryLabelColor, spoken: "Plan, \(done) of \(plan.count) done"))
        }
        if !subagents.isEmpty {
            glyphs.append(.init(mark: .symbol("person.2"), text: "\(subagents.count)", tint: .secondaryLabelColor,
                                spoken: subagents.count == 1 ? "1 subagent running" : "\(subagents.count) subagents running"))
        }
        if let context {
            let tint: NSColor = context.status == .critical ? .systemRed : context.status == .approaching ? .systemOrange : .secondaryLabelColor
            let percent = Int((context.fraction * 100).rounded())
            glyphs.append(.init(mark: .symbol("gauge.with.dots.needle.33percent"), text: "\(percent)%", tint: tint, spoken: "Context \(percent)% used"))
        }
        return glyphs
    }
}

extension AgentOutlineView.Content {
    /// The outline folded: how many messages, how many files the turns changed.
    var glyphs: [AgentMarginGlyphs.Glyph] {
        guard messageCount > 0 else { return [] }
        var glyphs: [AgentMarginGlyphs.Glyph] = [.init(mark: .symbol("text.bubble"), text: "\(messageCount)", tint: .secondaryLabelColor,
                                                       spoken: messageCount == 1 ? "1 message" : "\(messageCount) messages")]
        let changes = items.flatMap { item -> [Change] in if case .message(_, _, _, _, let changes) = item { return changes } else { return [] } }
        if !changes.isEmpty {
            let files = changes.reduce(0) { $0 + $1.files }
            glyphs.append(.init(mark: .symbol("plusminus"), text: "\(files)", tint: .secondaryLabelColor,
                                spoken: changes.count == 1 ? "1 change" : "\(changes.count) changes"))
        }
        return glyphs
    }
}
