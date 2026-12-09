import AppKit
import SideAgents

/// Messages typed while the agent works (SIDE_RFC_AGENT_STAGE_POLISH.md, step 5): sent one per
/// turn, in order, as each turn finishes. A Stop or an error pauses them rather than sending
/// them; nothing goes until the user resumes, sends one now, edits or removes it.
struct MessageQueue {
    struct Item: Equatable {
        let id: UUID
        var text: String
        var attachments: [AgentImageAttachment]

        init(text: String, attachments: [AgentImageAttachment] = []) {
            id = UUID()
            self.text = text
            self.attachments = attachments
        }

        static func == (lhs: Item, rhs: Item) -> Bool { lhs.id == rhs.id && lhs.text == rhs.text }
    }

    private(set) var items: [Item] = []
    /// Held after a Stop or an error.
    private(set) var isPaused = false

    var isEmpty: Bool { items.isEmpty }

    mutating func add(_ text: String, attachments: [AgentImageAttachment] = []) {
        items.append(Item(text: text, attachments: attachments))
    }

    /// Out of the queue: to edit, to send now, or gone.
    @discardableResult
    mutating func take(_ id: UUID) -> Item? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let item = items.remove(at: index)
        if items.isEmpty { isPaused = false }
        return item
    }

    /// A turn just ended in `phase`: the message to send now, if any. A clean finish sends the
    /// first; a Stop (idle) or an error (blocked) pauses what's waiting.
    mutating func next(afterTurnEndedIn phase: AgentRunPhase) -> Item? {
        guard !items.isEmpty else { return nil }
        switch phase {
        case .finishedTurn:
            return isPaused ? nil : items.removeFirst()
        case .idle, .blocked:
            isPaused = true
            return nil
        default:
            return nil
        }
    }

    /// Goes on when the running turn finishes.
    mutating func unpause() { isPaused = false }

    /// Unpaused, and the first one to send now.
    mutating func resume() -> Item? {
        isPaused = false
        return items.isEmpty ? nil : items.removeFirst()
    }
}

/// What waits above the composer: the servers the agent started (each with Open and Stop), then
/// the queue, each message on a line with Send Now, Edit and Remove, and, while paused, a line
/// saying so with Resume.
final class MessageQueueStrip: NSView {
    var onOpenServer: ((RunningServers.AgentServer) -> Void)?
    var onStopServer: ((RunningServers.AgentServer) -> Void)?
    private var servers: [RunningServers.AgentServer] = []
    private var queue = MessageQueue()

    var onSendNow: ((UUID) -> Void)?
    var onEdit: ((UUID) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onResume: (() -> Void)?

    private let glass = DS.makeGlass(cornerRadius: DS.Radius.surface)
    private let rows = NSStackView()
    static let shownItems = 3

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = DS.Spacing.xxs
        rows.edgeInsets = NSEdgeInsets(top: DS.Spacing.s, left: DS.Spacing.l, bottom: DS.Spacing.s, right: DS.Spacing.s)
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        addSubview(rows)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.topAnchor.constraint(equalTo: topAnchor), rows.bottomAnchor.constraint(equalTo: bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor), rows.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ queue: MessageQueue) { show(queue, servers: servers) }

    func show(servers: [RunningServers.AgentServer]) { show(queue, servers: servers) }

    func show(_ queue: MessageQueue, servers: [RunningServers.AgentServer]) {
        self.queue = queue
        self.servers = servers
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        isHidden = queue.isEmpty && servers.isEmpty
        for server in servers {
            let dot = Self.symbol("circle.fill")
            dot.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular)
            dot.contentTintColor = DS.Color.statusVerified
            let text = Self.label(server.command, color: .labelColor, font: DS.Text.code(12, weight: .regular))
            text.lineBreakMode = .byTruncatingMiddle
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.toolTip = server.command
            let address = Self.label(server.address, color: .secondaryLabelColor, font: DS.Text.caption(.medium))
            address.setContentCompressionResistancePriority(.required, for: .horizontal)
            addRow([dot, text, address, NSView(),
                    Self.button("Open", symbol: "safari", label: "Open \(server.address) in the browser") { [weak self] in self?.onOpenServer?(server) },
                    Self.button("Stop", symbol: "stop.fill", label: "Stop \(server.program)") { [weak self] in self?.onStopServer?(server) }])
        }
        guard !queue.isEmpty else { return finishAccessibility() }
        if queue.isPaused {
            let note = Self.label("Paused after the turn stopped", color: .secondaryLabelColor, font: DS.Text.caption(.medium))
            addRow([Self.symbol("pause.circle"), note, NSView(), Self.button("Resume", symbol: "play.fill", label: "Resume sending the queue") { [weak self] in self?.onResume?() }])
        }
        for item in queue.items.prefix(Self.shownItems) {
            let id = item.id
            let images = item.attachments.isEmpty ? "" : "  +\(item.attachments.count) image\(item.attachments.count == 1 ? "" : "s")"
            let text = Self.label(item.text.replacingOccurrences(of: "\n", with: " ") + images, color: .labelColor, font: DS.Text.body())
            text.lineBreakMode = .byTruncatingTail
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addRow([Self.symbol("clock"), text, NSView(),
                    Self.button("", symbol: "arrow.up.circle", label: "Send now, into the running turn") { [weak self] in self?.onSendNow?(id) },
                    Self.button("", symbol: "pencil", label: "Edit: back in the composer") { [weak self] in self?.onEdit?(id) },
                    Self.button("", symbol: "xmark", label: "Remove from the queue") { [weak self] in self?.onRemove?(id) }])
        }
        if queue.items.count > Self.shownItems {
            addRow([Self.label("+\(queue.items.count - Self.shownItems) more", color: .tertiaryLabelColor, font: DS.Text.caption())])
        }
        finishAccessibility()
    }

    private func finishAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        var parts: [String] = []
        if !servers.isEmpty { parts.append("\(servers.count) server\(servers.count == 1 ? "" : "s") the agent started") }
        if !queue.isEmpty { parts.append("\(queue.items.count) queued message\(queue.items.count == 1 ? "" : "s")\(queue.isPaused ? ", paused" : "")") }
        setAccessibilityLabel(parts.joined(separator: ", "))
    }

    /// The strip's lines, for tests: "paused", then each message.
    var linesForTesting: [String] {
        rows.arrangedSubviews.compactMap { row in
            (row as? NSStackView)?.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined()
        }
    }

    private func addRow(_ views: [NSView]) {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DS.Spacing.s
        rows.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: rows.widthAnchor, constant: -(DS.Spacing.l + DS.Spacing.s)).isActive = true
        row.heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    private static func label(_ text: String, color: NSColor, font: NSFont) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        return label
    }

    private static func symbol(_ name: String) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        view.contentTintColor = .tertiaryLabelColor
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    private static func button(_ title: String, symbol: String, label: String, action: @escaping () -> Void) -> NSButton {
        let button = ClosureButton(action: action)
        button.title = title
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.font = DS.Text.caption(.medium)
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }
}

/// A button that runs a closure.
private final class ClosureButton: NSButton {
    private let run: () -> Void
    init(action: @escaping () -> Void) {
        run = action
        super.init(frame: .zero)
        target = self
        self.action = #selector(fire)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func fire() { run() }
}
