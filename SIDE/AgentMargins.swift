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

    private static func sectionHeader(_ title: String, detail: String?) -> NSView {
        // Side's one uppercase: the section label, tracked (Direction 02 §2.6).
        let header = NSTextField(labelWithAttributedString: NSAttributedString(string: title.uppercased(), attributes: DS.Text.sectionLabelAttributes))
        var views: [NSView] = [header]
        if let detail {
            views.append(NSView())
            views.append(label(detail, color: .tertiaryLabelColor, font: DS.Text.caption()))
        }
        return row(views, spacing: DS.Spacing.s)
    }

    private static func row(_ views: [NSView], spacing: CGFloat, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = alignment
        row.spacing = spacing
        return row
    }

    private static func column(_ views: [NSView], spacing: CGFloat, label: String) -> NSStackView {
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

    private static func label(_ text: String, color: NSColor, font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        // Truncates before it could widen the window (whose stay-put is 500).
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(400), for: .horizontal)
        return label
    }

    private static func wrapping(_ text: String, color: NSColor, font: NSFont, lines: Int) -> NSTextField {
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

    private static func button(_ title: String, label: String, action: @escaping () -> Void) -> NSButton {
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
