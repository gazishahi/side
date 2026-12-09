import AppKit
import SideAgents

/// Inline review card for one proposed `run_shell_command` call — `ProposedEditView`'s sibling
/// for commands rather than edits. Simpler by design: there's no diff to render, just the exact
/// command text that will be typed into the track's own visible Run session if approved.
final class CommandProposalView: NSView {
    var onApply: (() -> Void)?
    var onReject: (() -> Void)?

    private let headerLabel = NSTextField(labelWithString: "")
    private let commandLabel = NSTextField(wrappingLabelWithString: "")
    private let warningLabel = NSTextField(wrappingLabelWithString: "")
    // Made only for a proposal, which decides: an agent's command, one per line of a long turn's
    // group, has none, and a titled button's sizing was most of a card's making (2026-12-08).
    private lazy var applyButton = NSButton(title: "Run", target: nil, action: nil)
    private lazy var rejectButton = NSButton(title: "Reject", target: nil, action: nil)
    private let resolutionLabel = NSTextField(labelWithString: "")
    private let buttonRow = NSStackView()
    /// The terminal's last lines once the command has run (Direction 02 §5.1) — what it printed,
    /// right here, without a trip to Run.
    private let tailStack = NSStackView()
    private var tailTop: NSLayoutConstraint!
    static let tailLineCount = 40

    convenience init(command: ProposedCommand) {
        // A named task says what it *is*, not just what it runs — "Run the test task" is a
        // decision the user can make at a glance; a command line is something they have to
        // parse first. The command itself stays visible below either way.
        let header = command.spawnRequest != nil ? "Hand work to a subtrack"
            : command.fetchURL != nil ? "Fetch a web page"
            : (command.taskName.map { "Run the \($0) task" } ?? "Run in terminal")
        var warning: String?
        if case .destructive(let reason) = command.riskLevel { warning = reason }
        self.init(header: header, command: command.command, warning: warning)
        if command.spawnRequest != nil { applyButton.title = "Create" }
    }

    /// An outside agent's command (Claude Code's Bash, Codex's exec): the agent has already
    /// asked, so there's nothing to decide; the card shows what it prints as it reports it.
    convenience init(agentCommand: AgentCommandPresentation) {
        self.init(header: "Run in terminal", command: agentCommand.command, warning: nil, compact: true)
        update(agentCommand)
    }

    private init(header: String, command: String, warning: String?, compact: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.surface
        bindLayerBackground(DS.Color.raised)
        headerLabel.stringValue = header
        headerLabel.font = DS.Text.body(.semibold)

        commandLabel.stringValue = command
        commandLabel.font = DS.Text.code(12, weight: .regular)
        commandLabel.textColor = .labelColor
        commandLabel.isSelectable = true
        commandLabel.translatesAutoresizingMaskIntoConstraints = false

        warningLabel.font = DS.Text.caption(.semibold)
        warningLabel.textColor = DS.Color.statusFailed
        warningLabel.translatesAutoresizingMaskIntoConstraints = false

        // Destructive commands never auto-run (see AgentRunner.handleToolOutcomes) and say why
        // here, in words: a human has to read the reason before clicking Run. (No red border —
        // Direction 02 §2.1; a tinted enclosure was the easiest thing to scroll past anyway.)
        if let reason = warning {
            warningLabel.stringValue = "⚠︎ \(reason)"
            warningLabel.isHidden = false
        } else {
            warningLabel.isHidden = true
            // A hidden NSView still participates in Auto Layout (unlike a collapsed stack view
            // arranged subview) — without pinning its height to zero, its intrinsic
            // single-empty-line height would still push the button row down, leaving an
            // unexplained gap on every ordinary command's card.
            warningLabel.heightAnchor.constraint(equalToConstant: 0).isActive = true
        }

        resolutionLabel.font = DS.Text.caption(.medium)
        resolutionLabel.isHidden = true
        runningRing.isHidden = true

        tailStack.orientation = .vertical
        tailStack.alignment = .trailing
        tailStack.spacing = DS.Spacing.s
        tailStack.translatesAutoresizingMaskIntoConstraints = false

        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        if compact {
            layOutAsOneLine()
            return
        }

        applyButton.bezelStyle = .rounded
        applyButton.controlSize = .small
        applyButton.keyEquivalent = "\r"
        applyButton.target = self
        applyButton.action = #selector(applyTapped)
        rejectButton.bezelStyle = .rounded
        rejectButton.controlSize = .small
        rejectButton.target = self
        rejectButton.action = #selector(rejectTapped)

        buttonRow.orientation = .horizontal
        buttonRow.spacing = DS.Spacing.m
        buttonRow.addArrangedSubview(applyButton)
        buttonRow.addArrangedSubview(rejectButton)
        buttonRow.addArrangedSubview(runningRing)
        buttonRow.addArrangedSubview(resolutionLabel)
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerLabel)
        addSubview(commandLabel)
        addSubview(warningLabel)
        addSubview(buttonRow)
        addSubview(tailStack)
        tailTop = tailStack.topAnchor.constraint(equalTo: buttonRow.bottomAnchor, constant: 0)
        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            headerLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            commandLabel.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 6),
            commandLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            commandLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            warningLabel.topAnchor.constraint(equalTo: commandLabel.bottomAnchor, constant: warningLabel.isHidden ? 0 : 6),
            warningLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            warningLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            buttonRow.topAnchor.constraint(equalTo: warningLabel.bottomAnchor, constant: 8),
            buttonRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            tailTop,
            tailStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            tailStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            tailStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Called once the decision is made (or, for an executed command, once its output comes
    /// back) — the card stays in the transcript as a record of what ran and what it produced,
    /// rather than vanishing.
    func showResolution(_ text: String, color: NSColor) {
        applyButton.isHidden = true
        rejectButton.isHidden = true
        resolutionLabel.stringValue = text
        resolutionLabel.textColor = color
        resolutionLabel.isHidden = false
    }

    /// The last `tailLineCount` lines of what the command printed, in code type on `overlay`
    /// (the card is `raised`), radius 10, with "Open in Terminal" when there's a terminal to go to.
    func showOutputTail(_ output: String, onOpenInRun: (() -> Void)?) {
        tailStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(Self.tailLineCount).joined(separator: "\n").trimmingCharacters(in: .newlines)
        guard !tail.isEmpty || onOpenInRun != nil else { return }
        tailTop.constant = 8
        if !tail.isEmpty {
            let text = NSTextView()
            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.font = DS.Text.code(11, weight: .regular)
            text.textColor = .secondaryLabelColor
            text.string = tail
            text.textContainerInset = NSSize(width: 10, height: 8)
            text.isVerticallyResizable = true
            text.autoresizingMask = [.width]
            text.textContainer?.widthTracksTextView = true
            let scroll = NSScrollView()
            scroll.documentView = text
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.translatesAutoresizingMaskIntoConstraints = false
            // The tone lives on a plain container: a scroll view's own layer fill never shows.
            let surface = NSView()
            surface.wantsLayer = true
            surface.layer?.cornerRadius = DS.Radius.surface
            surface.layer?.masksToBounds = true
            surface.bindLayerBackground(DS.Color.overlay)
            surface.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(scroll)
            let lineHeight = ceil(DS.Text.code(11).boundingRectForFont.height)
            let shown = min(tail.split(separator: "\n", omittingEmptySubsequences: false).count, 14)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: surface.topAnchor), scroll.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
                scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
                surface.heightAnchor.constraint(equalToConstant: CGFloat(shown) * lineHeight + 18),
            ])
            tailStack.addArrangedSubview(surface)
            surface.widthAnchor.constraint(equalTo: tailStack.widthAnchor).isActive = true
            // Starts at the end, where a command's result — and its error — lives.
            DispatchQueue.main.async { text.scrollToEndOfDocument(nil) }
            scroll.setAccessibilityLabel("Command output, last lines")
        }
        if let onOpenInRun {
            let open = NSButton(title: "Open in Terminal", target: nil, action: nil)
            open.isBordered = false
            open.attributedTitle = NSAttributedString(string: "Open in Terminal", attributes: [.font: DS.Text.caption(.medium), .foregroundColor: NSColor.labelColor])
            openInRun = onOpenInRun
            open.target = self
            open.action = #selector(openInRunTapped)
            tailStack.addArrangedSubview(open)
        }
    }

    // MARK: An outside agent's command

    /// An agent's command is one line: the command (without its `cd` into the worktree), how it
    /// went, and a chevron. Clicking it opens the whole command and what it printed. A titled
    /// card with the command wrapped over three lines took the conversation's room even with
    /// its output folded (the owner, 2026-12-02).
    private var isOneLine = false
    private var fullCommand = ""

    private func layOutAsOneLine() {
        isOneLine = true
        commandLabel.font = DS.Text.code(12, weight: .regular)
        commandLabel.textColor = .labelColor
        commandLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commandLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        resolutionLabel.font = DS.Text.caption(.medium)
        resolutionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The ring (while it runs) and the words: a stack, so a hidden ring takes no room.
        let status = NSStackView(views: [runningRing, resolutionLabel, outputToggle])
        status.orientation = .horizontal
        status.spacing = DS.Spacing.xs
        status.alignment = .centerY
        status.setHuggingPriority(.required, for: .horizontal)
        status.translatesAutoresizingMaskIntoConstraints = false
        outputToggle.isBordered = false
        outputToggle.imagePosition = .imageOnly
        outputToggle.contentTintColor = .tertiaryLabelColor
        outputToggle.target = self
        outputToggle.action = #selector(outputToggleTapped)
        latestLine.font = DS.Text.code(11, weight: .regular)
        latestLine.textColor = .secondaryLabelColor
        latestLine.lineBreakMode = .byTruncatingTail
        latestLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        latestLine.isHidden = true
        tailStack.alignment = .leading
        for view in [commandLabel, status, tailStack] as [NSView] { addSubview(view) }
        let firstLine = ceil(DS.Text.code(12).boundingRectForFont.height)
        tailStack.addArrangedSubview(latestLine)
        latestLine.widthAnchor.constraint(equalTo: tailStack.widthAnchor).isActive = true
        tailTop = tailStack.topAnchor.constraint(equalTo: commandLabel.bottomAnchor, constant: 0)
        NSLayoutConstraint.activate([
            commandLabel.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.m),
            commandLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.xl),
            status.leadingAnchor.constraint(equalTo: commandLabel.trailingAnchor, constant: DS.Spacing.m),
            status.centerYAnchor.constraint(equalTo: commandLabel.topAnchor, constant: firstLine / 2),
            status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            outputToggle.widthAnchor.constraint(equalToConstant: 16),
            tailTop,
            tailStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.xl),
            tailStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.xl),
            tailStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.m),
        ])
        let click = NSClickGestureRecognizer(target: self, action: #selector(rowClicked(_:)))
        addGestureRecognizer(click)
        refreshCommandLine()
    }

    /// The command as the line shows it: folded, one line without a leading `cd` into the
    /// worktree; open, all of it, wrapped and selectable.
    private func refreshCommandLine() {
        guard isOneLine else { return }
        commandLabel.stringValue = outputShown ? fullCommand : Self.withoutLeadingCD(fullCommand)
        commandLabel.maximumNumberOfLines = outputShown ? 0 : 1
        commandLabel.lineBreakMode = outputShown ? .byCharWrapping : .byTruncatingTail
        commandLabel.isSelectable = outputShown
        commandLabel.toolTip = outputShown ? nil : fullCommand
        runningRing.isHidden = !isRunningNow
        let chevron = outputShown ? "chevron.down" : "chevron.right"
        outputToggle.image = NSImage(systemSymbolName: chevron, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        // Nothing to open: the chevron's room stays, so every line's status lines up.
        let opens = outputLines > 0 || fullCommand != Self.withoutLeadingCD(fullCommand)
        outputToggle.alphaValue = opens ? 1 : 0
        outputToggle.isEnabled = opens
    }

    /// `cd "<somewhere>" && rest` → `rest`: agents prefix the worktree they're in to every command.
    static func withoutLeadingCD(_ command: String) -> String {
        let pattern = #"^\s*cd\s+("[^"]*"|'[^']*'|\S+)\s*(&&|;)\s*"#
        guard let range = command.range(of: pattern, options: .regularExpression) else { return command }
        let rest = command[range.upperBound...]
        return rest.isEmpty ? command : String(rest)
    }

    @objc private func rowClicked(_ recognizer: NSClickGestureRecognizer) {
        guard outputToggle.isEnabled else { return }
        // A click in the open command's text is selecting it, not folding the card.
        if outputShown, commandLabel.frame.contains(recognizer.location(in: self)) { return }
        if outputSurface.map({ !$0.isHidden && $0.frame.contains(convert(recognizer.location(in: self), to: tailStack)) }) == true { return }
        outputToggleTapped()
    }

    private let runningRing = ProgressRing()
    private var liveText: NSTextView?
    private var liveHeight: NSLayoutConstraint?
    /// The output is folded away by default: the command, how it went, and (while it runs) its
    /// latest line, with Show Output for the rest. Fourteen lines of every command took the
    /// conversation's room (the owner, 2026-12-01). A failure opens it, unless the person chose.
    private var outputShown = false
    private var outputChosen = false
    private var outputSurface: NSView?
    /// Untitled (one line) or titled in `showLiveOutput`: made without a title to size.
    private let outputToggle = NSButton(frame: .zero)
    private let latestLine = NSTextField(labelWithString: "")
    private var outputLines = 0
    private var isRunningNow = false
    private var runningSince: Date?
    private var elapsedTimer: Timer?

    /// The command as the agent last reported it: its line, what it has printed (all of what the
    /// card keeps, scrollable, following the end unless scrolled up), and how it ended.
    func update(_ presentation: AgentCommandPresentation) {
        fullCommand = presentation.command
        commandLabel.stringValue = presentation.command
        isRunningNow = presentation.isRunning
        if case .failed = presentation.state, !outputChosen { outputShown = true }
        showLiveOutput(presentation.output, truncated: presentation.isTruncated)
        runningRing.isHidden = !presentation.isRunning
        resolutionLabel.isHidden = false
        switch presentation.state {
        case .running:
            if runningSince == nil { runningSince = Date() }
            resolutionLabel.textColor = .secondaryLabelColor
            refreshElapsed()
            if elapsedTimer == nil, window != nil { startElapsedTimer() }
        case .finished where presentation.runsInBackground:
            // It runs on: the strip above the composer says while it serves.
            stopElapsed()
            resolutionLabel.stringValue = "In background"
            resolutionLabel.textColor = .secondaryLabelColor
        case .finished(let code):
            stopElapsed()
            resolutionLabel.stringValue = code.map { $0 == 0 ? "Ran" : "Ran · exit \($0)" } ?? "Ran"
            resolutionLabel.textColor = DS.Color.statusVerified
        case .failed(let code):
            stopElapsed()
            resolutionLabel.stringValue = code.map { "Failed · exit \($0)" } ?? "Failed"
            resolutionLabel.textColor = DS.Color.statusFailed
        case .stopped:
            stopElapsed()
            resolutionLabel.stringValue = "Stopped"
            resolutionLabel.textColor = .secondaryLabelColor
        }
        refreshCommandLine()
        setAccessibilityLabel("\(headerLabel.stringValue): \(presentation.command), \(resolutionLabel.stringValue)")
    }

    var commandLineForTesting: String { commandLabel.stringValue }
    var agentStatusForTesting: String { resolutionLabel.stringValue }
    var liveOutputForTesting: String? { liveText?.string ?? (outputText.isEmpty ? nil : outputText) }
    var outputShownForTesting: Bool { outputSurface.map { !$0.isHidden } ?? false }
    var outputViewBuiltForTesting: Bool { liveText != nil }
    var latestLineForTesting: String? { latestLine.isHidden ? nil : latestLine.stringValue }
    var outputToggleForTesting: String { isOneLine ? (outputToggle.accessibilityLabel() ?? "") : outputToggle.title }
    func toggleOutputForTesting() { outputToggleTapped() }

    @objc private func outputToggleTapped() {
        outputChosen = true
        outputShown.toggle()
        refreshOutputFold()
    }

    /// Shown or folded, with the toggle's words and the running command's latest line.
    private func refreshOutputFold() {
        outputSurface?.isHidden = !outputShown
        let words = outputShown ? "Hide Output" : (outputLines == 1 ? "Show Output (1 line)" : "Show Output (\(outputLines) lines)")
        if isOneLine {
            outputToggle.setAccessibilityLabel(words)
            outputToggle.toolTip = words
        } else {
            outputToggle.title = words
        }
        // Opened for the first time: its output's view is built now (see `showLiveOutput`).
        if outputShown, liveText == nil, !outputText.isEmpty { return buildOutputView() }
        let last = outputText.split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        latestLine.stringValue = last
        latestLine.isHidden = outputShown || !isRunningNow || last.isEmpty
        if isOneLine {
            tailTop.constant = outputShown || !latestLine.isHidden ? DS.Spacing.s : 0
            refreshCommandLine()
        }
        if outputShown, let liveText { DispatchQueue.main.async { liveText.scrollToEndOfDocument(nil) } }
    }

    private func refreshElapsed() {
        let seconds = Int(Date().timeIntervalSince(runningSince ?? Date()))
        resolutionLabel.stringValue = seconds < 1 ? "Running" : "Running · \(seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s")"
    }

    private func startElapsedTimer() {
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refreshElapsed() }
        }
    }

    private func stopElapsed() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        runningSince = nil
    }

    // The tick follows window membership (Swift 6 forbids touching the Timer in deinit).
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        if newWindow != nil, runningSince != nil { startElapsedTimer() }
    }

    /// What the command has printed, as the card holds it; its view is built when first shown.
    private var outputText = ""
    private var outputTruncated = false

    private static func outputHeight(lines: Int) -> CGFloat {
        CGFloat(min(lines, 14)) * ceil(DS.Text.code(11).boundingRectForFont.height) + 18
    }

    private func showLiveOutput(_ output: String, truncated: Bool) {
        let text = output.trimmingCharacters(in: .newlines)
        guard !text.isEmpty else { return }
        let lineHeight = ceil(DS.Text.code(11).boundingRectForFont.height)
        let lines = text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        let height = Self.outputHeight(lines: lines)
        outputText = text
        outputTruncated = truncated
        outputLines = lines
        // Folded, it isn't built: a long turn's group opened every card's text view at once,
        // and most stay folded (512 ms for 130 commands, the owner, 2026-12-08).
        if liveText == nil, isOneLine, !outputShown { return refreshOutputFold() }
        if let liveText, let scroll = liveText.enclosingScrollView {
            let clip = scroll.contentView
            let atEnd = clip.bounds.maxY >= liveText.frame.height - lineHeight * 2
            // New output extends the old: append it, rather than re-laying out every line kept.
            let old = liveText.string
            if text.hasPrefix(old), let storage = liveText.textStorage {
                let added = String(text.dropFirst(old.count))
                storage.append(NSAttributedString(string: added, attributes: [.font: DS.Text.code(11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]))
            } else if text != old {
                liveText.string = text
            }
            liveHeight?.constant = height
            if atEnd { liveText.scrollToEndOfDocument(nil) }
            refreshOutputFold()
            return
        }
        buildOutputView()
    }

    /// The output's scrolling text, on its surface, below the command.
    private func buildOutputView() {
        let text = outputText
        let truncated = outputTruncated
        let height = Self.outputHeight(lines: outputLines)
        tailTop.constant = 8
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = DS.Text.code(11, weight: .regular)
        textView.textColor = .secondaryLabelColor
        textView.string = text
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.setAccessibilityLabel(truncated ? "Command output, latest part" : "Command output")
        let surface = NSView()
        surface.wantsLayer = true
        surface.layer?.cornerRadius = DS.Radius.surface
        surface.layer?.masksToBounds = true
        surface.bindLayerBackground(DS.Color.overlay)
        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(scroll)
        let heightConstraint = surface.heightAnchor.constraint(equalToConstant: height)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: surface.topAnchor), scroll.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            heightConstraint,
        ])
        // The fold: the latest line (while it runs) and Show Output, above the output itself.
        latestLine.font = DS.Text.code(11, weight: .regular)
        latestLine.textColor = .secondaryLabelColor
        latestLine.lineBreakMode = .byTruncatingTail
        latestLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        outputToggle.isBordered = false
        outputToggle.font = DS.Text.caption(.medium)
        outputToggle.contentTintColor = .secondaryLabelColor
        outputToggle.target = self
        outputToggle.action = #selector(outputToggleTapped)
        outputToggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        if !isOneLine {
            let fold = NSStackView(views: [latestLine, NSView(), outputToggle])
            fold.orientation = .horizontal
            fold.alignment = .firstBaseline
            tailStack.addArrangedSubview(fold)
            fold.widthAnchor.constraint(equalTo: tailStack.widthAnchor).isActive = true
        }
        tailStack.addArrangedSubview(surface)
        surface.widthAnchor.constraint(equalTo: tailStack.widthAnchor).isActive = true
        liveText = textView
        liveHeight = heightConstraint
        outputSurface = surface
        refreshOutputFold()
        DispatchQueue.main.async { textView.scrollToEndOfDocument(nil) }
    }

    private var openInRun: (() -> Void)?
    @objc private func openInRunTapped() { openInRun?() }

    @objc private func applyTapped() { onApply?() }
    @objc private func rejectTapped() { onReject?() }
}
