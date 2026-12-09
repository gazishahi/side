import AppKit
import SideAgents

/// Which outside agents are installed (harness RFC step 4), and where. Resolution asks the login
/// shell, so it runs off the main thread and is cached for the session; `refresh` re-asks.
@MainActor
enum AgentAvailability {
    private static var installed: [String: Bool] = [:]
    private static var refreshing = false
    /// Everyone who asked while a lookup ran: each hears when it finishes (the welcome's
    /// Agents page, left and come back to mid-lookup, waited forever).
    private static var waiting: [@MainActor () -> Void] = []

    /// nil until looked up.
    static func isInstalled(_ agent: ACPAgent) -> Bool? { installed[agent.id] }

    /// The agent's executable: a hidden per-agent override (`SideACPAgentPath.<id>`, for an
    /// agent the shell doesn't find — and for testing against a mock), else the login-shell PATH.
    nonisolated static func executable(for agent: ACPAgent) -> URL? {
        if let override = ACPAgent.defaults.string(forKey: "SideACPAgentPath.\(agent.id)") {
            return URL(fileURLWithPath: override)
        }
        return LanguageServerRegistry.resolveExecutable(named: agent.binary)
    }

    static func refresh(then completion: @escaping @MainActor () -> Void) {
        waiting.append(completion)
        guard !refreshing else { return }
        refreshing = true
        let agents = ACPAgent.known
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, executable(for: $0) != nil) })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    installed = found
                    refreshing = false
                    let done = waiting
                    waiting = []
                    done.forEach { $0() }
                }
            }
        }
    }
}

/// Each npm-installed agent's version, and the latest on npm: looked up once a launch, when
/// Settings › Agents opens. An old adapter hides new models (AdapterVersion).
enum AdapterUpdates {
    struct Status: Equatable {
        let package: String
        let installed: String
        let latest: String?
        var isOutdated: Bool { latest.map { AdapterVersion.isOlder(installed, than: $0) } ?? false }
    }

    @MainActor static var statuses: [String: Status] = [:]
    @MainActor static var checked = false

    /// The registry's latest version of a package; tests set their own.
    nonisolated(unsafe) static var latestVersion: @Sendable (String) -> String? = { package in
        guard let url = AdapterVersion.registryURL(package: package) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        nonisolated(unsafe) var found: String?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            found = data.flatMap(AdapterVersion.latest(fromRegistry:))
            done.signal()
        }.resume()
        done.wait()
        return found
    }

    @MainActor static func refresh(then completion: @escaping @MainActor () -> Void) {
        guard !checked else { return }
        checked = true
        let agents = ACPAgent.builtIn.compactMap { agent in AdapterVersion.package(forAgent: agent.id).map { (agent, $0) } }
        DispatchQueue.global(qos: .utility).async {
            var found: [String: Status] = [:]
            for (agent, package) in agents {
                guard let executable = AgentAvailability.executable(for: agent),
                      let installed = AdapterVersion.installed(package: package, executable: executable) else { continue }
                found[agent.id] = Status(package: package, installed: installed, latest: latestVersion(package))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    statuses = found
                    completion()
                }
            }
        }
    }
}

/// The agent new tracks run on (SIDE_RFC_HERON_RETIREMENT.md, step 1): the one chosen in
/// Settings › Agents, else the first installed of Claude Code, Codex, … in that order. Until one
/// is installed, Heron, while it's still here. Tests never detect one: a test gets an agent
/// only by choosing it, so no test starts the owner's real Claude Code.
@MainActor
enum DefaultAgent {
    static let key = "agents.default"
    static var defaults: UserDefaults { ACPAgent.defaults }
    static var detects: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] == nil && environment["XCTestBundlePath"] == nil && !AppDelegate.isUITesting
    }()

    /// The id chosen in Settings, nil for "the first installed".
    static var chosenId: String? {
        get { defaults.string(forKey: key) }
        set {
            if let newValue { defaults.set(newValue, forKey: key) } else { defaults.removeObject(forKey: key) }
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
    static let changed = Notification.Name("SideDefaultAgentChanged")

    /// nil: Heron.
    static var agent: ACPAgent? {
        if let id = chosenId, let chosen = ACPAgent.agent(id: id), AgentAvailability.isInstalled(chosen) != false { return chosen }
        guard detects else { return nil }
        return ACPAgent.known.first { AgentAvailability.isInstalled($0) == true }
    }

    /// What a new track stores: the agent's id, or Heron's.
    static var harnessIdForNewTrack: String { agent?.id ?? Track.heronId }
}

/// An agent's mark in the picker: its maker's logo (`ProgramMarks`, the one its Terminal tab
/// shows; NOTICE: their owners' trademarks) on a light tile, else its initial on a tile in a
/// series colour (a custom agent).
@MainActor
enum AgentLogo {
    /// Who makes an agent, said under its name when its account isn't known.
    static func maker(of agentId: String) -> String? {
        ["claude-code": "Anthropic", "codex": "OpenAI", "gemini": "Google", "antigravity": "Google"][agentId]
    }

    /// The bare mark, `size` points square, for a model's row; nil for an agent without one.
    static func glyph(for agentId: String?, size: CGFloat) -> NSImage? {
        guard let mark = ProgramMarks.mark(forAgent: agentId) else { return nil }
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(mark, in: rect)
            return true
        }
    }

    /// A tile `size` points square.
    static func tile(for agentId: String?, name: String, size: CGFloat) -> NSImage {
        let mark = ProgramMarks.mark(forAgent: agentId)
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let radius = size * 0.24
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            if let mark {
                // A light tile under the mark, so a dark one still reads in dark mode.
                DS.Color.raised.setFill()
                path.fill()
                DS.Color.hairlineStrong.setStroke()
                path.lineWidth = 1
                path.stroke()
                draw(mark, in: rect.insetBy(dx: size * 0.2, dy: size * 0.2))
            } else {
                // No mark: the name's initial on a series colour.
                let colors = DS.Color.series
                let color = colors[abs(name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % colors.count]
                color.setFill()
                path.fill()
                let initial = String(name.prefix(1)).uppercased() as NSString
                // The caption's face, at half the tile: an initial scales with its tile.
                let face = DS.Text.caption(.semibold)
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont(descriptor: face.fontDescriptor, size: size * 0.5) ?? face, .foregroundColor: NSColor.white]
                let textSize = initial.size(withAttributes: attributes)
                initial.draw(at: NSPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2), withAttributes: attributes)
            }
            return true
        }
    }

    /// A template mark (OpenAI's, OpenCode's) in the label colour, a coloured one as it is.
    private static func draw(_ mark: NSImage, in rect: NSRect) {
        guard mark.isTemplate else { return mark.draw(in: rect) }
        NSImage(size: rect.size, flipped: false) { inner in
            mark.draw(in: inner)
            NSColor.labelColor.set()
            inner.fill(using: .sourceAtop)
            return true
        }.draw(in: rect)
    }
}

/// The session pill's popover, and what /status opens (`docs/SIDE_DESIGN.md`, agent picker): the
/// agent as a header (its mark, name and account, Change to pick another), its models as a list
/// of tiles to choose from, its other settings (mode, effort…) as compact controls, and the
/// session's facts at the foot. Side's Heron-only controls don't apply and aren't shown.
final class AgentSessionSettingsViewController: NSViewController {
    weak var harness: (any Harness)?
    var harnessId: String?
    /// The track has Heron conversations, so "Heron (retired)" is offered to read them.
    var offersHeron = false
    /// The agent id picked, "" for Heron.
    var onAgentChosen: ((String) -> Void)?
    /// The folder the agent works in, shown last.
    var folder: String?

    static let width: CGFloat = 360
    private let stack = NSStackView()
    private lazy var inner = Self.width - 2 * DS.Spacing.xxl

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.s
        let inset = DS.Spacing.xxl
        stack.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        refresh()
        AgentAvailability.refresh { [weak self] in self?.refresh() }
    }

    private func add(_ view: NSView, after spacing: CGFloat = DS.Spacing.s, full: Bool = true) {
        stack.addArrangedSubview(view)
        if full { view.widthAnchor.constraint(equalToConstant: inner).isActive = true }
        stack.setCustomSpacing(spacing, after: view)
    }

    private func label(_ text: String, font: NSFont, color: NSColor, wraps: Bool = false) -> NSTextField {
        let label = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        if wraps { label.preferredMaxLayoutWidth = inner } else { label.lineBreakMode = .byTruncatingTail }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// Rebuilt from the harness each time something changes — options arrive when the session
    /// opens, and setting one (a model) can change another (its effort levels).
    func refresh() {
        guard isViewLoaded else { return }
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        let agent = ACPAgent.agent(id: harnessId)
        let name = agent?.displayName ?? (harnessId == nil || harnessId == "" ? "Heron" : "Agent")

        // The agent: its mark, name and account; Change for another.
        let mark = NSImageView(image: AgentLogo.tile(for: agent?.id, name: name, size: 32))
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.widthAnchor.constraint(equalToConstant: 32).isActive = true
        mark.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let title = label(name, font: DS.Text.heading(), color: .labelColor)
        // Who it signs in as when it's said, else who makes it.
        let subtitle = label(harness?.accountLabel ?? (agent.map { AgentAvailability.isInstalled($0) == false ? "Not installed" : AgentLogo.maker(of: $0.id) ?? "Agent" } ?? "Retired, to read"), font: DS.Text.caption(), color: .secondaryLabelColor)
        let names = NSStackView(views: [title, subtitle])
        names.orientation = .vertical
        names.alignment = .leading
        names.spacing = DS.Spacing.xxs
        let change = TextActionButton(title: "Change")
        change.onPress = { [weak self, weak change] in if let change { self?.showAgents(from: change) } }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [mark, names, spacer, change])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = DS.Spacing.l
        add(header, after: DS.Spacing.xl)

        let options = harness?.agentOptions ?? []
        if harness != nil, harness?.harnessName == nil {
            add(label("Heron is retired. Its conversations on this track are kept to read; Change to carry on with an agent.", font: DS.Text.caption(), color: .secondaryLabelColor, wraps: true), after: DS.Spacing.xl)
        } else if options.isEmpty {
            add(label("Opening a session\u{2026} The agent's models and modes appear here once it answers.", font: DS.Text.caption(), color: .tertiaryLabelColor, wraps: true), after: DS.Spacing.xl)
        }

        // Models: a tile each, the current one chosen.
        for (index, option) in options.enumerated() where option.category == .model {
            add(label(option.name, font: DS.Text.caption(.semibold), color: .secondaryLabelColor), after: DS.Spacing.xs)
            let tiles = option.choices.map { choice -> ModelTile in
                let tile = ModelTile(mark: AgentLogo.glyph(for: agent?.id, size: 16) ?? AgentLogo.tile(for: agent?.id, name: name, size: 16), name: choice.name, detail: choice.detail, chosen: choice.value == option.current)
                tile.onPress = { [weak self] in self?.choose(optionAt: index, value: choice.value) }
                return tile
            }
            add(Self.modelList(tiles, width: inner), after: DS.Spacing.xl)
            // A long list opens at the chosen model, once it's laid out.
            if let chosen = zip(option.choices, tiles).first(where: { $0.0.value == option.current })?.1 {
                DispatchQueue.main.async { chosen.scrollToVisible(chosen.bounds) }
            }
        }

        // The other settings: a segmented row when the choices are few and short, else a menu.
        for (index, option) in options.enumerated() where option.category != .model {
            let name = label(option.name, font: DS.Text.body(), color: .labelColor)
            name.setContentCompressionResistancePriority(.required, for: .horizontal)
            let control: NSView
            let short = option.choices.count <= 4 && option.choices.allSatisfy { $0.name.count <= 10 }
            if short {
                // Side's sliding control (the owner, 2026-12-07): the choice slides, and the thumb
                // can be dragged to another. Its capsule thumb on a track, not a glass one: glass
                // inside a popover turned the popover dark.
                let segments = SlidingSegmentedControl(titles: option.choices.map(\.name), style: .capsule, height: 28)
                segments.draggable = true
                segments.showsTrack = true
                // One width for every such row, so their segments line up down the popover.
                segments.widthAnchor.constraint(equalToConstant: 200).isActive = true
                segments.select(option.choices.firstIndex { $0.value == option.current } ?? 0, animated: false)
                segments.setAccessibilityLabel(option.name)
                let values = option.choices.map(\.value)
                segments.onChange = { [weak self] picked in if values.indices.contains(picked) { self?.choose(optionAt: index, value: values[picked]) } }
                control = segments
            } else {
                let popup = NSPopUpButton()
                for choice in option.choices {
                    popup.addItem(withTitle: choice.name)
                    popup.lastItem?.representedObject = choice.value
                    popup.lastItem?.toolTip = choice.detail
                }
                popup.selectItem(at: option.choices.firstIndex { $0.value == option.current } ?? -1)
                popup.tag = index
                popup.target = self
                popup.action = #selector(optionChanged(_:))
                popup.isBordered = false
                popup.font = DS.Text.body()
                popup.contentTintColor = .secondaryLabelColor
                popup.setAccessibilityLabel(option.name)
                control = popup
            }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let row = NSStackView(views: [name, spacer, control])
            row.orientation = .horizontal
            row.alignment = .centerY
            var notes: [String] = []
            if option.category == .mode, let detail = option.currentChoice?.detail { notes.append(detail) }
            // RFC D1: the product says plainly when an agent's edits aren't pre-approved.
            if option.actsWithoutAsking { notes.append("Edits land directly. Each turn is checkpointed, so you can review and undo it in Changes.") }
            add(row, after: notes.isEmpty ? DS.Spacing.l : DS.Spacing.xs)
            for (n, note) in notes.enumerated() { add(label(note, font: DS.Text.caption(), color: .tertiaryLabelColor, wraps: true), after: n == notes.count - 1 ? DS.Spacing.l : DS.Spacing.xxs) }
        }

        // The session's facts, at the foot.
        var facts: [(String, NSView)] = []
        if let harness {
            let usage = harness.contextUsage()
            if usage.windowTokens > 0 {
                let percent = usage.fraction * 100
                let color: NSColor = percent >= 90 ? DS.Color.statusFailed : percent >= 70 ? DS.Color.statusNeedsYou : DS.Color.accent
                let bar = SegmentedBar(segments: [(percent, color)])
                bar.widthAnchor.constraint(equalToConstant: 56).isActive = true
                let value = label("\(UsageFormatting.tokens(usage.usedTokens)) of \(UsageFormatting.tokens(usage.windowTokens))", font: DS.Text.caption(), color: .secondaryLabelColor)
                let line = NSStackView(views: [bar, value])
                line.orientation = .horizontal
                line.alignment = .centerY
                line.spacing = DS.Spacing.s
                facts.append(("Context", line))
            }
            // The agent's session (`claude --resume` takes it), to copy.
            if let id = (harness as? ACPHarness)?.agentSessionId {
                let value = label(id, font: .monospacedSystemFont(ofSize: DS.Text.caption().pointSize, weight: .regular), color: .secondaryLabelColor)
                value.lineBreakMode = .byTruncatingMiddle
                let copy = NSButton(image: NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy the session id") ?? NSImage(), target: self, action: #selector(copySession(_:)))
                copy.isBordered = false
                copy.contentTintColor = .tertiaryLabelColor
                copy.toolTip = "Copy the session id"
                copy.identifier = NSUserInterfaceItemIdentifier(id)
                let line = NSStackView(views: [value, copy])
                line.orientation = .horizontal
                line.alignment = .centerY
                line.spacing = DS.Spacing.xs
                facts.append(("Session", line))
            }
            // Claude Code's Remote Control, said as the session opened (not as a reply).
            if (harness as? ACPHarness)?.remoteControl == true {
                let on = label("On", font: DS.Text.caption(), color: .secondaryLabelColor)
                on.toolTip = "Continue this session from claude.ai/code or the Claude app."
                facts.append(("Remote Control", on))
            }
            // What the agent left serving (a dev server it ran in the background), as the strip
            // above the composer shows it.
            if let pid = (harness as? ACPHarness)?.agentProcessID {
                for server in RunningServers.shared.agentServers.filter({ $0.agentPID == pid }) {
                    let value = label("\(server.program) \u{00B7} \(server.address)", font: DS.Text.caption(), color: .secondaryLabelColor)
                    value.lineBreakMode = .byTruncatingMiddle
                    value.toolTip = server.command
                    facts.append(("Running", value))
                }
            }
        }
        if let folder {
            let value = label((folder as NSString).abbreviatingWithTildeInPath, font: DS.Text.caption(), color: .secondaryLabelColor)
            value.lineBreakMode = .byTruncatingHead
            value.toolTip = folder
            facts.append(("Folder", value))
        }
        guard !facts.isEmpty else { return }
        let rule = NSView()
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.bindLayerBackground(DS.Color.hairline)
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        add(rule, after: DS.Spacing.l)
        let grid = NSGridView(views: facts.map { fact -> [NSView] in
            let name = label(fact.0, font: DS.Text.caption(), color: .tertiaryLabelColor)
            // The name whole; the value gives way (a folder cut at its start).
            name.setContentCompressionResistancePriority(.required, for: .horizontal)
            return [name, fact.1]
        })
        grid.rowSpacing = DS.Spacing.s
        grid.columnSpacing = DS.Spacing.l
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .leading
        add(grid)
    }

    /// The tallest the model list grows: about seven models. OpenCode offers every model of every
    /// provider it knows, and an uncapped list grew the popover past the top of the screen, the
    /// header's Change out of reach (the owner, 2026-12-07). A longer list scrolls.
    static let modelListMaxHeight: CGFloat = 300

    /// The model tiles in a column `width` wide, scrolling past `modelListMaxHeight`. Their tint
    /// reaches past the column so their marks line up with the text.
    static func modelList(_ tiles: [NSView], width: CGFloat) -> NSView {
        let stack = NSStackView(views: tiles)
        stack.orientation = .vertical
        stack.spacing = DS.Spacing.xxs
        stack.translatesAutoresizingMaskIntoConstraints = false
        for tile in tiles { tile.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.documentView = stack
        let clip = scroll.contentView
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(scroll)
        // Its own height up to the cap (the cap wins).
        let natural = scroll.heightAnchor.constraint(equalTo: stack.heightAnchor)
        natural.priority = .defaultHigh
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: width),
            scroll.topAnchor.constraint(equalTo: holder.topAnchor), scroll.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: -DS.Spacing.l),
            scroll.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: DS.Spacing.l),
            stack.topAnchor.constraint(equalTo: clip.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: modelListMaxHeight),
            natural,
        ])
        return holder
    }

    /// Change: every agent, its mark beside its name.
    private func showAgents(from anchor: NSView) {
        let menu = NSMenu()
        for agent in ACPAgent.known {
            let installed = AgentAvailability.isInstalled(agent)
            let item = NSMenuItem(title: installed == false ? "\(agent.displayName), not installed" : agent.displayName, action: #selector(agentPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = agent.id
            item.image = AgentLogo.tile(for: agent.id, name: agent.displayName, size: 18)
            item.state = agent.id == harnessId ? .on : .off
            if installed == false { item.toolTip = "Install with: \(agent.installHint)" }
            menu.addItem(item)
        }
        if offersHeron || ACPAgent.agent(id: harnessId) == nil {
            menu.addItem(.separator())
            let item = NSMenuItem(title: "Heron (retired), to read", action: #selector(agentPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ""
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.maxY + DS.Spacing.xs), in: anchor)
    }

    @objc private func agentPicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        onAgentChosen?(id)
    }

    private func choose(optionAt index: Int, value: String) {
        guard let harness, harness.agentOptions.indices.contains(index) else { return }
        harness.setAgentOption(id: harness.agentOptions[index].id, value: value)
    }

    @objc private func optionChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String else { return }
        choose(optionAt: sender.tag, value: value)
    }

    @objc private func copySession(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType: .string)
    }
}

/// A model to choose: its maker's mark, its name with a line of description, a check when it's
/// the one in use. No tone at rest, a tint under the pointer, the accent's wash when chosen
/// (the choice list's rules).
final class ModelTile: NSView {
    var onPress: (() -> Void)?
    private let chosen: Bool
    private var hovering = false { didSet { refresh() } }

    init(mark: NSImage, name: String, detail: String?, chosen: Bool) {
        self.chosen = chosen
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.control
        let markView = NSImageView(image: mark)
        markView.translatesAutoresizingMaskIntoConstraints = false
        markView.widthAnchor.constraint(equalToConstant: 16).isActive = true
        markView.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let title = NSTextField(labelWithString: name)
        title.font = DS.Text.body(.medium)
        title.textColor = .labelColor
        var lines: [NSView] = [title]
        if let detail, !detail.isEmpty {
            let more = NSTextField(labelWithString: detail)
            more.font = DS.Text.caption()
            more.textColor = .secondaryLabelColor
            more.lineBreakMode = .byTruncatingTail
            more.toolTip = detail
            more.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            lines.append(more)
        }
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)) ?? NSImage())
        check.contentTintColor = DS.Color.accent
        check.isHidden = !chosen
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [markView, text, spacer, check])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DS.Spacing.l
        row.edgeInsets = NSEdgeInsets(top: DS.Spacing.s, left: DS.Spacing.l, bottom: DS.Spacing.s, right: DS.Spacing.l)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: DS.Menu.choiceTileHeight),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(detail.map { "\(name), \($0)" } ?? name)
        setAccessibilityValue(chosen)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        if chosen { bindLayerBackground(DS.Color.accentWash) } else if hovering { bindLayerBackground(DS.Color.scrimMedium) } else { unbindLayerBackground() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)), !chosen else { return }
        onPress?()
    }
    override func resetCursorRects() { if !chosen { addCursorRect(bounds, cursor: .pointingHand) } }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
}
