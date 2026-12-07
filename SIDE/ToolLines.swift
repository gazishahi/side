import AppKit
import SideAgents

/// How an agent's tool calls read in the transcript (SIDE_RFC_AGENT_STAGE_POLISH.md, step 4):
/// one line each, a symbol for its kind, its files as links that open in Editor at the line, and
/// a run of reads (or searches) in a row as one line: "Read 4 files: A.swift, B.swift, …".
enum ToolLines {
    /// One piece of a line: text in a role, or a file to open.
    enum Part: Equatable {
        case text(String, Role)
        /// What's shown, and where it opens: `path` or `path#L12`.
        case file(String, target: String)
    }

    enum Role: Equatable { case plain, quiet, problem }

    /// Reads and searches in a row are one line; anything else stands alone.
    static func merges(_ kind: AgentToolPresentation.Kind) -> Bool { kind == .read || kind == .search }

    static func symbol(for kind: AgentToolPresentation.Kind) -> String {
        switch kind {
        case .read: return "doc.text"
        case .edit: return "pencil"
        case .delete: return "trash"
        case .move: return "arrow.right.doc.on.clipboard"
        case .search: return "magnifyingglass"
        case .execute: return "terminal"
        case .think: return "brain"
        case .fetch: return "globe"
        case .switchMode: return "arrow.triangle.swap"
        case .other: return "wrench.and.screwdriver"
        }
    }

    static let filesShown = 3

    /// The line for one tool, or for a run of the same kind.
    static func parts(for tools: [AgentToolPresentation]) -> [Part] {
        guard let first = tools.first else { return [] }
        var parts = tools.count == 1 ? single(first) : run(tools)
        let failed = tools.filter { $0.status == .failed }
        if tools.contains(where: { !$0.isFinished }) {
            parts.append(.text(" \u{2026}", .quiet))
        } else if tools.count == 1, let problem = failed.first {
            parts.append(.text(" \u{2014} " + (problem.result.isEmpty ? "failed" : problem.result), .problem))
        } else if !failed.isEmpty {
            parts.append(.text(" \u{00B7} \(failed.count) failed", .problem))
        } else if tools.count == 1, first.kind == .search, !first.result.isEmpty {
            parts.append(.text(" \u{2014} " + first.result, .quiet))
        }
        return parts
    }

    /// The line as plain text, for tests and VoiceOver.
    static func plainText(for tools: [AgentToolPresentation]) -> String {
        parts(for: tools).map { part in
            switch part {
            case .text(let text, _): return text
            case .file(let shown, _): return shown
            }
        }.joined()
    }

    /// The agent's own title, with the files it names made links, and the files it doesn't name
    /// after it.
    private static func single(_ tool: AgentToolPresentation) -> [Part] {
        var parts: [Part] = []
        var rest = Substring(tool.title)
        var unnamed: [AgentToolPresentation.Location] = []
        for location in tool.locations {
            let name = (location.path as NSString).lastPathComponent
            // The longest form the title uses: the path as given, else its file name.
            if let range = rest.range(of: location.path) ?? (name.isEmpty ? nil : rest.range(of: name)) {
                if range.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<range.lowerBound]), .plain)) }
                parts.append(.file(String(rest[range]), target: target(location)))
                rest = rest[range.upperBound...]
            } else {
                unnamed.append(location)
            }
        }
        if !rest.isEmpty { parts.append(.text(String(rest), .plain)) }
        if !unnamed.isEmpty {
            parts.append(.text(" ", .plain))
            parts += files(unnamed)
        }
        return parts
    }

    /// "Read 4 files: A.swift, B.swift, C.swift +1", "Searched 3 times: …".
    private static func run(_ tools: [AgentToolPresentation]) -> [Part] {
        if tools[0].kind == .read {
            var seen = Set<String>()
            let locations = tools.flatMap(\.locations).filter { seen.insert($0.path).inserted }
            guard !locations.isEmpty else { return [.text("Read \(tools.count) files", .plain)] }
            return [.text("Read \(locations.count) file\(locations.count == 1 ? "" : "s"): ", .plain)] + files(locations)
        }
        let titles = tools.map(\.title)
        let shown = titles.prefix(2).joined(separator: ", ")
        let more = titles.count > 2 ? " +\(titles.count - 2)" : ""
        return [.text("Searched \(tools.count) times: ", .plain), .text(shown + more, .quiet)]
    }

    private static func files(_ locations: [AgentToolPresentation.Location]) -> [Part] {
        var parts: [Part] = []
        for (index, location) in locations.prefix(filesShown).enumerated() {
            if index > 0 { parts.append(.text(", ", .plain)) }
            parts.append(.file((location.path as NSString).lastPathComponent, target: target(location)))
        }
        if locations.count > filesShown { parts.append(.text(" +\(locations.count - filesShown)", .quiet)) }
        return parts
    }

    private static func target(_ location: AgentToolPresentation.Location) -> String {
        location.path + (location.line.map { "#L\($0)" } ?? "")
    }

    static func attributed(_ parts: [Part], font: NSFont, exists: (String) -> Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for part in parts {
            switch part {
            case .text(let text, let role):
                let color: NSColor = role == .problem ? .systemRed : role == .quiet ? .tertiaryLabelColor : .secondaryLabelColor
                result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
            case .file(let shown, let target):
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
                // A file that's there opens; one that's gone (deleted since, outside the track)
                // stays text.
                let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
                if exists(target), let url = URL(string: "side-mention://\(encoded)") {
                    attributes[.link] = url
                    attributes[.foregroundColor] = DS.Color.accent
                    attributes[.toolTip] = target.replacingOccurrences(of: "#L", with: ":")
                }
                result.append(NSAttributedString(string: shown, attributes: attributes))
            }
        }
        return result
    }
}

/// The entries one tool line shows: a single tool, or a run of reads or searches. The line is
/// built while its group is open, from these.
final class ToolRun {
    let kind: AgentToolPresentation.Kind
    var indices: [Int]
    weak var view: ToolLineView?

    init(kind: AgentToolPresentation.Kind, index: Int) {
        self.kind = kind
        indices = [index]
    }
}

/// A tool line: its kind's symbol, then its text with live files.
final class ToolLineView: NSStackView {
    let run: ToolRun
    let text = LinkedTextLine()
    private let symbol = NSImageView()

    init(run: ToolRun) {
        self.run = run
        super.init(frame: .zero)
        orientation = .horizontal
        // On the first line: the symbol as tall as one line of the text, centred in it (on the
        // first baseline, an image view sat above the text).
        alignment = .top
        spacing = DS.Spacing.s
        translatesAutoresizingMaskIntoConstraints = false
        symbol.image = NSImage(systemSymbolName: ToolLines.symbol(for: run.kind), accessibilityDescription: nil)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        symbol.contentTintColor = .tertiaryLabelColor
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        symbol.imageAlignment = .alignCenter
        // One column for every symbol, so each line's text starts at the same x.
        symbol.widthAnchor.constraint(equalToConstant: 14).isActive = true
        symbol.heightAnchor.constraint(equalToConstant: ceil(NSLayoutManager().defaultLineHeight(for: DS.Text.caption()))).isActive = true
        addArrangedSubview(symbol)
        addArrangedSubview(text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ tools: [AgentToolPresentation], exists: (String) -> Bool) {
        if let kind = tools.first?.kind {
            symbol.image = NSImage(systemSymbolName: ToolLines.symbol(for: kind), accessibilityDescription: nil)
        }
        text.configure(attributed: ToolLines.attributed(ToolLines.parts(for: tools), font: DS.Text.caption(), exists: exists))
        setAccessibilityLabel(ToolLines.plainText(for: tools))
    }
}

// MARK: - Edits

/// An agent's edit as a card in the transcript, not a line in its group: the file it changes (a
/// link), how many lines it adds and removes, how it went, and the diff, drawn as Review draws one
/// (step 4). Its own block, as a command's card is: an edit is what someone wants to read.
/// A transcript card capped narrower than the column: its row lets it end short of the column's
/// edge instead of holding the column to the card's width.
protocol NarrowerThanColumn: NSView {}

final class AgentEditCard: NSView, NarrowerThanColumn {
    let header = LinkedTextLine()
    private let symbol = NSImageView(image: NSImage(systemSymbolName: "pencil", accessibilityDescription: nil) ?? NSImage())
    private let counts = NSTextField(labelWithString: "")
    private let sections = NSStackView()
    private static let cap: CGFloat = 240

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.surface
        layer?.cornerCurve = .continuous
        bindLayerBackground(DS.Color.raised)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        symbol.contentTintColor = .secondaryLabelColor
        counts.font = DS.Text.code(11, weight: .medium)
        let row = NSStackView(views: [symbol, header, NSView(), counts])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DS.Spacing.s
        sections.orientation = .vertical
        sections.alignment = .leading
        sections.spacing = DS.Spacing.s
        for view in [row, sections] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: DS.Spacing.l),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.xl),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.xl),
            sections.topAnchor.constraint(equalTo: row.bottomAnchor, constant: DS.Spacing.m),
            sections.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.m),
            sections.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Spacing.m),
            sections.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DS.Spacing.m),
            widthAnchor.constraint(lessThanOrEqualToConstant: 620),
        ])
        // Its width when the column has room, wished for below the column's own fill (490), so a
        // narrow card never narrows the conversation (see `NarrowerThanColumn`).
        let fill = widthAnchor.constraint(equalToConstant: 620)
        fill.priority = NSLayoutConstraint.Priority(480)
        fill.isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The title line, and the diff per file once it's computed (nil until then).
    func show(_ tool: AgentToolPresentation, diffs: [(path: String, text: String)]?, exists: (String) -> Bool) {
        header.configure(attributed: ToolLines.attributed(ToolLines.parts(for: [tool]), font: DS.Text.body(.medium), exists: exists))
        setAccessibilityLabel(ToolLines.plainText(for: [tool]))
        guard let diffs else { return }
        sections.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var added = 0, removed = 0
        for diff in diffs {
            let hunks = UnifiedDiff.parseHunks(diff.text)
            let lines = hunks.flatMap(\.lines)
            added += lines.filter { $0.kind == .added }.count
            removed += lines.filter { $0.kind == .removed }.count
            if diffs.count > 1 {
                let label = NSTextField(labelWithString: diff.path)
                label.font = DS.Text.caption(.medium)
                label.textColor = .secondaryLabelColor
                sections.addArrangedSubview(label)
            }
            let body = DiffBody.makeBodyTextView()
            DiffBody.fill(body, hunks: hunks)
            let scroll = NSScrollView()
            scroll.documentView = body
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.translatesAutoresizingMaskIntoConstraints = false
            sections.addArrangedSubview(scroll)
            // A diff's lines never wrap (they clip): its height is its lines' (a bounding rect
            // counted the final newline's empty line and left a band under the diff).
            let lineCount = body.string.trimmingCharacters(in: .newlines).components(separatedBy: "\n").count
            let height = CGFloat(lineCount) * ceil(NSLayoutManager().defaultLineHeight(for: DS.Text.code(11, weight: .regular))) + body.textContainerInset.height * 2
            NSLayoutConstraint.activate([
                scroll.widthAnchor.constraint(equalTo: sections.widthAnchor),
                scroll.heightAnchor.constraint(equalToConstant: min(height, Self.cap / CGFloat(max(1, min(diffs.count, 2))))),
            ])
        }
        let text = NSMutableAttributedString()
        if added > 0 { text.append(NSAttributedString(string: "+\(added)", attributes: [.foregroundColor: DiffBody.addedText])) }
        if removed > 0 {
            if added > 0 { text.append(NSAttributedString(string: " ")) }
            text.append(NSAttributedString(string: "\u{2212}\(removed)", attributes: [.foregroundColor: DiffBody.removedText]))
        }
        text.addAttribute(.font, value: DS.Text.code(11, weight: .medium), range: NSRange(location: 0, length: text.length))
        counts.attributedStringValue = text
    }

    /// The unified diff of one change, its line numbers moved to where the change sits in its
    /// file: Claude Code's Edit sends the snippet it replaces, which a diff numbers from 1.
    nonisolated static func diffText(_ diff: AgentToolPresentation.Diff, startingAt line: Int?, root: URL) -> String {
        // Each side ends its last line: a snippet without one gave "\ No newline at end of file".
        let ended = { (text: String) in text.isEmpty || text.hasSuffix("\n") ? text : text + "\n" }
        let text = GitDiffComputer.unifiedDiffText(original: ended(diff.oldText ?? ""), proposed: ended(diff.newText), projectRoot: root)
        guard let line, line > 1 else { return text }
        return shifted(text, by: line - 1)
    }

    /// Every hunk header's starts moved down `offset` lines.
    nonisolated static func shifted(_ text: String, by offset: Int) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"^@@ -(\d+)(,\d+)? \+(\d+)(,\d+)? @@"#, options: .anchorsMatchLines) else { return text }
        let ns = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let old = (Int(ns.substring(with: match.range(at: 1))) ?? 0) + offset
            let new = (Int(ns.substring(with: match.range(at: 3))) ?? 0) + offset
            let oldCount = match.range(at: 2).location == NSNotFound ? "" : ns.substring(with: match.range(at: 2))
            let newCount = match.range(at: 4).location == NSNotFound ? "" : ns.substring(with: match.range(at: 4))
            result += "@@ -\(old)\(oldCount) +\(new)\(newCount) @@"
            last = match.range.location + match.range.length
        }
        return result + ns.substring(from: last)
    }

    /// Where an edit's new text starts in the file as it is now (1-based), when it's there once.
    nonisolated static func line(of newText: String, in file: String) -> Int? {
        guard !newText.isEmpty, let range = file.range(of: newText), file.range(of: newText, range: range.upperBound..<file.endIndex) == nil else { return nil }
        return file[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }
}
