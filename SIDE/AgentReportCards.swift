import AppKit

/// Claude Code's `/context` and `/usage` replies, read from the Markdown it sends (through
/// claude-agent-acp: `/usage` is the adapter's own `formatUsageResponse`, `/context` Claude Code's
/// local command output), so the transcript can draw them as cards rather than as 400 lines of
/// tables. A reply that doesn't read as one stays a message.
enum AgentReport: Equatable {
    case context(ContextReport)
    case usage(UsageReport)

    static func parse(_ text: String) -> AgentReport? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("## Context Usage") { return ContextReport(trimmed).map(AgentReport.context) }
        if trimmed.hasPrefix("## Usage") { return UsageReport(trimmed).map(AgentReport.usage) }
        return nil
    }

    // MARK: Reading Markdown

    /// The report's `###` sections, in order: each heading and its lines.
    static func sections(_ text: String) -> [(title: String, lines: [String])] {
        var result: [(String, [String])] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("### ") {
                result.append((unescape(String(line.dropFirst(4))).trimmingCharacters(in: .whitespaces), []))
            } else if !result.isEmpty {
                result[result.count - 1].1.append(line)
            }
        }
        return result
    }

    /// A Markdown table's body rows, as cells (its header and the `|--|` line left out).
    static func tableRows(_ lines: [String]) -> [[String]] {
        let rows = lines.filter { $0.hasPrefix("|") }
        guard rows.count >= 2 else { return [] }
        return rows.dropFirst(2).map { row in
            row.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
                .map { unescape(String($0)).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Markdown's backslash escapes taken out (the adapter escapes titles).
    static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\([\\`*_{}\[\]()#+\-.!|>~<])"#, with: "$1", options: .regularExpression)
    }

    /// "46.8k" → 46 800, "1m" → 1 000 000, "703" → 703.
    static func tokens(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard let last = value.last else { return nil }
        let scale: Double = last == "k" ? 1_000 : last == "m" ? 1_000_000 : last == "b" ? 1_000_000_000 : 1
        let number = scale == 1 ? value : String(value.dropLast())
        return Double(number).map { $0 * scale }
    }
}

/// `/context`: how full the model's context window is, by category, and what's in it.
struct ContextReport: Equatable {
    struct Category: Equatable {
        let name: String
        let tokens: String
        let count: Double
        /// Of the context window.
        let percent: Double
        /// Loaded only when used ("MCP tools (deferred)"): not in the window now.
        var isDeferred: Bool { name.localizedCaseInsensitiveContains("(deferred)") }
        var isFreeSpace: Bool { name.caseInsensitiveCompare("Free space") == .orderedSame }
        /// Kept free for compacting: in the window, but not used.
        var isReserve: Bool { name.localizedCaseInsensitiveContains("buffer") }
    }

    struct Item: Equatable {
        let name: String
        let detail: String?
        let tokens: String
        let count: Double
    }

    let model: String?
    let used: String
    let window: String
    let percent: Int?
    let categories: [Category]
    /// MCP tools, custom agents, skills…: each a list of what's loaded, as the report gives it.
    let lists: [(title: String, items: [Item])]

    init?(_ text: String) {
        func field(_ name: String) -> String? {
            text.components(separatedBy: "\n").first { $0.hasPrefix("**\(name):**") }
                .map { String($0.dropFirst(name.count + 5)).trimmingCharacters(in: .whitespaces) }
        }
        model = field("Model")
        // "46.8k / 1m (5%)"
        guard let tokens = field("Tokens") else { return nil }
        let parts = tokens.components(separatedBy: " / ")
        guard parts.count == 2 else { return nil }
        used = parts[0]
        let rest = parts[1].components(separatedBy: " (")
        window = rest[0]
        percent = rest.count > 1 ? Int(rest[1].filter(\.isNumber)) : nil
        var categories: [Category] = []
        var lists: [(String, [Item])] = []
        // `/context` can come twice in one message (an older Side joined the adapter's two
        // copies): a section already read isn't read again.
        var seen = Set<String>()
        for section in AgentReport.sections(text) where seen.insert(section.title).inserted {
            let rows = AgentReport.tableRows(section.lines)
            if section.title.localizedCaseInsensitiveContains("by category") {
                categories = rows.compactMap { cells in
                    guard cells.count >= 3, let count = AgentReport.tokens(cells[1]) else { return nil }
                    return Category(name: cells[0], tokens: cells[1], count: count, percent: Double(cells[2].replacingOccurrences(of: "%", with: "")) ?? 0)
                }
            } else if !rows.isEmpty {
                // The last cell is the tokens; a middle one (an MCP tool's server) the detail.
                let items = rows.compactMap { cells -> Item? in
                    guard cells.count >= 2, let last = cells.last, let count = AgentReport.tokens(last) else { return nil }
                    return Item(name: cells[0], detail: cells.count > 2 ? cells[1] : nil, tokens: last, count: count)
                }
                if !items.isEmpty { lists.append((section.title, items)) }
            }
        }
        guard !categories.isEmpty else { return nil }
        self.categories = categories
        self.lists = lists
    }

    /// What's taking room in the window now, largest first.
    var loaded: [Category] { categories.filter { !$0.isDeferred && !$0.isFreeSpace && !$0.isReserve && $0.count > 0 }.sorted { $0.count > $1.count } }
    var reserve: Category? { categories.first(where: \.isReserve) }
    var deferred: [Category] { categories.filter(\.isDeferred) }

    static func == (lhs: ContextReport, rhs: ContextReport) -> Bool {
        lhs.model == rhs.model && lhs.used == rhs.used && lhs.window == rhs.window && lhs.categories == rhs.categories
            && lhs.lists.map(\.title) == rhs.lists.map(\.title) && lhs.lists.map(\.items) == rhs.lists.map(\.items)
    }
}

/// `/usage`: the plan's limits, this session's cost and time, and what's using the limits.
struct UsageReport: Equatable {
    struct Limit: Equatable {
        let name: String
        let percent: Int
        let resets: String?
    }

    struct Period: Equatable {
        let title: String
        let summary: String
        let items: [(percent: Int, text: String)]
        static func == (lhs: Period, rhs: Period) -> Bool {
            lhs.title == rhs.title && lhs.summary == rhs.summary && lhs.items.map(\.percent) == rhs.items.map(\.percent) && lhs.items.map(\.text) == rhs.items.map(\.text)
        }
    }

    let plan: String?
    let limits: [Limit]
    /// "$0.00", "0s", "12m 38s".
    let session: (cost: String, api: String, active: String)?
    let tokens: [(name: String, value: String)]
    let periods: [Period]

    init?(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        // "> Claude team subscription usage"
        plan = lines.first { $0.hasPrefix("> Claude ") && $0.hasSuffix(" subscription usage") }.map {
            let name = String($0.dropFirst(9).dropLast(19))
            return "Claude " + name.prefix(1).uppercased() + name.dropFirst()
        }
        var limits: [Limit] = []
        var session: (String, String, String)?
        var tokens: [(String, String)] = []
        var periods: [Period] = []
        for section in AgentReport.sections(text) {
            switch section.title {
            case "Limits":
                // "**5-hour limit** — **13%** · Resets Dec 7, 3:19 AM EST"
                for line in section.lines where line.hasPrefix("**") {
                    let parts = line.components(separatedBy: " — ")
                    guard parts.count == 2 else { continue }
                    let name = AgentReport.unescape(parts[0].replacingOccurrences(of: "**", with: ""))
                    let tail = parts[1].components(separatedBy: " · Resets ")
                    guard let percent = Int(tail[0].replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "%", with: "")) else { continue }
                    limits.append(Limit(name: name, percent: percent, resets: tail.count > 1 ? AgentReport.unescape(tail[1]) : nil))
                }
            case "This session":
                let tables = section.lines.split(whereSeparator: { !$0.hasPrefix("|") }).map(Array.init)
                if let first = tables.first.map(AgentReport.tableRows)?.first, first.count >= 3 { session = (first[0], first[1], first[2]) }
                if tables.count > 1 { tokens = AgentReport.tableRows(tables[1]).compactMap { $0.count >= 2 ? ($0[0], $0[1]) : nil } }
            default:
                // "What's using your limits?": a period a bold line, its tips a list.
                var current: (title: String, summary: String, items: [(Int, String)])?
                for line in section.lines {
                    if line.hasPrefix("**") {
                        if let current { periods.append(Period(title: current.title, summary: current.summary, items: current.items)) }
                        let parts = line.components(separatedBy: "** · ")
                        current = (parts[0].replacingOccurrences(of: "**", with: ""), parts.count > 1 ? parts[1] : "", [])
                    } else if line.hasPrefix("- **"), current != nil {
                        let body = line.dropFirst(4)
                        let parts = body.components(separatedBy: "%** ")
                        if parts.count == 2, let percent = Int(parts[0]) { current?.items.append((percent, AgentReport.unescape(parts[1]))) }
                    }
                }
                if let current { periods.append(Period(title: current.title, summary: current.summary, items: current.items)) }
            }
        }
        guard !limits.isEmpty || session != nil else { return nil }
        self.limits = limits
        self.session = session
        self.tokens = tokens
        self.periods = periods
    }

    static func == (lhs: UsageReport, rhs: UsageReport) -> Bool {
        lhs.plan == rhs.plan && lhs.limits == rhs.limits && lhs.session?.cost == rhs.session?.cost && lhs.session?.api == rhs.session?.api
            && lhs.session?.active == rhs.session?.active && lhs.tokens.map(\.name) == rhs.tokens.map(\.name)
            && lhs.tokens.map(\.value) == rhs.tokens.map(\.value) && lhs.periods == rhs.periods
    }
}

// MARK: - Cards

/// A report as a card in the transcript (`docs/SIDE_DESIGN.md`, report card): a heading with
/// its source trailing, the one number that matters, a bar, a short legend, and the long lists
/// folded under "Show details".
class AgentReportCard: NSView, NarrowerThanColumn {
    static let maxWidth: CGFloat = 560
    let body = NSStackView()
    private var details: NSStackView?
    private let toggle = TextActionButton(title: "Show details")

    init(title: String, source: String?) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.surface
        bindLayerBackground(DS.Color.raised)
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = DS.Spacing.m
        let inset = DS.Spacing.xxl
        body.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: topAnchor), body.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxWidth),
        ])
        // Its width when the column has room, below the column's own fill (`NarrowerThanColumn`).
        let fill = widthAnchor.constraint(equalToConstant: Self.maxWidth)
        fill.priority = NSLayoutConstraint.Priority(480)
        fill.isActive = true

        let heading = Self.label(title, font: DS.Text.heading(), color: .labelColor)
        let trailing = Self.label(source ?? "", font: DS.Text.caption(), color: .secondaryLabelColor)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [heading, spacer, trailing])
        header.orientation = .horizontal
        header.alignment = .firstBaseline
        add(header, spacingAfter: DS.Spacing.s)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A row of the card, full width.
    func add(_ view: NSView, spacingAfter: CGFloat? = nil, to stack: NSStackView? = nil) {
        let stack = stack ?? body
        stack.addArrangedSubview(view)
        let inset = stack === body ? 2 * DS.Spacing.xxl : 0
        view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset).isActive = true
        if let spacingAfter { stack.setCustomSpacing(spacingAfter, after: view) }
    }

    /// The long lists, folded: "Show details", the card's last row, opens them above itself.
    func addDetails(_ build: (NSStackView) -> Void) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.l
        build(stack)
        guard !stack.arrangedSubviews.isEmpty else { return }
        // Every list the card's width, so its values line up at the trailing edge.
        for list in stack.arrangedSubviews { list.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        stack.isHidden = true
        details = stack
        toggle.onPress = { [weak self] in self?.toggleDetails() }
        // The text action's padding reaches past the column, so its word lines up with the card's
        // (a stack view's negative inset is ignored: a constraint does it).
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(toggle)
        NSLayoutConstraint.activate([
            toggle.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: -TextActionButton.padding),
            toggle.topAnchor.constraint(equalTo: row.topAnchor), toggle.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        ])
        // The lists open above the button, which stays the card's last row: "Hide details" ends up
        // under what was just read, not a long way back up (the owner, 2026-12-07).
        if let last = body.arrangedSubviews.last { body.setCustomSpacing(DS.Spacing.l, after: last) }
        add(stack, spacingAfter: DS.Spacing.l)
        add(row)
    }

    /// Opens or closes the details as a "Worked for…" group does: shown or hidden and laid out
    /// inside one snappy group, so the card grows and the transcript moves with it rather than
    /// jumping a frame (the owner saw a jitter, 2026-12-07), and the lists fade in as they come.
    func toggleDetails() {
        guard let details else { return }
        let opening = details.isHidden
        toggle.setTitle(opening ? "Hide details" : "Show details")
        if opening { details.alphaValue = 0 }
        DS.Motion.animate(DS.Motion.snappy, { [weak self] in
            details.isHidden = !opening
            (self?.enclosingScrollView?.documentView ?? self)?.layoutSubtreeIfNeeded()
        })
        if opening { DS.Motion.fade(duration: DS.Motion.presentDuration) { details.animator().alphaValue = 1 } }
    }

    var detailsShownForTesting: Bool { details.map { !$0.isHidden } ?? false }

    static func label(_ text: String, font: NSFont, color: NSColor, wraps: Bool = false) -> NSTextField {
        let label = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// A list's caption, then its rows: a name with an optional detail, its value trailing.
    static func list(_ title: String, rows: [(name: String, detail: String?, value: String)], more: Int = 0) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Spacing.xs
        let caption = label(title, font: DS.Text.caption(.semibold), color: .secondaryLabelColor)
        stack.addArrangedSubview(caption)
        stack.setCustomSpacing(DS.Spacing.s, after: caption)
        for row in rows {
            let name = label(row.name, font: DS.Text.body(), color: .labelColor)
            var views: [NSView] = [name]
            if let detail = row.detail { views.append(label(detail, font: DS.Text.caption(), color: .tertiaryLabelColor)) }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let value = label(row.value, font: DS.Text.body().monospacedDigits, color: .secondaryLabelColor)
            value.setContentCompressionResistancePriority(.required, for: .horizontal)
            let line = NSStackView(views: views + [spacer, value])
            line.orientation = .horizontal
            line.alignment = .firstBaseline
            line.spacing = DS.Spacing.m
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        if more > 0 { stack.addArrangedSubview(label("and \(more) more", font: DS.Text.caption(), color: .tertiaryLabelColor)) }
        return stack
    }
}

/// `/context`: "46.8k of 1M tokens · 5%", one bar of what fills the window, a legend of the
/// largest, and the loaded tools, agents and skills under Details.
final class ContextReportCard: AgentReportCard {
    /// Categories shown in the bar and legend by name; the rest are one "Other".
    static let named = 5

    init(_ report: ContextReport) {
        super.init(title: "Context", source: report.model)
        let summary = NSMutableAttributedString(string: "\(report.used) of \(report.window.uppercased()) tokens", attributes: [.font: DS.Text.body(.semibold), .foregroundColor: NSColor.labelColor])
        if let percent = report.percent {
            summary.append(NSAttributedString(string: "  \(percent)% used", attributes: [.font: DS.Text.body(), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let summaryLabel = Self.label("", font: DS.Text.body(), color: .labelColor)
        summaryLabel.attributedStringValue = summary
        add(summaryLabel, spacingAfter: DS.Spacing.l)

        // The bar: each loaded category in its colour, the compacting reserve after them, the rest
        // free. Its parts are the report's own percentages of the window.
        let loaded = report.loaded
        var segments: [(percent: Double, color: NSColor)] = []
        for (index, category) in loaded.prefix(Self.named).enumerated() { segments.append((category.percent, DS.Color.series[index % DS.Color.series.count])) }
        let other = loaded.dropFirst(Self.named)
        if !other.isEmpty { segments.append((other.reduce(0) { $0 + $1.percent }, .tertiaryLabelColor)) }
        if let reserve = report.reserve { segments.append((reserve.percent, DS.Color.scrimMedium)) }
        let bar = SegmentedBar(segments: segments)
        add(bar, spacingAfter: DS.Spacing.l)

        // The legend, two columns: what each colour is, and its share.
        var entries: [(String, String, NSColor)] = loaded.prefix(Self.named).enumerated().map { index, category in
            (category.name, category.tokens, DS.Color.series[index % DS.Color.series.count])
        }
        if !other.isEmpty {
            entries.append(("Other", ContextReportCard.format(other.reduce(0) { $0 + $1.count }), .tertiaryLabelColor))
        }
        if let reserve = report.reserve { entries.append((reserve.name, reserve.tokens, DS.Color.scrimMedium)) }
        add(Self.legend(entries))

        addDetails { details in
            if !report.deferred.isEmpty {
                details.addArrangedSubview(Self.list("Loaded when used", rows: report.deferred.map { ($0.name.replacingOccurrences(of: " (deferred)", with: ""), nil, $0.tokens) }))
            }
            for list in report.lists {
                // MCP tools, a hundred of them: one row a server, its tools counted. Agents and
                // skills are named one by one, their source beside them.
                if list.title.localizedCaseInsensitiveContains("MCP") {
                    var servers: [String: (count: Int, tokens: Double)] = [:]
                    for item in list.items { let key = item.detail ?? ""; servers[key, default: (0, 0)].count += 1; servers[key, default: (0, 0)].tokens += item.count }
                    let rows = servers.sorted { $0.value.tokens > $1.value.tokens }.map { (name: $0.key, detail: Optional("\($0.value.count) tool\($0.value.count == 1 ? "" : "s")"), value: Self.format($0.value.tokens)) }
                    details.addArrangedSubview(Self.list(list.title, rows: Array(rows.prefix(8)), more: max(0, rows.count - 8)))
                } else {
                    let rows = list.items.sorted { $0.count > $1.count }.map { (name: $0.name, detail: $0.detail, value: $0.tokens) }
                    details.addArrangedSubview(Self.list(list.title, rows: Array(rows.prefix(8)), more: max(0, rows.count - 8)))
                }
            }
        }
        setAccessibilityLabel("Context: \(report.used) of \(report.window) tokens" + (report.percent.map { ", \($0)% used" } ?? ""))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 186400 → "186.4k", as the report writes them.
    static func format(_ count: Double) -> String {
        if count >= 1_000_000 { return String(format: "%.1fm", count / 1_000_000).replacingOccurrences(of: ".0m", with: "m") }
        if count >= 1_000 { return String(format: "%.1fk", count / 1_000).replacingOccurrences(of: ".0k", with: "k") }
        return String(Int(count))
    }

    private static func legend(_ entries: [(name: String, value: String, color: NSColor)]) -> NSView {
        let grid = NSGridView()
        grid.columnSpacing = DS.Spacing.section
        grid.rowSpacing = DS.Spacing.xs
        let half = (entries.count + 1) / 2
        for row in 0..<half {
            var cells: [NSView] = []
            for column in 0..<2 {
                let index = column * half + row
                cells.append(index < entries.count ? legendItem(entries[index]) : NSView())
            }
            grid.addRow(with: cells)
        }
        return grid
    }

    private static func legendItem(_ entry: (name: String, value: String, color: NSColor)) -> NSView {
        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = DS.Radius.capsule(height: DS.Menu.progressDot + 2)
        dot.bindLayerBackground(entry.color)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: DS.Menu.progressDot + 2),
            dot.heightAnchor.constraint(equalToConstant: DS.Menu.progressDot + 2),
        ])
        let name = label(entry.name, font: DS.Text.caption(), color: .secondaryLabelColor)
        let value = label(entry.value, font: DS.Text.caption().monospacedDigits, color: .tertiaryLabelColor)
        let row = NSStackView(views: [dot, name, value])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DS.Spacing.s
        return row
    }
}

/// `/usage`: each limit a bar with when it resets, this session on one line, and what's using the
/// limits under Details.
final class UsageReportCard: AgentReportCard {
    init(_ report: UsageReport) {
        super.init(title: "Usage", source: report.plan)
        for (index, limit) in report.limits.enumerated() {
            let name = Self.label(limit.name, font: DS.Text.body(), color: .labelColor)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let percent = Self.label("\(limit.percent)%", font: DS.Text.body(.medium).monospacedDigits, color: .labelColor)
            let row = NSStackView(views: [name, spacer, percent])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            add(row, spacingAfter: DS.Spacing.s)
            // Amber from 80%, red from 95%: a limit close to running out says so before it does.
            let color: NSColor = limit.percent >= 95 ? DS.Color.statusFailed : limit.percent >= 80 ? DS.Color.statusNeedsYou : DS.Color.accent
            add(SegmentedBar(segments: [(Double(limit.percent), color)]), spacingAfter: DS.Spacing.xs)
            let last = index == report.limits.count - 1
            if let resets = limit.resets {
                add(Self.label("Resets \(resets)", font: DS.Text.caption(), color: .tertiaryLabelColor), spacingAfter: last ? DS.Spacing.section : DS.Spacing.l)
            } else if let bar = body.arrangedSubviews.last {
                body.setCustomSpacing(last ? DS.Spacing.section : DS.Spacing.l, after: bar)
            }
        }
        if let session = report.session {
            add(Self.label("This session", font: DS.Text.caption(.semibold), color: .secondaryLabelColor), spacingAfter: DS.Spacing.xs)
            add(Self.label("\(session.cost)  ·  \(session.api) API  ·  \(session.active) active", font: DS.Text.body().monospacedDigits, color: .labelColor), spacingAfter: DS.Spacing.xs)
            if !report.tokens.isEmpty {
                add(Self.label(report.tokens.map { "\($0.name) \($0.value)" }.joined(separator: "  ·  "), font: DS.Text.caption().monospacedDigits, color: .tertiaryLabelColor, wraps: true))
            }
        }
        addDetails { details in
            for period in report.periods where !period.items.isEmpty {
                let title = period.summary.isEmpty ? period.title : "\(period.title) · \(period.summary)"
                details.addArrangedSubview(Self.list(title, rows: period.items.map { (name: $0.text, detail: nil, value: "\($0.percent)%") }))
            }
        }
        setAccessibilityLabel("Usage: " + report.limits.map { "\($0.name) \($0.percent)%" }.joined(separator: ", "))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// A capsule bar: parts laid end to end over a faint track, each a share (0–100) of the whole.
final class SegmentedBar: NSView {
    let segments: [(percent: Double, color: NSColor)]

    init(segments: [(percent: Double, color: NSColor)]) {
        self.segments = segments
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: DS.Menu.progressDot + 1).isActive = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let radius = DS.Radius.capsule(height: bounds.height)
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        DS.Color.scrimSoft.setFill()
        track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        var x: CGFloat = 0
        for segment in segments where segment.percent > 0 {
            // At least a pixel each, so a 0.1% category is still there to see.
            let width = max(1, bounds.width * CGFloat(min(segment.percent, 100)) / 100)
            segment.color.setFill()
            NSRect(x: x, y: 0, width: min(width, bounds.width - x), height: bounds.height).fill()
            x += width
            if x >= bounds.width { break }
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

private extension NSFont {
    /// Figures of one width, so a column of numbers lines up.
    var monospacedDigits: NSFont {
        let descriptor = fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                                                 NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}
