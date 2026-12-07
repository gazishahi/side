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

/// The "AGENT" row of the session popover: an outside agent, or Heron (retired), offered only
/// where it has conversations to read (SIDE_RFC_HERON_RETIREMENT.md, step 3).
@MainActor
enum AgentPicker {
    /// `representedObject` is the agent id, "" for Heron.
    static func makePopup(currentId: String?, offersHeron: Bool, target: AnyObject, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton()
        fill(popup, currentId: currentId, offersHeron: offersHeron)
        popup.target = target
        popup.action = action
        popup.setAccessibilityLabel("Agent")
        return popup
    }

    /// (Re)fills the list — again once detection has found which agents are installed.
    static func fill(_ popup: NSPopUpButton, currentId: String?, offersHeron: Bool) {
        popup.removeAllItems()
        popup.menu?.autoenablesItems = false
        for agent in ACPAgent.known {
            let installed = AgentAvailability.isInstalled(agent)
            let label = agent.isVerified ? agent.displayName : "\(agent.displayName) (experimental)"
            popup.addItem(withTitle: installed == false ? "\(label), not installed" : label)
            popup.lastItem?.representedObject = agent.id
            if installed == false { popup.lastItem?.toolTip = "Install with: \(agent.installHint)" }
        }
        let onHeron = ACPAgent.agent(id: currentId) == nil
        if offersHeron || onHeron {
            popup.menu?.addItem(.separator())
            popup.addItem(withTitle: "Heron (retired), to read")
            popup.lastItem?.representedObject = ""
        }
        let index = (0..<popup.numberOfItems).first {
            let id = popup.item(at: $0)?.representedObject as? String
            return onHeron ? id == "" : id == currentId
        }
        popup.selectItem(at: index ?? 0)
    }
}

/// The session pill's popover for a track on an outside agent: which agent, then the agent's own
/// settings as it reports them — model, effort, mode… — plus context and account (RFC D6).
/// Side's Heron-only controls (scope, effort, Side's model list) don't apply and aren't shown.
final class AgentSessionSettingsViewController: NSViewController {
    weak var harness: (any Harness)?
    var harnessId: String?
    /// The track has Heron conversations, so "Heron (retired)" is offered to read them.
    var offersHeron = false
    /// The agent id picked, "" for Heron.
    var onAgentChosen: ((String) -> Void)?

    private let stack = NSStackView()

    override func loadView() { view = NSView() }

    override func viewDidLoad() {
        super.viewDidLoad()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.s
        stack.edgeInsets = NSEdgeInsets(top: DS.Spacing.xxl, left: DS.Spacing.xxl, bottom: DS.Spacing.xxl, right: DS.Spacing.xxl)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(equalToConstant: 340),
        ])
        refresh()
        AgentAvailability.refresh { [weak self] in self?.refresh() }
    }

    /// Rebuilt from the harness each time something changes — options arrive when the session
    /// opens, and setting one (a model) can change another (its effort levels).
    func refresh() {
        guard isViewLoaded else { return }
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        let width: CGFloat = 312

        func caption(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text.uppercased())
            label.font = DS.Text.caption()
            label.textColor = .tertiaryLabelColor
            return label
        }
        func note(_ text: String, color: NSColor = .tertiaryLabelColor) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = DS.Text.caption()
            label.textColor = color
            label.preferredMaxLayoutWidth = width
            return label
        }

        let picker = AgentPicker.makePopup(currentId: harnessId, offersHeron: offersHeron, target: self, action: #selector(agentChanged(_:)))
        stack.addArrangedSubview(caption("Agent"))
        stack.addArrangedSubview(picker)
        picker.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.setCustomSpacing(DS.Spacing.xl, after: picker)

        let options = harness?.agentOptions ?? []
        if harness != nil, harness?.harnessName == nil {
            stack.addArrangedSubview(note("Heron is retired. Its conversations on this track are kept to read; pick an agent above to carry on.", color: .secondaryLabelColor))
        } else if options.isEmpty {
            stack.addArrangedSubview(note("Opening a session… The agent's model and mode appear here once it answers."))
        }
        for (index, option) in options.enumerated() {
            stack.addArrangedSubview(caption(option.name))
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
            popup.setAccessibilityLabel(option.name)
            popup.widthAnchor.constraint(equalToConstant: width).isActive = true
            stack.addArrangedSubview(popup)
            var last: NSView = popup
            if option.category == .mode, let detail = option.currentChoice?.detail {
                let line = note(detail)
                stack.addArrangedSubview(line)
                last = line
            }
            if option.actsWithoutAsking {
                // RFC D1: the product says plainly when an agent's edits aren't pre-approved.
                let line = note("Edits land directly. Each turn is checkpointed, so you can review and undo it in Changes.", color: .secondaryLabelColor)
                stack.addArrangedSubview(line)
                last = line
            }
            stack.setCustomSpacing(DS.Spacing.xl, after: last)
        }

        let separator = NSBox()
        separator.boxType = .separator
        stack.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalToConstant: width).isActive = true
        if let harness {
            let usage = harness.contextUsage()
            if usage.windowTokens > 0 {
                stack.addArrangedSubview(note("Context: \(UsageFormatting.tokens(usage.usedTokens)) of \(UsageFormatting.tokens(usage.windowTokens)) tokens (\(Int((usage.fraction * 100).rounded()))%)", color: .secondaryLabelColor))
            }
            if let account = harness.accountLabel {
                stack.addArrangedSubview(note("Account: \(account)", color: .secondaryLabelColor))
            }
            // The agent's session (`claude --resume` takes it), to copy: /status's last facts.
            if let session = (harness as? ACPHarness)?.agentSessionId {
                let copy = TextActionButton(title: "Copy")
                copy.onPress = { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session, forType: .string) }
                let line = NSStackView(views: [note("Session: \(session)", color: .secondaryLabelColor), copy])
                line.orientation = .horizontal
                line.alignment = .centerY
                line.spacing = DS.Spacing.xs
                stack.addArrangedSubview(line)
            }
        }
        if let folder {
            stack.addArrangedSubview(note("Folder: \((folder as NSString).abbreviatingWithTildeInPath)", color: .secondaryLabelColor))
        }
    }

    /// The folder the agent works in, shown last.
    var folder: String?

    @objc private func agentChanged(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String else { return }
        onAgentChosen?(id)
    }

    @objc private func optionChanged(_ sender: NSPopUpButton) {
        guard let harness, harness.agentOptions.indices.contains(sender.tag),
              let value = sender.selectedItem?.representedObject as? String else { return }
        harness.setAgentOption(id: harness.agentOptions[sender.tag].id, value: value)
    }
}
