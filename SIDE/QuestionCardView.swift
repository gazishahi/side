import AppKit
import SideAgents

/// An agent's question (Claude Code's AskUserQuestion, an MCP server's form) as a card in the
/// transcript, one question at a time, as Claude Code asks them in a terminal
/// (`docs/SIDE_DESIGN.md`, choice list).
///
/// Each option is a tile: a selection glyph (a circle for one answer, a square for several), its
/// name with its description under it, and its number key at the trailing edge, as a menu shows
/// a shortcut. A question with an "Other" box ends with a tile to type into. The number keys
/// choose, Return goes on (Next, then Submit), Escape skips
/// (`ThinkWorkspaceViewController.answerPermission(withKey:)`); a single pick moves on to the next
/// question by itself. Settled, the card becomes its answers.
final class QuestionCardView: NSView {
    /// The answers, by field, or nil for Skip.
    var onAnswer: (([String: Any]?) -> Void)?

    static let maxWidth: CGFloat = 560

    private let question: QuestionPresentation
    /// The questions asked, in order: the fields that aren't another's "Other" box.
    private let pages: [QuestionPresentation.Field]
    private var page = 0

    private let card = NSView()
    private let body = NSStackView()
    private let dots = NSStackView()
    private let prompt = NSTextField(wrappingLabelWithString: "")
    private let tiles = NSStackView()
    private let footer = NSStackView()
    private let back = TextActionButton(title: "Back")
    private let skipButton = TextActionButton(title: "Skip")
    private let next = CapsuleButton()
    private let settled = NSStackView()
    /// The card takes the room it's given (up to `maxWidth`) while asking; settled, it hugs.
    private var fill: NSLayoutConstraint!
    /// The asking parts' widths, let go when settled: a hidden footer would hold the card wide.
    private var widths: [NSLayoutConstraint] = []

    /// What's chosen, by field: the picked option indices, and the typed "Other" text.
    private var picked: [String: Set<Int>] = [:]
    private var typed: [String: String] = [:]
    private var otherField: NSTextField?

    init(question: QuestionPresentation) {
        self.question = question
        self.pages = question.fields.filter { !question.isCompanion($0) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = DS.Radius.surface
        card.bindLayerBackground(DS.Color.raised)
        addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxWidth),
        ])
        fill = card.widthAnchor.constraint(equalTo: widthAnchor)
        // Below the transcript column's own fill (490): at `defaultHigh` the card's wish to fill
        // a row it caps at 560 was met by shrinking the whole column to the card (the owner saw
        // the conversation narrow when a question came, 2026-12-06).
        fill.priority = NSLayoutConstraint.Priority(480)
        fill.isActive = true

        dots.orientation = .horizontal
        dots.spacing = DS.Spacing.xs
        prompt.font = DS.Text.heading()
        prompt.textColor = .labelColor
        tiles.orientation = .vertical
        tiles.alignment = .leading
        tiles.spacing = DS.Spacing.xs
        buildFooter()
        settled.orientation = .vertical
        settled.alignment = .leading
        settled.spacing = DS.Spacing.l
        settled.isHidden = true

        // The question, with the progress dots level with its first line.
        let line = NSLayoutManager().defaultLineHeight(for: DS.Text.heading())
        let dotsColumn = NSStackView(views: [dots])
        dotsColumn.edgeInsets = NSEdgeInsets(top: (line - DS.Menu.progressDot) / 2, left: 0, bottom: 0, right: 0)
        prompt.setContentHuggingPriority(.init(1), for: .horizontal)
        let questionRow = NSStackView(views: [prompt, dotsColumn])
        questionRow.orientation = .horizontal
        questionRow.alignment = .top
        questionRow.spacing = DS.Spacing.xl
        // Centred columns, not side insets: the tiles reach `Spacing.l` past the text on either
        // side, so a choice's glyph lines up with the question while its tint has room around it.
        body.orientation = .vertical
        body.alignment = .centerX
        body.spacing = DS.Spacing.xl
        let inset = DS.Spacing.xxl
        body.edgeInsets = NSEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
        body.translatesAutoresizingMaskIntoConstraints = false
        for view in [questionRow, tiles, footer, settled] { body.addArrangedSubview(view) }
        body.setCustomSpacing(DS.Spacing.l, after: questionRow)
        card.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: card.topAnchor), body.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor), body.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            settled.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -2 * inset),
        ])
        widths = [questionRow.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -2 * inset),
                  footer.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -2 * (inset - TextActionButton.padding)),
                  tiles.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -2 * (inset - DS.Spacing.l))]
        NSLayoutConstraint.activate(widths)

        if let ended = question.outcomeText { show(ended) } else { showPage(0) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Question from the agent: \(question.message)")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildFooter() {
        back.onPress = { [weak self] in self?.backTapped() }
        skipButton.onPress = { [weak self] in self?.skip() }
        next.onPress = { [weak self] in self?.advance() }
        footer.orientation = .horizontal
        footer.alignment = .centerY
        // The text actions carry their own padding (their hover tint needs it): close together,
        // the words sit `xs` + twice the padding apart; the footer reaches that padding past the
        // text column on the leading side, so "Skip" lines up with the question.
        footer.spacing = DS.Spacing.xs
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: TextActionButton.padding)
        for view in [skipButton, back, NSView(), next] { footer.addArrangedSubview(view) }
    }

    // MARK: Pages

    private var field: QuestionPresentation.Field { pages[page] }
    private var isLastPage: Bool { page == pages.count - 1 }

    private func showPage(_ index: Int) {
        page = index
        let field = self.field
        let several = pages.count > 1
        showDots(several ? pages.count : 0, current: index)
        // One question: the message is the question. Several: each field carries its own.
        prompt.stringValue = (several ? field.prompt : nil) ?? (question.message.isEmpty ? (field.prompt ?? "") : question.message)

        for view in tiles.arrangedSubviews { tiles.removeArrangedSubview(view); view.removeFromSuperview() }
        otherField = nil
        let options: [QuestionPresentation.Option]
        var multiple = false
        switch field.kind {
        case .pick(let list): options = list
        case .picks(let list): options = list; multiple = true
        case .text: options = []
        }
        for (number, option) in options.enumerated() {
            let tile = QuestionOptionTile(number: number + 1, title: option.title, detail: option.detail, multiple: multiple)
            tile.isChosen = picked[field.key, default: []].contains(number)
            tile.onPress = { [weak self] in self?.choose(number) }
            add(tile)
        }
        // The "Other" box: a tile of its own to type into (the whole answer for a text field).
        let box = field.kind == .text ? field : question.companion(of: field)
        if let box {
            let tile = QuestionOptionTile(number: options.count + 1, placeholder: field.kind == .text ? (field.title ?? "Your answer") : "Something else\u{2026}")
            tile.textField?.stringValue = typed[box.key] ?? ""
            tile.isChosen = !(typed[box.key] ?? "").isEmpty
            tile.onTextChange = { [weak self, weak tile] text in
                guard let self else { return }
                self.typed[box.key] = text
                // A single pick is one answer: typing your own replaces it.
                if case .pick = field.kind, !text.isEmpty { self.picked[field.key] = []; self.refreshChoices() }
                tile?.isChosen = !text.trimmingCharacters(in: .whitespaces).isEmpty
                self.refreshButtons()
            }
            tile.onSubmit = { [weak self] in self?.advance() }
            otherField = tile.textField
            add(tile)
        }
        refreshButtons()
    }

    private func add(_ tile: QuestionOptionTile) {
        tiles.addArrangedSubview(tile)
        tile.widthAnchor.constraint(equalTo: tiles.widthAnchor).isActive = true
    }

    /// One dot a question, the current one in the label colour.
    private func showDots(_ count: Int, current: Int) {
        for view in dots.arrangedSubviews { dots.removeArrangedSubview(view); view.removeFromSuperview() }
        for index in 0..<count {
            let dot = NSView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = DS.Radius.capsule(height: DS.Menu.progressDot)
            dot.bindLayerBackground(index == current ? NSColor.labelColor : NSColor.quaternaryLabelColor)
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: DS.Menu.progressDot),
                dot.heightAnchor.constraint(equalToConstant: DS.Menu.progressDot),
            ])
            dots.addArrangedSubview(dot)
        }
        dots.setAccessibilityLabel(count > 0 ? "Question \(current + 1) of \(count)" : nil)
    }

    private func refreshChoices() {
        let chosen = picked[field.key, default: []]
        for case let (index, tile as QuestionOptionTile) in tiles.arrangedSubviews.enumerated() where tile.textField == nil {
            tile.isChosen = chosen.contains(index)
        }
    }

    private func refreshButtons() {
        back.isHidden = page == 0
        next.title = isLastPage ? "Submit" : "Next"
        next.isEnabled = isLastPage ? canSubmit : isAnswered(field) || !field.required
    }

    // MARK: Choosing

    /// The number key or a click: option `index` of the question on show, or its "Other" tile.
    func choose(_ index: Int) {
        let field = self.field
        let options: Int
        switch field.kind {
        case .pick(let list), .picks(let list): options = list.count
        case .text: options = 0
        }
        if index == options, let other = otherField {
            window?.makeFirstResponder(other)
            return
        }
        guard index < options else { return }
        switch field.kind {
        case .pick:
            picked[field.key] = [index]
            if let companion = question.companion(of: field) { typed[companion.key] = nil; otherField?.stringValue = "" }
            refreshChoices()
            for case let tile as QuestionOptionTile in tiles.arrangedSubviews where tile.textField != nil { tile.isChosen = false }
            refreshButtons()
            // One answer to give: on to the next question, as a terminal's picker does.
            if !isLastPage { DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in self?.goNext() } }
        case .picks:
            var set = picked[field.key, default: []]
            if set.contains(index) { set.remove(index) } else { set.insert(index) }
            picked[field.key] = set
            refreshChoices()
            refreshButtons()
        case .text:
            break
        }
    }

    /// Whether the number keys and Return belong to "Other"'s text rather than to the card.
    var isTyping: Bool {
        guard let other = otherField, let editor = window?.firstResponder as? NSTextView else { return false }
        return editor.delegate as? NSTextField === other
    }

    private func isAnswered(_ field: QuestionPresentation.Field) -> Bool {
        if !(picked[field.key] ?? []).isEmpty { return true }
        let box = field.kind == .text ? field : question.companion(of: field)
        return !(box.flatMap { typed[$0.key] }?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }

    /// Submit waits for every required field; Claude Code's questions require none.
    private var canSubmit: Bool { pages.allSatisfy { !$0.required || isAnswered($0) } }

    /// The answers as the form wants them: a pick's value, a list of picks, text; empty ones left out.
    var answers: [String: Any] {
        var result: [String: Any] = [:]
        for field in question.fields {
            switch field.kind {
            case .pick(let options):
                if let index = picked[field.key]?.first { result[field.key] = options[index].value }
            case .picks(let options):
                let values = (picked[field.key] ?? []).sorted().map { options[$0].value }
                if !values.isEmpty { result[field.key] = values }
            case .text:
                let text = (typed[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { result[field.key] = text }
            }
        }
        return result
    }

    // MARK: Moving on

    /// Return: the next question, or on the last, the answers.
    @discardableResult func advance() -> Bool {
        guard settled.isHidden else { return false }
        if isLastPage { return submitIfReady() }
        goNext()
        return true
    }

    private func goNext() {
        guard settled.isHidden, !isLastPage else { return }
        showPage(page + 1)
    }

    @discardableResult private func submitIfReady() -> Bool {
        guard canSubmit, settled.isHidden else { return false }
        onAnswer?(answers)
        return true
    }

    func skip() { onAnswer?(nil) }

    private func backTapped() { if page > 0 { showPage(page - 1) } }

    // MARK: Settled

    /// Settled: the questions and choices give way to what was asked and answered, each question
    /// in secondary with its answer under it; or what was asked and how it ended ("Skipped").
    func show(_ outcome: String) {
        for view in [prompt.superview, tiles, footer] { view?.isHidden = true }
        showDots(0, current: 0)
        for view in settled.arrangedSubviews { settled.removeArrangedSubview(view); view.removeFromSuperview() }
        let ended = ["Skipped", "Withdrawn", "Cancelled", "No answer"].contains(outcome)
        // The question as the card asked it: one question's own text, else the form's message.
        let asked = pages.count == 1 ? (question.message.isEmpty ? pages[0].prompt : question.message) : question.message
        let pairs: [(question: String?, answer: String)] = (!ended ? QuestionPresentation.answeredPairs(outcome) : nil)?.map { ($0.question, $0.answer) }
            ?? [(asked?.isEmpty == false ? asked : nil, outcome)]
        for pair in pairs {
            let answer = NSTextField(wrappingLabelWithString: pair.answer)
            answer.font = DS.Text.body(ended ? .regular : .medium)
            answer.textColor = ended ? .secondaryLabelColor : .labelColor
            var views: [NSView] = [answer]
            if let text = pair.question {
                let label = NSTextField(wrappingLabelWithString: text)
                label.font = DS.Text.body()
                label.textColor = .secondaryLabelColor
                views.insert(label, at: 0)
            }
            let group = NSStackView(views: views)
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = DS.Spacing.xxs
            settled.addArrangedSubview(group)
        }
        settled.isHidden = false
        NSLayoutConstraint.deactivate(widths)
    }

    // MARK: Testing

    /// Picks the option with this title on the question on show.
    func pickForTesting(_ title: String) {
        switch field.kind {
        case .pick(let list), .picks(let list): if let index = list.firstIndex(where: { $0.title == title }) { choose(index) }
        case .text: break
        }
    }

    /// The pointer over "skip", "back", or option `n` (from 1).
    func hoverForTesting(_ target: String) {
        switch target {
        case "skip": skipButton.hoverForTesting(true)
        case "back": back.hoverForTesting(true)
        default:
            if let n = Int(target), tiles.arrangedSubviews.indices.contains(n - 1) { (tiles.arrangedSubviews[n - 1] as? QuestionOptionTile)?.hoverForTesting() }
        }
    }

    func typeForTesting(_ text: String) {
        guard let other = otherField else { return }
        other.stringValue = text
        (other.delegate as? QuestionOptionTile)?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: other))
    }

    var stateForTesting: String {
        if !settled.isHidden { return "settled \(question.outcomeText ?? "")" }
        let titles = tiles.arrangedSubviews.compactMap { ($0 as? QuestionOptionTile)?.titleForTesting }
        return "waiting page \(page + 1)/\(pages.count) \(field.key) rows=\(titles.joined(separator: "|")) next=\(next.title)"
    }
}

/// One option of a question as a tile: a selection glyph, the name with its description under
/// it, and its number key trailing; or, with a placeholder, the tile to type your own answer
/// into. No tone at rest (the typing tile a faint one), a tint under the pointer, the accent's
/// wash when chosen.
final class QuestionOptionTile: NSView, NSTextFieldDelegate {
    var onPress: (() -> Void)?
    var onTextChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    private(set) var textField: NSTextField?
    var isChosen = false { didSet { refresh() } }
    private var hovering = false { didSet { refresh() } }
    private let glyph = NSImageView()
    private let shortcut = NSTextField(labelWithString: "")
    private var multiple = false
    private var title = ""

    init(number: Int, title: String, detail: String?, multiple: Bool) {
        super.init(frame: .zero)
        self.title = title
        self.multiple = multiple
        let name = NSTextField(labelWithString: title)
        name.font = DS.Text.body(.medium)
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingTail
        var text: [NSView] = [name]
        if let detail, !detail.isEmpty {
            let more = NSTextField(wrappingLabelWithString: detail)
            more.font = DS.Text.caption()
            more.textColor = .secondaryLabelColor
            text.append(more)
        }
        let column = NSStackView(views: text)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = DS.Spacing.xxs
        build(number: number, content: column)
        setAccessibilityElement(true)
        setAccessibilityRole(multiple ? .checkBox : .radioButton)
        setAccessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
    }

    init(number: Int, placeholder: String) {
        super.init(frame: .zero)
        let field = NSTextField(string: "")
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = DS.Text.body(.medium)
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        textField = field
        title = placeholder
        build(number: number, content: field)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build(number: Int, content: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.control
        glyph.translatesAutoresizingMaskIntoConstraints = false
        shortcut.stringValue = number <= 9 ? "\(number)" : ""
        shortcut.font = DS.Text.caption(.medium)
        shortcut.textColor = .tertiaryLabelColor
        shortcut.setContentHuggingPriority(.required, for: .horizontal)
        // An option's text hugs, and a spacer pushes its number to the trailing edge; the typing
        // tile's field is the one that stretches (with a spacer beside it, it could get no width).
        var views: [NSView] = [glyph, content]
        if textField == nil {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            views.append(spacer)
        } else {
            content.setContentHuggingPriority(.init(1), for: .horizontal)
        }
        let row = NSStackView(views: views + [shortcut])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = DS.Spacing.l
        row.edgeInsets = NSEdgeInsets(top: DS.Spacing.m, left: DS.Spacing.l, bottom: DS.Spacing.m, right: DS.Spacing.xl)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: DS.Menu.choiceTileHeight),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            glyph.widthAnchor.constraint(equalToConstant: DS.Menu.choiceGlyphSize),
            glyph.heightAnchor.constraint(equalToConstant: DS.Menu.choiceGlyphSize),
        ])
        refresh()
    }

    /// The glyph says chosen (filled, the accent) or not (an outline); the typing tile's is a
    /// pencil. The tile's tone: the accent's wash when chosen, else stronger under the pointer.
    private func refresh() {
        let symbol: String
        if textField != nil { symbol = "pencil" }
        else if multiple { symbol = isChosen ? "checkmark.square.fill" : "square" }
        else { symbol = isChosen ? "largecircle.fill.circle" : "circle" }
        glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: DS.Menu.choiceGlyphSize - 2, weight: .regular))
        glyph.contentTintColor = isChosen ? DS.Color.accent : .tertiaryLabelColor
        // Nothing at rest for an option: the list reads as a list, and the tint says where the
        // pointer is. The typing tile keeps a faint tone, so it reads as a place to write.
        if isChosen { bindLayerBackground(DS.Color.accentWash) }
        // Hover a step past the typing tile's resting tone, or the two read as the same state.
        else if hovering { bindLayerBackground(DS.Color.scrimMedium) }
        else if textField != nil { bindLayerBackground(DS.Color.scrimFaint) }
        else { unbindLayerBackground() }
        setAccessibilityValue(isChosen)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if let field = textField { window?.makeFirstResponder(field) } else { onPress?() }
    }

    override func resetCursorRects() {
        if textField == nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    func controlTextDidChange(_ obj: Notification) { onTextChange?(textField?.stringValue ?? "") }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        onSubmit?()
        return true
    }

    var titleForTesting: String { (isChosen ? "*" : "") + title }
    func hoverForTesting() { hovering = true }
}

/// A text action (Skip, Back): secondary text, and under the pointer the label colour on a
/// tinted capsule, the padding around the word giving the tint its room.
final class TextActionButton: NSView {
    static let padding = DS.Spacing.m
    var onPress: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private var hovering = false { didSet { refresh() } }

    init(title: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.capsule(height: DS.Menu.choiceButtonHeight)
        label.stringValue = title
        label.font = DS.Text.body()
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: DS.Menu.choiceButtonHeight),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.padding),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A new word (a disclosure's "Show details" / "Hide details").
    func setTitle(_ title: String) {
        label.stringValue = title
        setAccessibilityLabel(title)
    }

    private func refresh() {
        label.textColor = hovering ? .labelColor : .secondaryLabelColor
        if hovering { bindLayerBackground(DS.Color.scrimSoft) } else { unbindLayerBackground() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override var isHidden: Bool { didSet { if isHidden { hovering = false } } }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    /// Testing: the pointer over it, as `mouseEntered` would have it.
    func hoverForTesting(_ on: Bool) { hovering = on }
    var isTintedForTesting: Bool { hovering && label.textColor == .labelColor }
}

/// The card's one primary action: an accent capsule, "Next" or "Submit".
private final class CapsuleButton: NSView {
    var onPress: (() -> Void)?
    var title = "" { didSet { refresh() } }
    var isEnabled = true { didSet { refresh() } }
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.capsule(height: DS.Menu.choiceButtonHeight)
        bindLayerBackground(DS.Color.accent)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: DS.Menu.choiceButtonHeight),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Spacing.xxl),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        // The word alone, centred: the accent already says Return, as a default button does, and
        // a "↩" set in a smaller face rode above the word's centre line.
        label.attributedStringValue = NSAttributedString(string: title, attributes: [.font: DS.Text.body(.semibold), .foregroundColor: NSColor.white])
        alphaValue = isEnabled ? 1 : 0.4
        setAccessibilityLabel(title)
        setAccessibilityEnabled(isEnabled)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress?()
        return true
    }
}
