import AppKit
import SideAgents

/// One row of a suggestion menu (`DS.Menu`): a command, a file.
struct SuggestionItem: Equatable {
    /// What choosing it gives the composer: a command's name, a file's path.
    let value: String
    let title: String
    var detail: String = ""
    var symbol: String
    /// Where it comes from ("Side", "Claude Code", "MCP", "Library"): its header.
    var group: String = ""
    /// A row that says something and can't be chosen ("Loading Claude Code's commands…").
    var isPlaceholder = false
    /// The keys that do the same outside the menu ("⇧⌘L"), shown at the row's end; empty for none.
    var shortcut: String = ""
}

/// Best first, the editor's completion ranking applied to names: an exact name, then a prefix,
/// then word starts (`mcp:github:pr`'s `g`), then a scattered match; rows that match only in
/// their description come after every name match. Nothing typed: the order given.
enum SuggestionRanking {
    static func ranked(_ items: [SuggestionItem], query: String) -> [SuggestionItem] {
        let items = items.filter { !$0.isPlaceholder }
        guard !query.isEmpty else { return items }
        let needle = Array(query.lowercased().utf16), exact = Array(query.utf16)
        var byName: [(index: Int, score: Int)] = []
        var byDetail: [Int] = []
        for (index, item) in items.enumerated() {
            // A command's name without its slash: "ne" is a prefix of /new.
            let name = item.title.hasPrefix("/") ? String(item.title.dropFirst()) : item.title
            if let score = nameScore(name, needle: needle, exact: exact) {
                byName.append((index, score))
            } else if item.detail.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                byDetail.append(index)
            }
        }
        byName.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        return byName.map { items[$0.index] } + byDetail.map { items[$0] }
    }

    /// The whole name's score, or a part's after `:` `-` `_` or a space, a little less: typing
    /// "compact" finds `mcp:compact` as a word, ahead of `recompact`'s letters in the middle.
    private static func nameScore(_ name: String, needle: [UInt16], exact: [UInt16]) -> Int? {
        let whole = Candidate(text: name)
        var best = CompletionRanker.score(whole, needle: needle, exact: exact).map { whole.lower == needle ? $0 + 100 : $0 }
        var rest = Substring(name)
        while let separator = rest.firstIndex(where: { ":-_ ".contains($0) }) {
            rest = rest[rest.index(after: separator)...]
            guard !rest.isEmpty, let score = CompletionRanker.score(Candidate(text: String(rest)), needle: needle, exact: exact) else { continue }
            best = max(best ?? .min, score - 5)
        }
        return best
    }
}

/// The `/` and `@` suggestion list: a floating, non-activating panel at the caret.
///
/// Hand-rolled rather than using `NSTextView.complete(_:)`, which was tried first and is wrong
/// here for two independent reasons:
///
/// 1. It *inserts text* when it resolves, and that insertion fires `textDidChange` — calling it
///    from there recursed until the stack died (`EXC_BAD_ACCESS: excessive recursion`).
/// 2. Even with the recursion fixed, a single candidate is committed *immediately*, so typing
///    `@src/gre` became `@src/greeter.ts/gre` — AppKit finished the word mid-keystroke and the
///    rest of what you typed landed after it. `complete(_:)` is built for an explicit trigger
///    (Escape/F5), not for as-you-type suggestions.
///
/// This panel only ever *shows* things. Text changes exclusively when the composer asks it for
/// the current selection, which is what keeps typing and completion from fighting.
@MainActor
final class MentionCompletionPopup: NSObject {
    /// Called when the user accepts a row.
    var onAccept: ((SuggestionItem) -> Void)?

    private enum Row {
        case header(String)
        case item(SuggestionItem)
    }

    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: DS.Menu.minWidth, height: 0),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true
    )
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private var rows: [Row] = []

    /// Closed from the moment it starts to fade out.
    var isVisible: Bool { panel.isVisible && !closing }
    private var closing = false
    var selectedItem: SuggestionItem? {
        let row = tableView.selectedRow
        guard rows.indices.contains(row), case .item(let item) = rows[row], !item.isPlaceholder else { return nil }
        return item
    }

    /// How a row's description is cut: a file's folder keeps its end (the nearest folder), a
    /// command's description its start.
    var truncatesHead = true

    override init() {
        super.init()
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .popUpMenu
        // Non-activating *and* not key: the composer must keep focus, or every keystroke after
        // the list appears would go somewhere else.
        panel.hidesOnDeactivate = true

        // A floating panel can't use NSGlassEffectView: glass refracts content behind it *in
        // the same window*, and this panel is its own (transparent) window — the glass had
        // nothing to sample and rendered as a flat dark rect, which is why the palette looked
        // like it "lacked Liquid Glass." Behind-window vibrancy is the material that actually
        // samples what's under a panel — it's what system menus are built on.
        let background = NSVisualEffectView()
        background.material = .menu
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = DS.Radius.surface
        background.maskImage = DS.roundedMask(radius: DS.Radius.surface)
        background.layer?.masksToBounds = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("suggestion"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.style = .plain
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)
        tableView.intercellSpacing = NSSize(width: 0, height: 0)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: background.topAnchor, constant: DS.Spacing.xs),
            scrollView.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -DS.Spacing.xs),
            scrollView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        panel.contentView = background
    }

    /// Shows (or updates) the list at `caretRect`, in screen coordinates: under headers when
    /// `grouped` (and there's more than one group), ranked and flat otherwise. An empty list
    /// hides the panel rather than showing an empty box.
    func show(items: [SuggestionItem], grouped: Bool, below caretRect: NSRect, parent: NSWindow?) {
        guard !items.isEmpty, let parent else { return hide() }
        let first = items.first { !$0.isPlaceholder }
        if !panel.isVisible, let first { Spoken.announce("\(items.count) suggestion\(items.count == 1 ? "" : "s"). \(first.title)") }
        let previous = selectedItem
        setRows(items, grouped: grouped)
        // In its groups (nothing typed), the highlighted row stays if it's still there; ranked,
        // the best match is highlighted, so Return takes it (kept, /new stayed highlighted under
        // /compact for "co").
        let survives = grouped ? previous.flatMap { kept in rows.firstIndex { if case .item(let item) = $0 { return item == kept } else { return false } } } : nil
        select(survives ?? firstSelectable(from: 0, step: 1) ?? -1)
        let height = listHeight()
        var frame = NSRect(x: caretRect.minX - DS.Spacing.xxl - DS.Spacing.m, y: caretRect.maxY + 6, width: width(for: items), height: height)
        // Above the caret by default: the composer lives at the bottom of the window, so a
        // downward list lands outside it — over whatever app happens to be behind. Below is the
        // fallback for the rare caret near the top of a screen.
        if let screen = parent.screen, frame.maxY > screen.visibleFrame.maxY {
            frame.origin.y = caretRect.minY - height - 6
        }
        present(frame, parent: parent)
    }

    /// A menu opened from a button (the composer's +): above it, the row under the pointer
    /// selected, arrows and Return too; a click elsewhere or Escape closes it.
    func showMenu(items: [SuggestionItem], above anchor: NSView) {
        hide()
        guard !items.isEmpty, let parent = anchor.window else { return }
        setRows(items, grouped: true)
        select(firstSelectable(from: 0, step: 1) ?? -1)
        let anchorRect = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let height = listHeight()
        present(NSRect(x: anchorRect.minX, y: anchorRect.maxY + 6, width: width(for: items), height: height), parent: parent)
        growIn()
        Spoken.announce("Menu, \(items.count) items. \(items[0].title)")
        isMenu = true
        tableView.addTrackingArea(pointerTracking)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak anchor] event in
            guard let anchor else { return event }
            guard let self else { return event }
            // A click on the button that opened it is the button's: it closes the menu itself
            // (closed here, the same click opened it again).
            let onAnchor = event.window === anchor.window && anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
            if event.window !== self.panel, !onAnchor { self.hide() }
            return event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            switch event.keyCode {
            case 125: self.moveSelection(by: 1)
            case 126: self.moveSelection(by: -1)
            case 36, 76: self.acceptSelection()
            case 53: self.hide()
            default: return event
            }
            return nil
        } as Any)
    }

    private var isMenu = false
    private var monitors: [Any] = []
    private lazy var pointerTracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self)

    /// The menu's selection follows the pointer.
    @objc func mouseMoved(with event: NSEvent) {
        let row = tableView.row(at: tableView.convert(event.locationInWindow, from: nil))
        guard row >= 0, row != tableView.selectedRow, tableView(tableView, shouldSelectRow: row) else { return }
        select(row)
    }

    private func setRows(_ items: [SuggestionItem], grouped: Bool) {
        var rows: [Row] = []
        let headed = grouped && Set(items.map(\.group)).count > 1
        var group: String?
        for item in items {
            if headed, item.group != group { rows.append(.header(item.group)) }
            group = item.group
            rows.append(.item(item))
        }
        self.rows = rows
        tableView.reloadData()
    }

    /// Never a header as the last row shown, with nothing under it.
    private func listHeight() -> CGFloat {
        var visible = rows.prefix(DS.Menu.maxVisibleRows + 1)
        if visible.count < rows.count, case .header = visible.last { visible = visible.dropLast() }
        return visible.reduce(0) { $0 + Self.height(of: $1) } + DS.Spacing.xs * 2
    }

    private func present(_ frame: NSRect, parent: NSWindow) {
        panel.setFrame(frame, display: false)
        closing = false
        if !panel.isVisible { parent.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    /// A menu opened from a button comes out of it, as the popover it replaced did (the owner
    /// missed it, 2026-12-07): the whole window fades in as it rises a few points into place.
    /// The window, not its content: scaling the content left the window's shadow at full size,
    /// a second rectangle the menu grew into (the owner saw both). The `/` and `@` lists, which
    /// come as you type, appear at once.
    private func growIn() {
        guard !DS.Motion.reduceMotion else { return }
        let final = panel.frame
        panel.setFrame(final.offsetBy(dx: 0, dy: -DS.Spacing.m), display: false)
        panel.alphaValue = 0
        let panel = self.panel
        DS.Motion.fade(duration: DS.Motion.presentDuration) {
            panel.animator().setFrame(final, display: true)
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        let wasMenu = isMenu
        if isMenu { tableView.removeTrackingArea(pointerTracking); isMenu = false }
        guard panel.isVisible, !closing else { return }
        rows = []
        // A menu fades out, quicker than it came; a typing list goes at once.
        guard wasMenu, !DS.Motion.reduceMotion else {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }
        let panel = self.panel
        closing = true
        DS.Motion.fade(duration: DS.Motion.dismissDuration) { panel.animator().alphaValue = 0 } completion: { [weak self] in
            // Shown again meanwhile: it stays.
            guard let self, self.closing else { return }
            self.closing = false
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.alphaValue = 1
        }
    }

    /// Arrow-key navigation, driven by the composer's key handling since the panel never takes
    /// focus. Headers and placeholders are passed over.
    func moveSelection(by delta: Int) {
        guard let next = firstSelectable(from: tableView.selectedRow + delta, step: delta < 0 ? -1 : 1) else { return }
        select(next)
        tableView.scrollRowToVisible(next)
        if case .item(let item) = rows[next] {
            let items = rows.filter { if case .item(let item) = $0 { return !item.isPlaceholder } else { return false } }
            let position = rows[..<next].filter { if case .item(let item) = $0 { return !item.isPlaceholder } else { return false } }.count
            Spoken.row(item.title, at: position, of: items.count)
        }
    }

    func acceptSelection() {
        guard let item = selectedItem else { return }
        hide()
        onAccept?(item)
    }

    /// What the list shows, one row a line ("# Group", "name — detail", "> " on the selected).
    var rowsForTesting: String {
        rows.enumerated().map { index, row in
            switch row {
            case .header(let title): return "# \(title)"
            case .item(let item):
                return (index == tableView.selectedRow ? "> " : "  ") + item.title + (item.detail.isEmpty ? "" : " — \(item.detail)")
            }
        }.joined(separator: "\n")
    }

    @objc private func rowClicked() {
        acceptSelection()
    }

    private func select(_ row: Int) {
        if row >= 0 { tableView.selectRowIndexes([row], byExtendingSelection: false) } else { tableView.deselectAll(nil) }
        updateReturnHints()
    }

    private func firstSelectable(from start: Int, step: Int) -> Int? {
        var row = start
        while rows.indices.contains(row) {
            if case .item(let item) = rows[row], !item.isPlaceholder { return row }
            row += step
        }
        return nil
    }

    private func updateReturnHints() {
        tableView.enumerateAvailableRowViews { rowView, row in
            (rowView.view(atColumn: 0) as? SuggestionCell)?.showsReturn = row == tableView.selectedRow
        }
    }

    private static func height(of row: Row) -> CGFloat {
        if case .header = row { return DS.Menu.headerHeight }
        return DS.Menu.rowHeight
    }

    /// As wide as the widest row needs, within the menu's bounds.
    private func width(for items: [SuggestionItem]) -> CGFloat {
        let chrome = DS.Spacing.m * 2 + DS.Spacing.m * 2 + DS.Menu.symbolColumn + DS.Spacing.m * 2 + 24
        let widest = items.prefix(200).map { item -> CGFloat in
            let name = (item.title as NSString).size(withAttributes: [.font: DS.Menu.name()]).width
            let detail = item.detail.isEmpty ? 0 : (item.detail as NSString).size(withAttributes: [.font: DS.Menu.detail()]).width + DS.Spacing.m
            let shortcut = item.shortcut.isEmpty ? 0 : (item.shortcut as NSString).size(withAttributes: [.font: DS.Text.caption(.medium)]).width + DS.Spacing.m
            return ceil(name + detail + shortcut + chrome)
        }.max() ?? DS.Menu.minWidth
        return min(max(widest, DS.Menu.minWidth), DS.Menu.maxWidth)
    }
}

extension MentionCompletionPopup: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { Self.height(of: rows[row]) }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .item(let item) = rows[row] { return !item.isPlaceholder }
        return false
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        DS.SelectionRowView()
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateReturnHints() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            return SuggestionHeaderCell(title: title)
        case .item(let item):
            let identifier = NSUserInterfaceItemIdentifier("SuggestionCell")
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? SuggestionCell ?? SuggestionCell(identifier: identifier)
            cell.configure(item, truncatesHead: truncatesHead)
            cell.showsReturn = row == tableView.selectedRow
            return cell
        }
    }
}

/// A group's name over its rows, aligned with the rows' names.
private final class SuggestionHeaderCell: NSView {
    init(title: String) {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: title)
        label.font = DS.Menu.header()
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.m * 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -DS.Spacing.m * 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.xs),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Symbol, name, description, the row's shortcut if it has one, and ↩ on the selected row.
private final class SuggestionCell: NSTableCellView {
    private let symbol = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let shortcutHint = NSTextField(labelWithString: "")
    private let returnHint = NSTextField(labelWithString: "\u{21A9}")
    private var fullDetail = ""

    var showsReturn = false { didSet { returnHint.isHidden = !showsReturn } }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: DS.Menu.symbolSize, weight: .regular)
        symbol.contentTintColor = .secondaryLabelColor
        name.font = DS.Menu.name()
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingTail
        detail.font = DS.Menu.detail()
        detail.textColor = .secondaryLabelColor
        returnHint.font = DS.Text.caption(.medium)
        returnHint.textColor = .tertiaryLabelColor
        returnHint.isHidden = true
        shortcutHint.font = DS.Text.caption(.medium)
        shortcutHint.textColor = .tertiaryLabelColor
        shortcutHint.isHidden = true
        // The name wins the room; the description gives way, then the name.
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        name.setContentHuggingPriority(.required, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentHuggingPriority(.defaultLow, for: .horizontal)
        returnHint.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutHint.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The shortcut, then ↩ when selected: a stack, so a hidden one leaves no gap.
        let hints = NSStackView(views: [shortcutHint, returnHint])
        hints.orientation = .horizontal
        hints.alignment = .firstBaseline
        hints.spacing = DS.Spacing.s
        for view in [symbol, name, detail, hints] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let inset = DS.Spacing.m * 2
        NSLayoutConstraint.activate([
            symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            symbol.widthAnchor.constraint(equalToConstant: DS.Menu.symbolColumn),
            symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: DS.Spacing.m),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.55),
            detail.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: DS.Spacing.m),
            detail.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
            hints.leadingAnchor.constraint(greaterThanOrEqualTo: detail.trailingAnchor, constant: DS.Spacing.m),
            hints.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            hints.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: SuggestionItem, truncatesHead: Bool) {
        symbol.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)
        name.stringValue = item.title
        name.textColor = item.isPlaceholder ? .secondaryLabelColor : .labelColor
        fullDetail = item.detail
        detail.stringValue = item.detail
        detail.lineBreakMode = truncatesHead ? .byTruncatingHead : .byTruncatingTail
        shortcutHint.stringValue = item.shortcut
        shortcutHint.isHidden = item.shortcut.isEmpty
        setAccessibilityLabel([item.title, item.detail, item.shortcut].filter { !$0.isEmpty }.joined(separator: ", "))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The whole description, only when it's cut.
        detail.toolTip = detail.intrinsicContentSize.width > detail.frame.width + 0.5 ? fullDetail : nil
    }
}
