import AppKit
import SideAgents

/// A subagent the agent started (Claude Code's Agent tool), as one line like a command's: its
/// task, how it's going, and a chevron. Opened, what it was asked, the steps it took (its own,
/// nested here rather than among the agent's) and what it reported (the owner, 2026-12-08).
final class SubagentCardView: NSView {
    private let symbol = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let runningRing = ProgressRing()
    private let chevron = NSImageView()
    private let body = NSStackView()
    private let promptLabel = NSTextField(wrappingLabelWithString: "")
    private let steps = NSStackView()
    private let reportLabel = NSTextField(wrappingLabelWithString: "")
    private var stepViews: [NSView] = []
    private var shown = false
    private var presentation: SubagentPresentation

    init(subagent: SubagentPresentation) {
        presentation = subagent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.surface
        bindLayerBackground(DS.Color.raised)

        symbol.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        symbol.contentTintColor = .secondaryLabelColor
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.font = DS.Text.body()
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // The title takes the room, so the status sits at the end as a command's does.
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        statusLabel.font = DS.Text.caption(.medium)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let line = NSStackView(views: [symbol, titleLabel, runningRing, statusLabel, chevron])
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = DS.Spacing.s
        line.setCustomSpacing(DS.Spacing.m, after: titleLabel)

        promptLabel.font = DS.Text.caption()
        promptLabel.textColor = .secondaryLabelColor
        promptLabel.maximumNumberOfLines = 4
        promptLabel.lineBreakMode = .byTruncatingTail
        promptLabel.isSelectable = true
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = DS.Spacing.xs
        reportLabel.font = DS.Text.body()
        reportLabel.textColor = .labelColor
        reportLabel.isSelectable = true
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = DS.Spacing.s
        for view in [promptLabel, steps, reportLabel] as [NSView] {
            body.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        body.isHidden = true

        let outer = NSStackView(views: [line, body])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = DS.Spacing.s
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalTo: outer.widthAnchor),
            body.widthAnchor.constraint(equalTo: outer.widthAnchor),
            outer.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.m),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.xl),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.m),
        ])
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(lineClicked(_:))))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        update(subagent)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ subagent: SubagentPresentation) {
        presentation = subagent
        // No name of its own: what it was asked to do, and its type when it isn't the default.
        let type = subagent.agentType.flatMap { $0 == "general-purpose" || $0.isEmpty ? nil : $0 }
        titleLabel.stringValue = ([type ?? "Subagent", subagent.title.isEmpty ? "Starting" : subagent.title]).joined(separator: " \u{00B7} ")
        toolTip = subagent.agentType
        let count = subagent.steps.count == 1 ? "1 step" : "\(subagent.steps.count) steps"
        runningRing.isHidden = !subagent.isRunning
        switch subagent.state {
        case .running:
            statusLabel.stringValue = subagent.steps.isEmpty ? "Running" : "Running \u{00B7} \(count)"
            statusLabel.textColor = .secondaryLabelColor
        case .finished:
            statusLabel.stringValue = "Done \u{00B7} \(count)"
            statusLabel.textColor = DS.Color.statusVerified
        case .failed:
            statusLabel.stringValue = "Failed"
            statusLabel.textColor = DS.Color.statusFailed
        case .stopped:
            statusLabel.stringValue = "Stopped"
            statusLabel.textColor = .secondaryLabelColor
        }
        setAccessibilityLabel("\(titleLabel.stringValue), \(statusLabel.stringValue)")
        refreshBody()
    }

    /// Opened: the prompt, each step (a command keeps its own card, open or folded), the report.
    /// Built only while open; the steps' views are kept and updated in place as more arrive.
    private func refreshBody() {
        chevron.image = NSImage(systemSymbolName: shown ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        body.isHidden = !shown
        guard shown else { return }
        let prompt = presentation.prompt
        promptLabel.stringValue = prompt
        promptLabel.isHidden = prompt.isEmpty
        for (index, step) in presentation.steps.enumerated() {
            if index < stepViews.count {
                switch step {
                case .command(let command): (stepViews[index] as? CommandProposalView)?.update(command)
                case .tool(let tool): (stepViews[index] as? NSTextField)?.stringValue = Self.toolText(tool)
                }
                continue
            }
            let view: NSView
            switch step {
            case .command(let command): view = CommandProposalView(agentCommand: command)
            case .tool(let tool):
                let label = NSTextField(labelWithString: Self.toolText(tool))
                label.font = DS.Text.caption()
                label.textColor = .secondaryLabelColor
                label.lineBreakMode = .byTruncatingTail
                view = label
            }
            steps.addArrangedSubview(view)
            if view is CommandProposalView { view.widthAnchor.constraint(equalTo: steps.widthAnchor).isActive = true }
            stepViews.append(view)
        }
        steps.isHidden = stepViews.isEmpty
        // The report is Markdown, as a reply is.
        reportLabel.attributedStringValue = MarkdownRenderer.render(presentation.report, baseFont: DS.Text.body(), textColor: .labelColor)
        reportLabel.isHidden = presentation.report.isEmpty
    }

    private static func toolText(_ tool: AgentToolPresentation) -> String {
        tool.status == .failed ? "\(tool.title) \u{00B7} failed" : tool.title
    }

    @objc private func lineClicked(_ recognizer: NSClickGestureRecognizer) {
        // Clicks inside the open body (selecting the report, a command's own chevron) stay there.
        if shown, body.frame.contains(recognizer.location(in: body.superview)) { return }
        toggle()
    }

    func toggle() {
        shown.toggle()
        refreshBody()
    }

    override func accessibilityPerformPress() -> Bool {
        toggle()
        return true
    }

    var isOpenForTesting: Bool { shown }
    var titleForTesting: String { titleLabel.stringValue }
    var statusForTesting: String { statusLabel.stringValue }
    var reportForTesting: String? { reportLabel.isHidden ? nil : reportLabel.stringValue }
    var stepCountForTesting: Int { stepViews.count }
}
