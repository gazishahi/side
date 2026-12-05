import AppKit
import SideAgents

/// A small, deliberately non-exhaustive line/regex-based markdown renderer — headers, bold,
/// italic, inline code, fenced code blocks, bullet lists, blockquotes, and links. Matches this
/// codebase's existing preference for lightweight hand-rolled text processing (see
/// SyntaxHighlighter) over pulling in a full CommonMark implementation for a preview feature.
enum MarkdownRenderer {
    /// Marks each rendered header run with its GitHub-style slug, so a preview view can resolve
    /// an in-document `[label](#some-header)` link to a real location in the attributed string
    /// instead of handing `#some-header` to the OS as if it were a web URL (which either fails
    /// or bounces uselessly into the browser).
    static let anchorSlugKey = NSAttributedString.Key("SideMarkdownAnchorSlug")
    /// The custom scheme fragment links render as (`side-anchor:<slug>`) — a preview's link
    /// delegate intercepts these and scrolls; real http(s) links keep their default behavior.
    static let anchorScheme = "side-anchor"
    /// A fenced code block's text: the view draws one rounded panel behind the whole run.
    static let codeBlockKey = NSAttributedString.Key("SideMarkdownCodeBlock")
    /// Inline code: the view draws a rounded chip behind it.
    static let inlineCodeKey = NSAttributedString.Key("SideMarkdownInlineCode")

    /// GitHub-style: lowercase, alphanumerics kept, spaces to hyphens, everything else dropped.
    static func anchorSlug(for headerText: String) -> String {
        var slug = ""
        for character in headerText.lowercased() {
            if character.isLetter || character.isNumber { slug.append(character) }
            else if character == " " || character == "-" { slug.append("-") }
        }
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        return slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// One object per distinct paragraph style. AppKit keeps each distinct set of attributes in
    /// one table, and paragraph styles that are equal but separate objects all land in the same
    /// slot of it: a streamed reply, rendered block by block, filled it with a style object per
    /// block and every lookup walked them all (a flush cost 0.8–4.9 ms at 50,000 characters,
    /// growing with the message, against 0.1 ms before; found with `sample`).
    private static let internLock = NSLock()
    nonisolated(unsafe) private static var internedStyles: [NSParagraphStyle: NSParagraphStyle] = [:]
    private static func interned(_ style: NSParagraphStyle) -> NSParagraphStyle {
        let fixed = style.copy() as! NSParagraphStyle
        internLock.lock(); defer { internLock.unlock() }
        if let existing = internedStyles[fixed] { return existing }
        internedStyles[fixed] = fixed
        return fixed
    }

    /// `startsMessage` false renders a block that follows others (a streamed reply's next
    /// block): a header then keeps the space above it that it has inside the whole message.
    static func render(_ markdown: String, baseFont: NSFont, textColor: NSColor, startsMessage: Bool = true) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let lines = markdown.components(separatedBy: "\n")
        var inCodeBlock = false
        var codeBlockLines: [String] = []
        var paragraphBuffer = ""
        // Blocks are spaced by their paragraph styles, not by blank lines: a blank line is a
        // whole line's height, which pushed a reply's parts apart unevenly (the owner, 2026-12-02).
        let gap = ceil(baseFont.pointSize * 0.6)
        /// The last list item or quote line, given the gap once what follows isn't one.
        var openRun: NSRange?

        func codeFont() -> NSFont { .monospacedSystemFont(ofSize: baseFont.pointSize - 1.5, weight: .regular) }

        func style(_ configure: (NSMutableParagraphStyle) -> Void) -> NSParagraphStyle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineHeightMultiple = 1.08
            configure(paragraph)
            return interned(paragraph)
        }

        func closeRun() {
            guard let range = openRun else { return }
            openRun = nil
            let current = result.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle ?? NSParagraphStyle()
            let spaced = current.mutableCopy() as! NSMutableParagraphStyle
            spaced.paragraphSpacing = gap
            result.addAttribute(.paragraphStyle, value: interned(spaced), range: range)
        }

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            closeRun()
            let paragraph = NSMutableAttributedString(attributedString: renderInline(paragraphBuffer, baseFont: baseFont, textColor: textColor))
            paragraph.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
            paragraph.addAttribute(.paragraphStyle, value: style { $0.paragraphSpacing = gap }, range: NSRange(location: 0, length: paragraph.length))
            result.append(paragraph)
            paragraphBuffer = ""
        }

        /// One panel: its lines indented inside it, room above and below for its padding.
        func flushCodeBlock() {
            guard !codeBlockLines.isEmpty else { return }
            closeRun()
            let pad: CGFloat = 8
            let block = NSMutableAttributedString()
            for (index, line) in codeBlockLines.enumerated() {
                let first = index == 0, last = index == codeBlockLines.count - 1
                let paragraph = style {
                    $0.lineHeightMultiple = 1.05
                    $0.firstLineHeadIndent = 10
                    $0.headIndent = 10
                    $0.tailIndent = -10
                    $0.lineBreakMode = .byCharWrapping
                    $0.paragraphSpacingBefore = first ? pad : 0
                    $0.paragraphSpacing = last ? gap + pad : 0
                }
                block.append(NSAttributedString(string: line + "\n", attributes: [.font: codeFont(), .foregroundColor: textColor, .paragraphStyle: paragraph]))
            }
            block.addAttribute(codeBlockKey, value: true, range: NSRange(location: 0, length: block.length - 1))
            result.append(block)
            codeBlockLines = []
        }

        for line in lines {
            if line.hasPrefix("```") {
                if inCodeBlock { flushCodeBlock() } else { flushParagraph() }
                inCodeBlock.toggle()
                continue
            }
            if inCodeBlock { codeBlockLines.append(line); continue }
            if line.isEmpty { flushParagraph(); continue }

            if let (level, text) = matchHeader(line) {
                flushParagraph()
                closeRun()
                // Sized for a message, not a document: a reply's # was 28 pt. Semibold, scaled
                // with the text setting (audit 29.3).
                let size = baseFont.pointSize + [6, 4, 2, 1, 0, 0][min(level - 1, 5)]
                let font = DS.Text.custom(size, weight: .semibold)
                let header = NSMutableAttributedString(attributedString: renderInline(text, baseFont: font, textColor: textColor))
                header.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                header.addAttribute(anchorSlugKey, value: anchorSlug(for: text), range: NSRange(location: 0, length: header.length - 1))
                header.addAttribute(.paragraphStyle, value: style {
                    $0.paragraphSpacingBefore = result.length == 0 && startsMessage ? 0 : gap / 2
                    $0.paragraphSpacing = gap * 0.6
                }, range: NSRange(location: 0, length: header.length))
                result.append(header)
                continue
            }
            if let (marker, itemText) = matchListItem(line) {
                flushParagraph()
                // Hanging indent: wrapped lines align under the item's *text*, not under the
                // bullet/number — without this, any list item long enough to wrap collapsed
                // back to the left margin and stopped reading as a list at all.
                // Quieter than the words: the system's secondary label, which follows dark mode (a
                // label colour with alpha resolved once, and went dark on dark).
                let markerColor = textColor == .labelColor ? NSColor.secondaryLabelColor : textColor.withAlphaComponent(0.7)
                let markerString = NSAttributedString(string: marker, attributes: [.font: baseFont, .foregroundColor: markerColor])
                let paragraph = style {
                    $0.firstLineHeadIndent = 2
                    $0.headIndent = 2 + ceil(markerString.size().width)
                    $0.paragraphSpacing = 3
                }
                let item = NSMutableAttributedString(attributedString: markerString)
                item.append(renderInline(itemText, baseFont: baseFont, textColor: textColor))
                item.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
                item.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: item.length))
                openRun = NSRange(location: result.length, length: item.length)
                result.append(item)
                continue
            }
            if line.hasPrefix(">") {
                flushParagraph()
                let text = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                let markerString = NSAttributedString(string: "\u{258E} ", attributes: [.font: baseFont, .foregroundColor: NSColor.systemGray])
                let paragraph = style {
                    $0.firstLineHeadIndent = 0
                    $0.headIndent = ceil(markerString.size().width)
                    $0.paragraphSpacing = 2
                }
                let quote = NSMutableAttributedString(attributedString: markerString)
                quote.append(renderInline(text, baseFont: baseFont, textColor: textColor.withAlphaComponent(0.75)))
                quote.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
                quote.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: quote.length))
                openRun = NSRange(location: result.length, length: quote.length)
                result.append(quote)
                continue
            }
            closeRun()
            paragraphBuffer += (paragraphBuffer.isEmpty ? "" : " ") + line
        }
        flushParagraph()
        flushCodeBlock()
        // A list or quote that ends the text keeps its gap, so text rendered in blocks (a
        // streamed reply) spaces them as the whole would.
        closeRun()
        return result
    }

    /// Where the finished blocks of `markdown` end, as a UTF-8 offset at or after `from` (itself
    /// such an end, or 0): just past the last blank line outside a code fence, or past a fence's
    /// closing line. What lies before it can't change as more text arrives; a streamed reply
    /// renders it once and re-renders only what follows (SIDE_RFC_AGENT_STAGE_POLISH.md, step 2).
    static func finishedBlocksEnd(in markdown: String, from: Int = 0) -> Int {
        let bytes = markdown.utf8
        var end = from
        var inFence = false
        var lineStart = bytes.index(bytes.startIndex, offsetBy: from)
        var offset = from
        var index = lineStart
        while index < bytes.endIndex {
            let byte = bytes[index]
            index = bytes.index(after: index)
            offset += 1
            guard byte == UInt8(ascii: "\n") else { continue }
            // A whole line, newline included, from lineStart to index.
            let line = bytes[lineStart..<index]
            if line.starts(with: "```".utf8) {
                if inFence { end = offset }
                inFence.toggle()
            } else if !inFence, line.allSatisfy({ $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }) {
                end = offset
            }
            lineStart = index
        }
        return end
    }

    /// `- `/`* ` bullets and `1. `-style ordered items, returned as (rendered marker prefix,
    /// remaining item text). Ordered items keep their own number rather than being renumbered —
    /// this is a renderer, not a formatter.
    private static func matchListItem(_ line: String) -> (marker: String, text: String)? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") {
            return ("\u{2022}  ", String(line.dropFirst(2)))
        }
        var index = line.startIndex
        var digits = 0
        while index < line.endIndex, line[index].isNumber, digits < 4 {
            digits += 1
            index = line.index(after: index)
        }
        guard digits > 0, index < line.endIndex, line[index] == "." else { return nil }
        let afterDot = line.index(after: index)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return ("\(line[line.startIndex..<index]).  ", String(line[line.index(after: afterDot)...]))
    }

    private static func matchHeader(_ line: String) -> (Int, String)? {
        var level = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == "#", level < 6 {
            level += 1
            idx = line.index(after: idx)
        }
        guard level > 0, idx < line.endIndex, line[idx] == " " else { return nil }
        return (level, String(line[line.index(after: idx)...]))
    }

    /// Non-overlapping left-to-right scan for `**bold**`, `*italic*`, `` `code` `` and
    /// `[label](url)`, falling through to plain text for anything else — not a real parser,
    /// just enough to make prose read naturally.
    private static func renderInline(_ text: String, baseFont: NSFont, textColor: NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let chars = Array(text)
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: textColor]
        var i = 0
        while i < chars.count {
            if chars[i] == "`", let end = findMarker(chars, from: i + 1, marker: Array("`")) {
                let codeFont = NSFont.monospacedSystemFont(ofSize: baseFont.pointSize - 1, weight: .regular)
                // Room for the chip drawn around it: kerning after the character before it and
                // after its own last character, so the words either side don't touch it.
                let chipRoom: CGFloat = 3
                if result.length > 0 { result.addAttribute(.kern, value: chipRoom, range: NSRange(location: result.length - 1, length: 1)) }
                let code = NSMutableAttributedString(string: String(chars[(i + 1)..<end]), attributes: [
                    .font: codeFont, .foregroundColor: textColor, inlineCodeKey: true
                ])
                if code.length > 0 { code.addAttribute(.kern, value: chipRoom, range: NSRange(location: code.length - 1, length: 1)) }
                result.append(code)
                i = end + 1
                continue
            }
            if i + 1 < chars.count, chars[i] == "*", chars[i + 1] == "*", let end = findMarker(chars, from: i + 2, marker: Array("**")) {
                let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
                result.append(NSAttributedString(string: String(chars[(i + 2)..<end]), attributes: [.font: boldFont, .foregroundColor: textColor]))
                i = end + 2
                continue
            }
            if chars[i] == "*", let end = findMarker(chars, from: i + 1, marker: Array("*")) {
                let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
                result.append(NSAttributedString(string: String(chars[(i + 1)..<end]), attributes: [.font: italicFont, .foregroundColor: textColor]))
                i = end + 1
                continue
            }
            if chars[i] == "[", let closeBracket = findChar(chars, from: i + 1, char: "]"),
               closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
               let closeParen = findChar(chars, from: closeBracket + 2, char: ")") {
                let label = String(chars[(i + 1)..<closeBracket])
                let urlString = String(chars[(closeBracket + 2)..<closeParen])
                var linkAttrs = baseAttrs
                linkAttrs[.foregroundColor] = NSColor.linkColor
                linkAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                if urlString.hasPrefix("#") {
                    // In-document fragment — never a web URL. Rendered under a custom scheme so
                    // the preview's link delegate scrolls to the matching header (see
                    // `anchorSlugKey`) instead of the OS trying to open "#section" externally.
                    linkAttrs[.link] = URL(string: "\(anchorScheme):\(anchorSlug(for: String(urlString.dropFirst())))") as Any
                } else if let url = URL(string: urlString) {
                    linkAttrs[.link] = url
                }
                result.append(NSAttributedString(string: label, attributes: linkAttrs))
                i = closeParen + 1
                continue
            }
            result.append(NSAttributedString(string: String(chars[i]), attributes: baseAttrs))
            i += 1
        }
        return result
    }

    private static func findMarker(_ chars: [Character], from start: Int, marker: [Character]) -> Int? {
        var i = start
        while i + marker.count <= chars.count {
            if Array(chars[i..<(i + marker.count)]) == marker { return i }
            i += 1
        }
        return nil
    }

    private static func findChar(_ chars: [Character], from start: Int, char: Character) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == char { return i }
            i += 1
        }
        return nil
    }
}

/// A text view for `MarkdownRenderer`'s output: draws each code block as one rounded panel the
/// width of the text, and inline code as a rounded chip, behind the text. A background colour
/// per character drew a ragged band behind each code line (the owner, 2026-12-02).
final class MarkdownTextView: NSTextView {
    /// TextKit 1: the panels are measured from its line fragments.
    convenience init() {
        self.init(usingTextLayoutManager: false)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let tint = (storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) ?? .labelColor
        let all = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(MarkdownRenderer.codeBlockKey, in: all) { value, range, _ in
            guard value != nil else { return }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var top = CGFloat.greatestFiniteMagnitude, bottom: CGFloat = 0
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                top = min(top, used.minY)
                bottom = max(bottom, used.maxY)
            }
            guard top < bottom else { return }
            let panel = NSRect(x: origin.x, y: origin.y + top - 6, width: textContainer.size.width, height: bottom - top + 12)
            guard panel.intersects(rect) else { return }
            tint.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: panel, xRadius: 8, yRadius: 8).fill()
        }
        storage.enumerateAttribute(MarkdownRenderer.inlineCodeKey, in: all) { value, range, _ in
            guard value != nil else { return }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer) { box, _ in
                // The last character's kerning is room after the chip, not part of it.
                var chip = box.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -2.5, dy: 0.5)
                chip.size.width -= 3
                tint.withAlphaComponent(0.09).setFill()
                NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()
            }
        }
    }
}
