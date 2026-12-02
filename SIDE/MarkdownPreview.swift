import AlloyCore
import AlloyRender
import AlloySyntax
import AppKit
import SideAgents
import SwiftMath

/// Make's Markdown preview: a document to read, not a rendering of the source. CommonMark
/// parsed by Foundation (`AttributedString(markdown:)`, so nesting, emphasis, tables and rules
/// are right), set in the reading font on a centered column, with code blocks as cards colored
/// by Alloy's highlighter, inline code as chips, and quotes with a bar.
///
/// `MarkdownRenderer` stays for Think's bubbles and Instruct's notes, which are chat text.
enum MarkdownPreview {
    struct Style {
        var bodySize: CGFloat
        var textColor: NSColor
        var dark: Bool

        /// Reading text a little larger than code: 16 pt at the editor's standard 14.
        static func current(dark: Bool) -> Style {
            Style(bodySize: (DS.Text.CodeSize.editor * 1.15).rounded(), textColor: .labelColor, dark: dark)
        }
        var body: NSFont { DS.Text.Fonts.font(.reading, size: bodySize) }
        var code: NSFont { DS.Text.Fonts.font(.editor, size: (bodySize * 0.84).rounded()) }
        func heading(_ level: Int) -> NSFont {
            let scale: [CGFloat] = [1.75, 1.4, 1.2, 1.05, 1, 0.92]
            let font = DS.Text.Fonts.font(.reading, size: (bodySize * scale[min(level, 6) - 1]).rounded(), weight: .semibold)
            return NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        }
        /// The widest the text column gets: a comfortable measure for prose.
        var columnWidth: CGFloat { (bodySize * 45).rounded() }
    }

    // What the layout manager draws behind text.
    static let codeBlockKey = NSAttributedString.Key("SidePreviewCodeBlock")
    static let inlineCodeKey = NSAttributedString.Key("SidePreviewInlineCode")
    static let quoteKey = NSAttributedString.Key("SidePreviewQuote")
    static let ruleKey = NSAttributedString.Key("SidePreviewRule")

    /// The indent a code block's card starts at (its text sits `codePadding` inside).
    static let codeCardIndentKey = NSAttributedString.Key("SidePreviewCodeCardIndent")
    static let codePadding: CGFloat = 16
    static let listIndent: CGFloat = 26
    static let quoteIndent: CGFloat = 20

    // MARK: Pictures

    /// A remote picture loads only when asked (as in the editor's live mode): Side contacts no
    /// server the person didn't. Its placeholder links here.
    static let loadImageScheme = "side-load-image"
    /// Remote pictures loaded this session, by address.
    @MainActor static var remoteImages: [URL: NSImage] = [:]

    /// Marks a picture's attachment, so its paragraph can be as tall as it is.
    static let pictureKey = NSAttributedString.Key("SidePreviewPicture")

    /// An `<img>` tag's picture: where it is, its words, the width asked for, and the link a
    /// linked badge wraps it in.
    struct HTMLPicture: Equatable {
        var source: String
        var alt: String
        var width: CGFloat?
        var link: String?
    }

    private static let imageTag = try! NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive])
    private static let tagAttribute = try! NSRegularExpression(pattern: #"([a-zA-Z-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let anyTag = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    /// A block of HTML's pictures and headings, in order.
    static let htmlPieces = try! NSRegularExpression(pattern: #"<h([1-6])\b[^>]*>([\s\S]*?)</h\1\s*>|<img\b[^>]*>"#, options: [.caseInsensitive])

    /// The pictures in a piece of HTML, in order. READMEs draw their logos and badges with
    /// `<img>`, which the Markdown parser hands over as raw HTML (the owner, 2026-11-06).
    static func htmlPictures(in html: String) -> [HTMLPicture] {
        let ns = html as NSString
        return imageTag.matches(in: html, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let tag = ns.substring(with: match.range)
            let tagNS = tag as NSString
            var attributes: [String: String] = [:]
            for found in tagAttribute.matches(in: tag, range: NSRange(location: 0, length: tagNS.length)) {
                let value = (2...4).lazy.map { found.range(at: $0) }.first { $0.location != NSNotFound }.map { tagNS.substring(with: $0) } ?? ""
                attributes[tagNS.substring(with: found.range(at: 1)).lowercased()] = value
            }
            guard let source = attributes["src"], !source.isEmpty else { return nil }
            let width = attributes["width"].flatMap { Double($0.replacingOccurrences(of: "px", with: "")) }.map { CGFloat($0) }
            return HTMLPicture(source: source, alt: attributes["alt"] ?? "", width: width, link: attributes["data-side-link"])
        }
    }

    /// A block of HTML's own words, its tags taken out: `<h1>Side</h1>` is "Side".
    static func htmlText(_ html: String) -> String {
        let stripped = anyTag.stringByReplacingMatches(in: html, range: NSRange(location: 0, length: (html as NSString).length), withTemplate: " ")
        let decoded = stripped.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&quot;", with: "\"")
        return decoded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let linkedImage = try! NSRegularExpression(pattern: #"\[!\[([^\]]*)\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)"#)

    /// `[![alt](picture)](link)`, a badge, as an `<img>` carrying its link: the parser drops a
    /// picture inside a link and keeps only its words. Never inside a code fence.
    static func linkedImagesAsHTML(_ markdown: String) -> String {
        guard markdown.contains("[![") else { return markdown }
        var inFence = false
        return markdown.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inFence.toggle(); return line }
            guard !inFence, line.contains("[![") else { return line }
            func escaped(_ text: String) -> String { text.replacingOccurrences(of: "\"", with: "&quot;") }
            let ns = line as NSString
            var result = line
            for match in linkedImage.matches(in: line, range: NSRange(location: 0, length: ns.length)).reversed() {
                let alt = ns.substring(with: match.range(at: 1)), source = ns.substring(with: match.range(at: 2)), link = ns.substring(with: match.range(at: 3))
                let tag = "<img src=\"\(escaped(source))\" alt=\"\(escaped(alt))\" data-side-link=\"\(escaped(link))\">"
                result = (result as NSString).replacingCharacters(in: match.range, with: tag)
            }
            return result
        }.joined(separator: "\n")
    }

    /// A picture's file or address: relative paths are the Markdown file's folder's.
    static func resolve(_ image: URL, folder: URL?) -> URL? {
        if let scheme = image.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) { return image }
        let path = image.relativeString.removingPercentEncoding ?? image.relativeString
        if path.hasPrefix("/") { return sitePath(path, folder: folder) ?? URL(fileURLWithPath: path) }
        // Appended, not `relativeTo:`: a folder URL without a trailing slash resolves against its parent.
        return folder.map { $0.appendingPathComponent(path).standardizedFileURL }
    }

    /// A path from a website's root (`/blog/images/side.png`) when no such file is on disk: the
    /// site's, under `static/` (SvelteKit, Hugo), `public/` (Next, Astro, Vite) or the folder
    /// itself, looked for in the Markdown file's folder and those above it (the owner,
    /// 2026-12-01: a blog post's picture showed nothing).
    static func sitePath(_ path: String, folder: URL?) -> URL? {
        let manager = FileManager.default
        if manager.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        guard var dir = folder?.standardizedFileURL else { return nil }
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        for _ in 0..<10 {
            for root in ["static", "public", ""] {
                let candidate = (root.isEmpty ? dir : dir.appendingPathComponent(root)).appendingPathComponent(String(path.dropFirst()))
                if manager.fileExists(atPath: candidate.path) { return candidate }
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path || dir.path == home { break }
            dir = parent
        }
        return nil
    }

    @MainActor static func render(_ markdown: String, style: Style, folder: URL? = nil) -> NSAttributedString {
        // Front matter isn't Markdown: the parser read it as a rule and run-on text. It's split
        // off and shown as a card of properties instead (2026-10-23, the owner).
        let front = frontMatter(markdown)
        // Math out first: Markdown would read its _ and * as emphasis. Each formula leaves a
        // marker, typeset back in once the rest is set.
        let (markdown, formulas) = extractMath(linkedImagesAsHTML(front?.body ?? markdown))
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: true, interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return NSAttributedString(string: markdown, attributes: [.font: style.body, .foregroundColor: style.textColor])
        }
        var builder = Builder(style: style)
        builder.folder = folder
        if let front, !front.properties.isEmpty { builder.addProperties(front.properties) }
        for run in parsed.runs {
            builder.add(String(parsed[run.range].characters), intent: run.presentationIntent,
                        inline: run.inlinePresentationIntent ?? [], link: run.link, image: run.imageURL)
        }
        return openedClear(of: typesetMath(formulas, in: builder.finish(), style: style))
    }

    // MARK: Math

    struct Formula: Equatable {
        var latex: String
        var display: Bool
    }

    private static let inlineOpen: Character = "\u{E000}", inlineClose: Character = "\u{E001}"
    private static let displayOpen: Character = "\u{E002}", displayClose: Character = "\u{E003}"

    /// `$…$` and `\(…\)` inline, `$$…$$` and `\[…\]` displayed, each replaced by a marker; never
    /// inside code. An inline `$` opens only before a non-space and closes only after one, and
    /// not before a digit, so prices stay text ("$5 and $10"); `\$` is a dollar.
    static func extractMath(_ markdown: String) -> (String, [Formula]) {
        let chars = Array(markdown)
        var out = "", formulas: [Formula] = []
        var i = 0, inFence = false, atLineStart = true
        func marker(_ formula: Formula) -> String {
            formulas.append(formula)
            let index = String(formulas.count - 1)
            return formula.display ? "\n\n\(displayOpen)\(index)\(displayClose)\n\n" : "\(inlineOpen)\(index)\(inlineClose)"
        }
        /// Where `close` next appears from `start` (before a blank line when `multiline`), or nil.
        func find(_ close: String, from start: Int, multiline: Bool) -> Int? {
            let target = Array(close)
            var j = start
            while j + target.count <= chars.count {
                if chars[j] == "\n" {
                    if !multiline { return nil }
                    if j + 1 < chars.count, chars[j + 1] == "\n" { return nil }
                }
                if chars[j] == "\\", target[0] != "\\" { j += 2; continue }
                if Array(chars[j..<(j + target.count)]) == target { return j }
                j += 1
            }
            return nil
        }
        while i < chars.count {
            let c = chars[i]
            if atLineStart {
                let rest = String(chars[i..<min(chars.count, i + 200)]).drop { $0 == " " }
                if rest.hasPrefix("```") || rest.hasPrefix("~~~") { inFence.toggle() }
            }
            if inFence || c == "\n" {
                out.append(c)
                atLineStart = c == "\n"
                i += 1
                continue
            }
            atLineStart = false
            // Inline code: through its closing run of backticks, untouched.
            if c == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                let fence = String(repeating: "`", count: run)
                if let end = find(fence, from: i + run, multiline: true) {
                    out += String(chars[i..<(end + run)])
                    i = end + run
                } else {
                    out += fence
                    i += run
                }
                continue
            }
            if c == "\\", i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "$" { out += "\\$"; i += 2; continue }
                if next == "(" || next == "[", let end = find(next == "(" ? "\\)" : "\\]", from: i + 2, multiline: next == "[") {
                    let latex = String(chars[(i + 2)..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !latex.isEmpty {
                        out += marker(Formula(latex: latex, display: next == "["))
                        i = end + 2
                        continue
                    }
                }
                out.append(c); out.append(next)
                i += 2
                continue
            }
            if c == "$" {
                if i + 1 < chars.count, chars[i + 1] == "$", let end = find("$$", from: i + 2, multiline: true) {
                    let latex = String(chars[(i + 2)..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !latex.isEmpty {
                        out += marker(Formula(latex: latex, display: true))
                        i = end + 2
                        continue
                    }
                }
                if i + 1 < chars.count, !chars[i + 1].isWhitespace, chars[i + 1] != "$" {
                    var j = i + 1
                    var end: Int?
                    while j < chars.count, chars[j] != "\n" {
                        if chars[j] == "\\" { j += 2; continue }
                        if chars[j] == "$" {
                            let after = j + 1 < chars.count ? chars[j + 1] : " "
                            if !chars[j - 1].isWhitespace, !after.isNumber { end = j }
                            break
                        }
                        j += 1
                    }
                    if let end {
                        out += marker(Formula(latex: String(chars[(i + 1)..<end]), display: false))
                        i = end + 1
                        continue
                    }
                }
            }
            out.append(c)
            i += 1
        }
        return (out, formulas)
    }

    /// A typeset formula, kept: a preview sets its text again on every edit.
    private final class Typeset {
        let image: NSImage
        let descent: CGFloat
        init(image: NSImage, descent: CGFloat) { self.image = image; self.descent = descent }
    }
    // NSCache is thread-safe.
    nonisolated(unsafe) private static let typesetCache: NSCache<NSString, Typeset> = { let cache = NSCache<NSString, Typeset>(); cache.countLimit = 500; return cache }()

    /// The markers replaced by their formulas, typeset in Latin Modern at the text's size and
    /// color; a displayed one centered on its own line. One SwiftMath can't read stays as its
    /// source, as code, with the reason on hover.
    static func typesetMath(_ formulas: [Formula], in rendered: NSAttributedString, style: Style) -> NSAttributedString {
        guard !formulas.isEmpty else { return rendered }
        let out = NSMutableAttributedString(attributedString: rendered)
        var color = NSColor.black
        NSAppearance(named: style.dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            color = style.textColor.usingColorSpace(.sRGB) ?? color
        }
        let pattern = try! NSRegularExpression(pattern: "[\u{E000}\u{E002}](\\d+)[\u{E001}\u{E003}]")
        let matches = pattern.matches(in: out.string, range: NSRange(location: 0, length: out.length))
        for match in matches.reversed() {
            guard let index = Int((out.string as NSString).substring(with: match.range(at: 1))), formulas.indices.contains(index) else { continue }
            let formula = formulas[index]
            var attributes = out.attributes(at: match.range.location, effectiveRange: nil)
            attributes[.attachment] = nil
            let size = (formula.display ? style.bodySize * 1.15 : style.bodySize).rounded()
            let key = "\(formula.display)|\(size)|\(style.dark)|\(formula.latex)" as NSString
            var typeset = typesetCache.object(forKey: key)
            var problem: String?
            if typeset == nil {
                var image = MathImage(latex: formula.latex, fontSize: size, textColor: color, labelMode: formula.display ? .display : .text)
                let (error, rendered, layout) = image.asImage()
                if let rendered, error == nil {
                    rendered.accessibilityDescription = formula.latex
                    typeset = Typeset(image: rendered, descent: layout?.descent ?? 0)
                    typesetCache.setObject(typeset!, forKey: key)
                } else {
                    problem = error?.localizedDescription ?? "This formula couldn't be typeset."
                }
            }
            let replacement: NSAttributedString
            if let typeset {
                let attachment = NSTextAttachment()
                attachment.image = typeset.image
                attachment.bounds = NSRect(x: 0, y: -typeset.descent, width: typeset.image.size.width, height: typeset.image.size.height)
                let piece = NSMutableAttributedString(attachment: attachment)
                piece.addAttributes(attributes.filter { $0.key == .paragraphStyle || $0.key == .link }, range: NSRange(location: 0, length: piece.length))
                replacement = piece
            } else {
                var code = attributes
                code[.font] = style.code
                code[inlineCodeKey] = true
                code[.toolTip] = problem
                let source = formula.display ? "$$\(formula.latex)$$" : "$\(formula.latex)$"
                replacement = NSAttributedString(string: source, attributes: code)
            }
            out.replaceCharacters(in: match.range, with: replacement)
            if formula.display {
                let paragraph = (out.string as NSString).paragraphRange(for: NSRange(location: match.range.location, length: 0))
                let centered = ((out.attribute(.paragraphStyle, at: match.range.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                centered.alignment = .center
                centered.paragraphSpacingBefore = max(centered.paragraphSpacingBefore, style.bodySize * 0.4)
                out.addAttribute(.paragraphStyle, value: centered, range: paragraph)
            }
        }
        return out
    }

    /// A card drawn around the document's first paragraph reaches above the text, where nothing
    /// is drawn, and lost its top corners (2026-10-23, the owner): the first paragraph gets no
    /// space before it. A short empty line ahead of the card gives it room.
    static func openedClear(of rendered: NSAttributedString) -> NSAttributedString {
        guard rendered.length > 0, rendered.attribute(codeBlockKey, at: 0, effectiveRange: nil) != nil else { return rendered }
        let spacer = NSMutableParagraphStyle()
        spacer.minimumLineHeight = codePadding
        spacer.maximumLineHeight = codePadding
        let out = NSMutableAttributedString(string: "\n", attributes: [.paragraphStyle: spacer, .font: DS.Text.caption()])
        out.append(rendered)
        return out
    }

    // MARK: Front matter

    struct Property: Equatable {
        var key: String
        var values: [String]
    }

    /// YAML front matter at the very top (`---` lines around it), read as simple properties:
    /// `key: value`, `key: [a, b]`, and `key:` followed by `- item` lines. Anything fancier keeps
    /// its text as the value. Nil when the document doesn't start with front matter.
    static func frontMatter(_ markdown: String) -> (properties: [Property], body: String)? {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.indices.dropFirst().first(where: { ["---", "..."].contains(lines[$0].trimmingCharacters(in: .whitespaces)) }) else { return nil }
        func unquoted(_ text: String) -> String {
            let text = text.trimmingCharacters(in: .whitespaces)
            guard text.count >= 2, let first = text.first, let last = text.last, first == last, first == "\"" || first == "'" else { return text }
            return String(text.dropFirst().dropLast())
        }
        var properties: [Property] = []
        for line in lines[1..<end] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("- "), !properties.isEmpty {
                properties[properties.count - 1].values.append(unquoted(String(trimmed.dropFirst(2))))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("["), value.hasSuffix("]") {
                let items = value.dropFirst().dropLast().split(separator: ",").map { unquoted(String($0)) }.filter { !$0.isEmpty }
                properties.append(Property(key: key, values: items))
            } else {
                properties.append(Property(key: key, values: value.isEmpty ? [] : [unquoted(value)]))
            }
        }
        return (properties, lines[(end + 1)...].joined(separator: "\n"))
    }

    // MARK: Building

    @MainActor private struct Builder {
        let style: Style
        let out = NSMutableAttributedString()
        private var block: Int?
        private var paragraph = NSParagraphStyle.default
        private var seenItems: Set<Int> = []
        private var itemsInList: [Int: Int] = [:]
        private var codeText = ""
        private var code: (identity: Int, language: String?, indent: CGFloat)?
        private var table: (identity: Int, rows: [[NSAttributedString]], header: Int?, indent: CGFloat)?
        private var cell: (row: Int, column: Int)?
        private var nextCodeBlock = 0
        /// Where the heading being built starts: its anchor slug is its whole text, set when it ends.
        private var headingStart: Int?
        private var previousWasList = false
        /// Where the block being built starts in `out`.
        private var blockStart = 0
        /// Raw HTML blocks have no identity of their own; each gets one of these, counting down.
        private var nextHTMLBlock = -2

        /// The Markdown file's folder, for pictures at relative paths.
        var folder: URL?

        init(style: Style) { self.style = style }

        /// The front matter as a card: each key in a quiet column, its value beside it, a list's
        /// items (tags) as chips.
        mutating func addProperties(_ properties: [Property]) {
            let size = (style.bodySize * 0.86).rounded()
            let valueFont = DS.Text.Fonts.font(.reading, size: size)
            let keyFont = DS.Text.Fonts.font(.reading, size: (size * 0.92).rounded(), weight: .medium)
            let padding = MarkdownPreview.codePadding
            let keyColumn = (size * 7.5).rounded()
            for (index, property) in properties.enumerated() {
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = padding
                p.headIndent = padding + keyColumn
                p.tailIndent = -padding
                p.tabStops = [NSTextTab(textAlignment: .left, location: padding + keyColumn)]
                p.lineHeightMultiple = 1.35
                p.paragraphSpacingBefore = index == 0 ? padding : 0
                p.paragraphSpacing = index == properties.count - 1 ? (style.bodySize * 1.2 + padding).rounded() : 2
                let card: [NSAttributedString.Key: Any] = [.paragraphStyle: p, MarkdownPreview.codeBlockKey: -1, MarkdownPreview.codeCardIndentKey: CGFloat(0)]
                let line = NSMutableAttributedString(string: property.key + "\t", attributes: card.merging([.font: keyFont, .foregroundColor: NSColor.secondaryLabelColor]) { $1 })
                if property.values.count > 1 || property.key.lowercased() == "tags" {
                    for (position, value) in property.values.enumerated() {
                        if position > 0 { line.append(NSAttributedString(string: "  ", attributes: card.merging([.font: valueFont]) { $1 })) }
                        line.append(NSAttributedString(string: value.replacingOccurrences(of: " ", with: "\u{00A0}"), attributes: card.merging([
                            .font: valueFont, .foregroundColor: style.textColor, MarkdownPreview.inlineCodeKey: true,
                        ]) { $1 }))
                    }
                } else {
                    line.append(NSAttributedString(string: property.values.first ?? "", attributes: card.merging([.font: valueFont, .foregroundColor: style.textColor]) { $1 }))
                }
                line.append(NSAttributedString(string: "\n", attributes: card.merging([.font: valueFont]) { $1 }))
                out.append(line)
            }
            paragraph = (out.attribute(.paragraphStyle, at: out.length - 1, effectiveRange: nil) as? NSParagraphStyle) ?? paragraph
        }

        mutating func add(_ text: String, intent: PresentationIntent?, inline: InlinePresentationIntent, link: URL?, image: URL?) {
            let components = intent?.components ?? []
            let kinds = components.map(\.kind)

            // A code block collects its text and is set when it ends.
            if let first = components.first, case .codeBlock(let language) = first.kind {
                if code?.identity != first.identity {
                    flushCode()
                    flushTable()
                    endBlock()
                    code = (first.identity, language, indent(for: kinds))
                    block = first.identity
                }
                codeText += text
                return
            }
            flushCode()

            // A table collects its cells and is set when it ends.
            if let tableIndex = kinds.firstIndex(where: { if case .table = $0 { return true }; return false }) {
                let tableIdentity = components[tableIndex].identity
                if table?.identity != tableIdentity {
                    flushTable()
                    endBlock()
                    table = (tableIdentity, [], nil, indent(for: Array(kinds[(tableIndex + 1)...])))
                    block = tableIdentity
                }
                var row = 0, column = 0, isHeader = false
                for kind in kinds {
                    switch kind {
                    case .tableCell(let c): column = c
                    case .tableRow(let r): row = r
                    case .tableHeaderRow: isHeader = true; row = 0
                    default: break
                    }
                }
                // Body rows count from 1 after a header; empty rows are dropped when it's set.
                let rowIndex = isHeader ? 0 : row
                if isHeader { table?.header = 0 }
                while (table?.rows.count ?? 0) <= rowIndex { table?.rows.append([]) }
                while (table?.rows[rowIndex].count ?? 0) <= column { table?.rows[rowIndex].append(NSAttributedString()) }
                let piece = inlineText(text, font: isHeader ? NSFontManager.shared.convert(style.body, toHaveTrait: .boldFontMask) : style.body,
                                       color: style.textColor, inline: inline, link: link, image: image)
                let existing = NSMutableAttributedString(attributedString: table!.rows[rowIndex][column])
                existing.append(piece)
                table?.rows[rowIndex][column] = existing
                return
            }
            flushTable()

            if inline.contains(.blockHTML) {
                addHTMLBlock(text, components: components)
                return
            }

            let identity = components.first?.identity ?? -1
            if identity != block {
                endBlock()
                block = identity
                startBlock(components)
            }

            if kinds.contains(where: { if case .thematicBreak = $0 { return true }; return false }) {
                out.append(NSAttributedString(string: "\u{00A0}", attributes: [.font: style.body, .paragraphStyle: paragraph, MarkdownPreview.ruleKey: true]))
                return
            }
            var font = style.body
            var color = style.textColor
            var extra: [NSAttributedString.Key: Any] = [:]
            if let first = components.first, case .header(let level) = first.kind {
                font = style.heading(level)
            }
            if kinds.contains(where: { if case .blockQuote = $0 { return true }; return false }) {
                color = .secondaryLabelColor
                if let quote = components.first(where: { if case .blockQuote = $0.kind { return true }; return false }) {
                    extra[MarkdownPreview.quoteKey] = quote.identity
                }
            }
            if inline.contains(.inlineHTML) {
                // A tag inside a paragraph: its picture, a line break for <br>, else nothing (its
                // words are the runs around it).
                let pictures = MarkdownPreview.htmlPictures(in: text)
                let piece = NSMutableAttributedString()
                for (index, picture) in pictures.enumerated() {
                    if index > 0 { piece.append(NSAttributedString(string: " ", attributes: [.font: font])) }
                    piece.append(htmlPicture(picture, font: font, color: color))
                }
                if pictures.isEmpty, text.range(of: #"^<br\s*/?>$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    piece.append(NSAttributedString(string: "\u{2028}", attributes: [.font: font]))
                }
                guard piece.length > 0 else { return }
                piece.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: piece.length))
                out.append(piece)
                return
            }
            // Soft line breaks inside a paragraph read as spaces.
            let piece = NSMutableAttributedString(attributedString: inlineText(text.replacingOccurrences(of: "\n", with: " "), font: font, color: color, inline: inline, link: link, image: image))
            let range = NSRange(location: 0, length: piece.length)
            piece.addAttribute(.paragraphStyle, value: paragraph, range: range)
            for (key, value) in extra { piece.addAttribute(key, value: value, range: range) }
            out.append(piece)
        }

        /// A block of raw HTML, as READMEs head themselves: its pictures in a row and its words,
        /// centred when it asks to be. Other tags aren't drawn; their words are.
        private mutating func addHTMLBlock(_ html: String, components: [PresentationIntent.IntentType]) {
            let pictures = MarkdownPreview.htmlPictures(in: html)
            let words = MarkdownPreview.htmlText(html)
            guard !pictures.isEmpty || !words.isEmpty else { return }
            endBlock()
            block = nextHTMLBlock
            nextHTMLBlock -= 1
            startBlock(components)
            let centered = html.range(of: #"align\s*=\s*["']?center"#, options: [.regularExpression, .caseInsensitive]) != nil
            if centered, let p = paragraph.mutableCopy() as? NSMutableParagraphStyle {
                p.alignment = .center
                paragraph = p
            }
            // In order: pictures side by side, a heading or a run of words each on its own line.
            // (The parser hands several HTML blocks over as one run: a logo, then a title.)
            let piece = NSMutableAttributedString()
            var lastWasPicture = false
            func newLine() {
                if piece.length > 0 { piece.append(NSAttributedString(string: "\u{2028}", attributes: [.font: style.body])) }
            }
            func addWords(_ fragment: String, font: NSFont) {
                let text = MarkdownPreview.htmlText(fragment)
                guard !text.isEmpty else { return }
                newLine()
                piece.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: style.textColor]))
                lastWasPicture = false
            }
            let ns = html as NSString
            var cursor = 0
            for match in MarkdownPreview.htmlPieces.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                addWords(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), font: style.body)
                cursor = match.range.location + match.range.length
                if match.range(at: 1).location != NSNotFound, let level = Int(ns.substring(with: match.range(at: 1))) {
                    // `<h1 align="center">Side</h1>`, as a README titles itself, is a heading.
                    addWords(ns.substring(with: match.range(at: 2)), font: style.heading(level))
                } else if let picture = MarkdownPreview.htmlPictures(in: ns.substring(with: match.range)).first {
                    if lastWasPicture { piece.append(NSAttributedString(string: " ", attributes: [.font: style.body])) } else { newLine() }
                    piece.append(htmlPicture(picture, font: style.body, color: style.textColor))
                    lastWasPicture = true
                }
            }
            addWords(ns.substring(from: cursor), font: style.body)
            piece.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: piece.length))
            out.append(piece)
        }

        /// One `<img>`: drawn as a Markdown picture is (local now, remote on a click), linked
        /// when a badge's link wraps it.
        private func htmlPicture(_ picture: MarkdownPreview.HTMLPicture, font: NSFont, color: NSColor) -> NSAttributedString {
            let source = picture.source.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? picture.source
            return inlineText(picture.alt, font: font, color: color, inline: [], link: picture.link.flatMap { URL(string: $0) },
                              image: URL(string: source), imageWidth: picture.width)
        }

        /// The indent from enclosing lists and quotes.
        private func indent(for kinds: [PresentationIntent.Kind]) -> CGFloat {
            var indent: CGFloat = 0
            for kind in kinds {
                switch kind {
                case .orderedList, .unorderedList: indent += MarkdownPreview.listIndent
                case .blockQuote: indent += MarkdownPreview.quoteIndent
                default: break
                }
            }
            return indent
        }

        private mutating func startBlock(_ components: [PresentationIntent.IntentType]) {
            blockStart = out.length
            let kinds = components.map(\.kind)
            let indent = indent(for: kinds)
            let body = style.bodySize
            let p = NSMutableParagraphStyle()
            p.lineHeightMultiple = 1.3
            // Pinned, so a glyph from a fallback font (⌘, an emoji) can't make its line taller
            // than the rest (the visual audit, 2026-11-04).
            let natural = NSLayoutManager().defaultLineHeight(for: style.body)
            p.minimumLineHeight = (natural * 1.3).rounded()
            p.maximumLineHeight = (natural * 1.3).rounded()
            p.paragraphSpacing = (body * 0.75).rounded()
            p.firstLineHeadIndent = indent
            p.headIndent = indent
            if let first = components.first, case .header(let level) = first.kind {
                p.minimumLineHeight = 0
                p.maximumLineHeight = 0
                p.lineHeightMultiple = 1.15
                p.paragraphSpacingBefore = level <= 2 ? (body * 1.3).rounded() : (body * 0.9).rounded()
                p.paragraphSpacing = (body * 0.45).rounded()
            }
            // A list item's first paragraph carries its marker, hanging in the indent.
            var marker: String?
            if let item = components.first(where: { if case .listItem = $0.kind { return true }; return false }),
               case .listItem(let ordinal) = item.kind, !seenItems.contains(item.identity) {
                seenItems.insert(item.identity)
                let list = components.first { if case .orderedList = $0.kind { return true }; if case .unorderedList = $0.kind { return true }; return false }
                let depth = kinds.filter { if case .orderedList = $0 { return true }; if case .unorderedList = $0 { return true }; return false }.count
                if let list, case .orderedList = list.kind {
                    marker = "\(ordinal)."
                } else {
                    marker = ["•", "◦", "▪︎"][min(depth, 3) - 1]
                }
                p.firstLineHeadIndent = indent - MarkdownPreview.listIndent + 4
                p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                p.defaultTabInterval = MarkdownPreview.listIndent
                p.paragraphSpacing = (body * 0.3).rounded()
            } else if kinds.contains(where: { if case .listItem = $0 { return true }; return false }) {
                p.paragraphSpacing = (body * 0.3).rounded()
            }
            // The first block after a list (or a code card's own spacing aside) gets room above it,
            // since list items sit close together.
            let inList = kinds.contains { if case .listItem = $0 { return true }; return false }
            if previousWasList, !inList { p.paragraphSpacingBefore = max(p.paragraphSpacingBefore, (body * 0.5).rounded()) }
            previousWasList = inList
            paragraph = p
            if let first = components.first, case .header = first.kind { headingStart = out.length }
            if let marker {
                out.append(NSAttributedString(string: marker + "\t", attributes: [
                    .font: style.body, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: p,
                ]))
            }
        }

        private mutating func endBlock() {
            if let start = headingStart {
                headingStart = nil
                let range = NSRange(location: start, length: out.length - start)
                out.addAttribute(MarkdownRenderer.anchorSlugKey, value: MarkdownRenderer.anchorSlug(for: out.attributedSubstring(from: range).string), range: range)
            }
            guard block != nil, out.length > 0 else { return }
            out.append(NSAttributedString(string: "\n", attributes: [.font: style.body, .paragraphStyle: paragraph]))
            // A picture is as tall as it is: the pinned line height cut it down to one line.
            let range = NSRange(location: blockStart, length: out.length - blockStart)
            var hasPicture = false
            out.enumerateAttribute(MarkdownPreview.pictureKey, in: range) { value, _, stop in if value != nil { hasPicture = true; stop.pointee = true } }
            if hasPicture, let pinned = paragraph.mutableCopy() as? NSMutableParagraphStyle {
                pinned.minimumLineHeight = 0
                pinned.maximumLineHeight = 0
                pinned.lineHeightMultiple = 1
                out.addAttribute(.paragraphStyle, value: pinned, range: range)
            }
            block = nil
        }

        private func inlineText(_ text: String, font: NSFont, color: NSColor, inline: InlinePresentationIntent, link: URL?, image: URL?, imageWidth: CGFloat? = nil) -> NSAttributedString {
            var font = font
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            var text = text
            if inline.contains(.code) {
                font = NSFont(descriptor: style.code.fontDescriptor, size: (font.pointSize * 0.86).rounded()) ?? style.code
                attributes[MarkdownPreview.inlineCodeKey] = true
                // A short span keeps together, so its chip isn't split across a line break.
                if text.count <= 40 { text = text.replacingOccurrences(of: " ", with: "\u{00A0}") }
            }
            if inline.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link {
                if link.absoluteString.hasPrefix("#") {
                    attributes[.link] = URL(string: "\(MarkdownRenderer.anchorScheme):\(MarkdownRenderer.anchorSlug(for: String(link.absoluteString.dropFirst())))") as Any
                } else {
                    attributes[.link] = link
                }
            }
            if let image {
                if let picture = picture(image, alt: text, width: imageWidth) {
                    if let link = attributes[.link] { picture.addAttribute(.link, value: link, range: NSRange(location: 0, length: picture.length)) }
                    return picture
                }
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
                let alt = text.isEmpty ? "Image" : text
                if let url = MarkdownPreview.resolve(image, folder: folder), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                    // Loaded on a click, never by opening the file.
                    text = "\(alt) \u{00B7} Load from \(url.host ?? "the web")"
                    attributes[.link] = URL(string: "\(MarkdownPreview.loadImageScheme):\(url.absoluteString)") as Any
                } else {
                    text = "\(alt) (not found)"
                }
            }
            attributes[.font] = font
            return NSAttributedString(string: text, attributes: attributes)
        }

        /// A local picture, or a remote one already loaded, at its own size up to the column's
        /// width; nil when there's nothing to show yet.
        /// `width`: an `<img>`'s own, in points; the column's is the most either way.
        private func picture(_ image: URL, alt: String, width: CGFloat? = nil) -> NSMutableAttributedString? {
            guard let url = MarkdownPreview.resolve(image, folder: folder) else { return nil }
            let loaded = url.isFileURL ? NSImage(contentsOf: url) : MarkdownPreview.remoteImages[url]
            guard let loaded, loaded.size.width > 0, loaded.size.height > 0 else { return nil }
            let scale = min(width.map { $0 / loaded.size.width } ?? 1, style.columnWidth / loaded.size.width)
            let attachment = NSTextAttachment()
            attachment.image = loaded
            attachment.bounds = NSRect(x: 0, y: 0, width: (loaded.size.width * scale).rounded(), height: (loaded.size.height * scale).rounded())
            let picture = NSMutableAttributedString(attachment: attachment)
            picture.addAttribute(MarkdownPreview.pictureKey, value: true, range: NSRange(location: 0, length: picture.length))
            if !alt.isEmpty { picture.addAttribute(.toolTip, value: alt, range: NSRange(location: 0, length: picture.length)) }
            return picture
        }

        /// A code block: its own paragraphs (one per line) inset in a card, colored by Alloy's
        /// highlighter when it knows the fence's language.
        private mutating func flushCode() {
            guard let block = code else { return }
            code = nil
            var source = codeText
            codeText = ""
            if source.hasSuffix("\n") { source.removeLast() }
            let id = nextCodeBlock
            nextCodeBlock += 1
            let lines = source.components(separatedBy: "\n")
            let highlighter = MarkdownPreview.highlighter(for: block.language, text: source, dark: style.dark)
            let padding = MarkdownPreview.codePadding
            for (index, line) in lines.enumerated() {
                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = block.indent + padding
                p.headIndent = block.indent + padding
                p.tailIndent = -padding
                p.lineHeightMultiple = 1.2
                p.lineBreakMode = .byCharWrapping
                p.paragraphSpacingBefore = index == 0 ? (style.bodySize * 0.4 + padding).rounded() : 0
                p.paragraphSpacing = index == lines.count - 1 ? (style.bodySize * 0.8 + padding).rounded() : 0
                let piece = NSMutableAttributedString(string: line + (index == lines.count - 1 ? "" : "\n"), attributes: [
                    .font: style.code, .foregroundColor: style.textColor, .paragraphStyle: p,
                    MarkdownPreview.codeBlockKey: id, MarkdownPreview.codeCardIndentKey: block.indent,
                ])
                if let highlighter {
                    let length = (line as NSString).length
                    for span in highlighter.spans(forLine: index) where span.range.upperBound <= length {
                        guard let c = span.color else { continue }
                        piece.addAttribute(.foregroundColor, value: NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(c.w)),
                                           range: NSRange(location: span.range.lowerBound, length: span.range.count))
                    }
                }
                out.append(piece)
            }
            paragraph = (out.attribute(.paragraphStyle, at: out.length - 1, effectiveRange: nil) as? NSParagraphStyle) ?? paragraph
        }

        /// A table: a text table, so columns size to their cells and a long cell wraps inside its
        /// column instead of running past the next one. The header is bold over a rule.
        private mutating func flushTable() {
            guard var table else { return }
            self.table = nil
            table.rows.removeAll { $0.allSatisfy { $0.length == 0 } }
            let columns = table.rows.map(\.count).max() ?? 0
            guard columns > 0 else { return }
            // Each column as wide as its widest cell. Past the column's measure, the widest give
            // way first (each column keeps at least an even share), so a long cell wraps where
            // there's the most text, and short ones stay on one line.
            let gap: CGFloat = 28
            var natural = [CGFloat](repeating: 0, count: columns)
            // A little over the measured width: a cell set to exactly its width can still break.
            for row in table.rows { for (c, cell) in row.enumerated() { natural[c] = max(natural[c], ceil(cell.size().width) + 4) } }
            for c in 0..<columns - 1 { natural[c] += gap }
            let available = style.columnWidth - table.indent
            var widths = natural
            if natural.reduce(0, +) > available {
                var room = available
                var open = Array(0..<columns)
                while true {
                    let share = room / CGFloat(open.count)
                    let fits = open.filter { natural[$0] <= share }
                    if fits.isEmpty { for c in open { widths[c] = share }; break }
                    for c in fits { widths[c] = natural[c]; room -= natural[c] }
                    open.removeAll { fits.contains($0) }
                    if open.isEmpty { break }
                }
            }
            // As shares of the column, so the table narrows with a narrow window. The table's
            // width takes in its indent (its margin).
            let total = widths.reduce(0, +)
            let grid = NSTextTable()
            grid.numberOfColumns = columns
            grid.layoutAlgorithm = .fixedLayoutAlgorithm
            grid.collapsesBorders = true
            grid.hidesEmptyCells = false
            grid.setValue(min(100, (total + table.indent) / style.columnWidth * 100), type: .percentageValueType, for: .width)
            grid.setWidth(table.indent, type: .absoluteValueType, for: .margin, edge: .minX)
            for (r, row) in table.rows.enumerated() {
                let isHeader = r == 0 && table.header != nil
                for c in 0..<columns {
                    let block = NSTextTableBlock(table: grid, startingRow: r, rowSpan: 1, startingColumn: c, columnSpan: 1)
                    // A block's width is its content's; the gap after it is padding.
                    block.setValue((widths[c] - (c == columns - 1 ? 0 : gap)) / total * 100, type: .percentageValueType, for: .width)
                    block.setWidth(c == columns - 1 ? 0 : gap, type: .absoluteValueType, for: .padding, edge: .maxX)
                    block.setWidth(r == 0 ? 0 : 4, type: .absoluteValueType, for: .padding, edge: .minY)
                    block.setWidth(isHeader ? 6 : 4, type: .absoluteValueType, for: .padding, edge: .maxY)
                    if isHeader {
                        block.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
                        block.setBorderColor(DS.Color.hairline, for: .maxY)
                    }
                    let p = NSMutableParagraphStyle()
                    p.textBlocks = [block]
                    p.lineHeightMultiple = 1.3
                    p.paragraphSpacingBefore = r == 0 ? (style.bodySize * 0.3).rounded() : 0
                    p.paragraphSpacing = r == table.rows.count - 1 ? (style.bodySize * 0.8).rounded() : 0
                    let cell = NSMutableAttributedString(attributedString: row.indices.contains(c) ? row[c] : NSAttributedString())
                    // The last cell's paragraph ends with the block's own line break (`endBlock`).
                    let last = r == table.rows.count - 1 && c == columns - 1
                    if !last { cell.append(NSAttributedString(string: "\n", attributes: [.font: style.body])) }
                    cell.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: cell.length))
                    out.append(cell)
                    paragraph = p
                }
            }
        }

        mutating func finish() -> NSAttributedString {
            flushCode()
            flushTable()
            endBlock()
            return out
        }
    }

    // MARK: Code colors

    /// Fence names people write, to the extensions Alloy knows.
    private static let fenceExtensions: [String: String] = [
        "swift": "swift", "ts": "ts", "typescript": "ts", "tsx": "tsx", "js": "js", "javascript": "js", "jsx": "jsx",
        "py": "py", "python": "py", "rs": "rs", "rust": "rs", "go": "go", "golang": "go", "lua": "lua", "rb": "rb", "ruby": "rb",
        "c": "c", "h": "c", "cpp": "cpp", "c++": "cpp", "cc": "cpp", "json": "json", "jsonc": "json", "md": "md", "markdown": "md",
    ]

    /// Alloy's highlighter for a block, if its language is known and already built (building
    /// one takes ~100 ms, so that happens off the main thread and the preview redraws when done).
    @MainActor fileprivate static func highlighter(for language: String?, text: String, dark: Bool) -> SyntaxHighlighter? {
        guard let language = language?.lowercased().split(separator: " ").first.map(String.init),
              let ext = fenceExtensions[language] else { return nil }
        guard SyntaxLanguage.loaded(forExtension: ext) != nil else {
            pendingLanguages.insert(ext)
            return nil
        }
        return SyntaxHighlighter(fileExtension: ext, text: Rope(text), theme: .side(dark: dark))
    }

    @MainActor private static var pendingLanguages: Set<String> = []

    /// Builds the languages the last render wanted, then calls back (on the main actor) so the
    /// preview can render again, colored. Nothing to build, no call.
    @MainActor static func prepareLanguages(then done: @escaping @MainActor () -> Void) {
        let wanted = pendingLanguages
        pendingLanguages = []
        guard !wanted.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for ext in wanted { _ = SyntaxLanguage.forExtension(ext) }
            await MainActor.run { done() }
        }
    }
}

// MARK: - The view

/// The preview's text view: TextKit 1 with `MarkdownPreviewLayoutManager` for the cards and
/// chips, and a column that stays centered at a reading width however wide the window is.
final class MarkdownPreviewTextView: NSTextView {
    var columnWidth: CGFloat = 720 { didSet { centerColumn() } }
    var onAppearanceChange: (() -> Void)?

    static func make() -> MarkdownPreviewTextView {
        let storage = NSTextStorage()
        let layout = MarkdownPreviewLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = MarkdownPreviewTextView(frame: .zero, textContainer: container)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Its width is the column's, set by `fitToClip`, not the scroll view's.
        view.autoresizingMask = []
        view.textContainerInset = NSSize(width: Self.margin, height: 44)
        view.linkTextAttributes = [.foregroundColor: DS.Color.accent, .cursor: NSCursor.pointingHand]
        return view
    }

    /// The column, centred: the view is the column's width (and a margin each side) and its
    /// scroll view centres it (a centring clip view), narrower only when the window is. It was
    /// the scroll view's width with the column centred by a wide text inset, and past a column's
    /// worth of inset AppKit drew the selection that far to the right of the text it selected
    /// (2 × inset − column: 356 pt in a 1,800 pt window; the owner, 2026-11-29).
    static let margin: CGFloat = 28

    private func centerColumn() { fitToClip() }

    func fitToClip() {
        guard let clip = superview as? NSClipView else { return }
        setFrameSize(frame.size)
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds).origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// Never wider than the column: the text view widens itself to its scroll view whenever that
    /// resizes, and here every size it's given is held to the column.
    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        if let clip = superview as? NSClipView, clip.bounds.width > 0 {
            size.width = min(clip.bounds.width, columnWidth + 2 * Self.margin).rounded()
        }
        super.setFrameSize(size)
    }

    private var clipObserver: NSObjectProtocol?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        clipObserver = nil
        guard let clip = superview as? NSClipView else { return }
        clip.postsFrameChangedNotifications = true
        // At once (no queue): the clip's new size and the column's width in the same pass.
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitToClip() }
        }
        fitToClip()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

}

/// Draws what the preview's attributes ask for behind the text: code-block cards, inline-code
/// chips, quote bars and rules.
final class MarkdownPreviewLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, let container = textContainers.first, storage.length > 0 else { return }
        let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let whole = NSRange(location: 0, length: storage.length)
        let width = container.size.width

        func lines(_ characters: NSRange) -> (top: CGFloat, bottom: CGFloat)? {
            let glyphs = glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let first = lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let last = lineFragmentUsedRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
            return (first.minY, last.maxY)
        }

        // Code cards: each block whole, however little of it is on screen.
        var drawn: Set<Int> = []
        storage.enumerateAttribute(MarkdownPreview.codeBlockKey, in: visible) { value, range, _ in
            guard let id = value as? Int, !drawn.contains(id) else { return }
            drawn.insert(id)
            var block = NSRange()
            _ = storage.attribute(MarkdownPreview.codeBlockKey, at: range.location, longestEffectiveRange: &block, in: whole)
            guard let (top, bottom) = lines(block) else { return }
            let indent = storage.attribute(MarkdownPreview.codeCardIndentKey, at: block.location, effectiveRange: nil) as? CGFloat ?? 0
            let pad = MarkdownPreview.codePadding - 4
            let card = NSRect(x: origin.x + indent, y: origin.y + top - pad, width: width - indent, height: bottom - top + pad * 2)
            DS.Color.scrimSoft.setFill()
            NSBezierPath(roundedRect: card, xRadius: DS.Radius.surface, yRadius: DS.Radius.surface).fill()
        }

        // Inline code: a chip behind each piece, per line it spans.
        storage.enumerateAttribute(MarkdownPreview.inlineCodeKey, in: visible) { value, range, _ in
            guard value != nil else { return }
            // Per line, from the glyphs' own bounds: a span that wraps gets a chip on each line,
            // each as wide as its text (not to the line's end).
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
            enumerateLineFragments(forGlyphRange: glyphs) { lineRect, _, _, lineGlyphs, _ in
                let piece = NSIntersectionRange(glyphs, lineGlyphs)
                guard piece.length > 0 else { return }
                let rect = self.boundingRect(forGlyphRange: piece, in: container)
                // As tall as the code's own letters around its baseline, not the line's height
                // with its leading: chips on neighbouring lines touched. A little over the text
                // on each side, so two chips a comma apart stay two.
                let baseline = lineRect.minY + self.location(forGlyphAt: piece.location).y
                let ascent = font?.ascender ?? rect.height * 0.75, descent = -(font?.descender ?? -rect.height * 0.25)
                let text = NSRect(x: rect.minX, y: baseline - ascent, width: rect.width, height: ascent + descent)
                let chip = text.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -2, dy: -1.5)
                DS.Color.scrimSoft.setFill()
                NSBezierPath(roundedRect: chip, xRadius: DS.Radius.control * 0.7, yRadius: DS.Radius.control * 0.7).fill()
            }
        }

        // Quotes: a bar down the left of the whole quote.
        var quotes: Set<Int> = []
        storage.enumerateAttribute(MarkdownPreview.quoteKey, in: visible) { value, range, _ in
            guard let id = value as? Int, !quotes.contains(id) else { return }
            quotes.insert(id)
            var quote = NSRange()
            _ = storage.attribute(MarkdownPreview.quoteKey, at: range.location, longestEffectiveRange: &quote, in: whole)
            guard let (top, bottom) = lines(quote),
                  let style = storage.attribute(.paragraphStyle, at: quote.location, effectiveRange: nil) as? NSParagraphStyle else { return }
            let x = origin.x + style.headIndent - MarkdownPreview.quoteIndent + 2
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: origin.y + top, width: 3, height: bottom - top), xRadius: 1.5, yRadius: 1.5).fill()
        }

        // Rules. A table's header draws its own line, as the cells' border.
        storage.enumerateAttribute(MarkdownPreview.ruleKey, in: visible) { value, range, _ in
            guard value != nil, let (top, bottom) = lines(range) else { return }
            DS.Color.hairline.setFill()
            NSRect(x: origin.x, y: (origin.y + (top + bottom) / 2).rounded(), width: width, height: 1).fill()
        }
    }
}

// MARK: - Live Markdown blocks (docs/SIDE_RFC_LIVE_MARKDOWN.md, step 5)

/// What a whole line of a Live Markdown document becomes away from the caret, as Alloy draws it
/// (each an `InlineReplacement`): a picture, a rule, the `|---|` under a table's header as a
/// line; a table's pipes padded so its columns line up (kept on the caret's line too); front
/// matter as a tinted band. Pictures are local files; a remote one is a placeholder until
/// ⌘-clicked, so opening a file never asks the network for anything.
@MainActor
final class LiveMarkdownBlocks {
    struct Context {
        var documentURL: URL?
        var columnWidth: CGFloat
        var scale: CGFloat
        var appearance: NSAppearance
        var font: NSFont
        var lineHeight: CGFloat
        var textColor: NSColor
    }

    /// A remote picture arrived: lay the lines out again.
    var onChange: (() -> Void)?
    private var pictures: [String: (image: CGImage, size: CGSize)] = [:]
    private var remote: [URL: NSImage] = [:]
    private var loading: Set<URL> = []
    private var generation = -1
    private var tables: [Int: [InlineReplacement]] = [:]
    private var frontMatter: ClosedRange<Int>??

    /// Forgets what depended on the text (a table's widths, where front matter ends).
    func textChanged(_ generation: Int) {
        guard generation != self.generation else { return }
        self.generation = generation
        tables.removeAll()
        frontMatter = nil
    }

    static let imageLine = try! NSRegularExpression(pattern: #"^\s*!\[[^\]]*\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)\s*$"#)
    static let ruleLine = try! NSRegularExpression(pattern: #"^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$"#)
    static let delimiterRow = try! NSRegularExpression(pattern: #"^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\s*$"#)

    /// The picture a line shows, if it's one alone: its address.
    static func pictureAddress(_ line: String) -> String? {
        let ns = line as NSString
        guard let match = imageLine.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    /// A remote picture's address on this line, to load on ⌘-click.
    func remoteAddress(_ line: String) -> URL? {
        guard let address = Self.pictureAddress(line), let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return remote[url] == nil ? url : nil
    }

    func loadRemote(_ url: URL) {
        guard !loading.contains(url) else { return }
        loading.insert(url)
        URLSession.shared.dataTask(with: url) { data, _, _ in
            let image = data.flatMap(NSImage.init(data:))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.loading.remove(url)
                if let image { self.remote[url] = image }
                self.onChange?()
            }
        }.resume()
    }

    /// The line's replacements, and whether they're the whole line (a block: math isn't added).
    func replacements(line: Int, lineText: String, text: Rope, context: Context) -> (whole: Bool, items: [InlineReplacement]) {
        let length = (lineText as NSString).length
        let range = NSRange(location: 0, length: length)
        if let span = frontMatterLines(text), span.contains(line) {
            // Its `---` lines take no room in the band; its keys and values stay as text.
            return lineText.trimmingCharacters(in: .whitespaces) == "---" && length > 0
                ? (true, [blank(range: 0..<length, context: context)]) : (false, [])
        }
        if let address = Self.pictureAddress(lineText) {
            return (true, [picture(address, range: 0..<length, context: context)])
        }
        if Self.ruleLine.firstMatch(in: lineText, range: range) != nil, line == 0 || text.substring(text.range(ofLine: line - 1)).trimmingCharacters(in: .whitespaces).isEmpty {
            return (true, [rule(width: context.columnWidth, range: 0..<length, context: context)])
        }
        if lineText.contains("|") {
            if tables[line] == nil { layOutTable(around: line, text: text, context: context) }
            if let items = tables[line], !items.isEmpty { return (items.count == 1 && items[0].range == 0..<length, items) }
        }
        return (false, [])
    }

    /// Front matter's band, tinted (nil: not front matter).
    func tint(line: Int, text: Rope, context: Context) -> SIMD4<Float>? {
        guard let span = frontMatterLines(text), span.contains(line) else { return nil }
        var color = SIMD4<Float>(0, 0, 0, 0)
        context.appearance.performAsCurrentDrawingAppearance {
            if let c = context.textColor.withAlphaComponent(0.05).usingColorSpace(.sRGB) {
                color = SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), Float(c.alphaComponent))
            }
        }
        return color
    }

    private func frontMatterLines(_ text: Rope) -> ClosedRange<Int>? {
        if let known = frontMatter { return known }
        var found: ClosedRange<Int>?
        if text.lineCount > 2, text.substring(text.range(ofLine: 0)).trimmingCharacters(in: .whitespaces) == "---" {
            for line in 1..<min(text.lineCount, 120) where text.substring(text.range(ofLine: line)).trimmingCharacters(in: .whitespaces) == "---" {
                let head = (1..<line).map { text.substring(text.range(ofLine: $0)) }.joined(separator: "\n")
                if MarkdownPreview.frontMatter("---\n" + head + "\n---\n") != nil { found = 0...line }
                break
            }
        }
        frontMatter = .some(found)
        return found
    }

    // MARK: Drawing

    private func render(_ size: CGSize, _ context: Context, _ draw: () -> Void) -> CGImage? {
        let width = max(1, Int((size.width * context.scale).rounded())), height = max(1, Int((size.height * context.scale).rounded()))
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        bitmap.scaleBy(x: context.scale, y: context.scale)
        context.appearance.performAsCurrentDrawingAppearance(draw)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.makeImage()
    }

    private func blank(range: Range<Int>, context: Context) -> InlineReplacement {
        let key = "blank|\(context.scale)"
        let image = pictures[key]?.image ?? render(CGSize(width: 1, height: 1), context) {}!
        pictures[key] = (image, CGSize(width: 1, height: 1))
        return InlineReplacement(range: range, image: image, size: CGSize(width: 1, height: 1), descent: 0, key: key)
    }

    private func rule(width: CGFloat, range: Range<Int>, context: Context) -> InlineReplacement {
        let size = CGSize(width: max(40, width), height: context.lineHeight)
        let key = "rule|\(size.width)|\(context.scale)|\(context.textColor)"
        if pictures[key] == nil, let image = render(size, context, {
            context.textColor.withAlphaComponent(0.2).setFill()
            NSRect(x: 0, y: (size.height / 2).rounded(), width: size.width, height: 1).fill()
        }) { pictures[key] = (image, size) }
        let made = pictures[key]!
        return InlineReplacement(range: range, image: made.image, size: made.size, descent: 0, key: key)
    }

    private func picture(_ address: String, range: Range<Int>, context: Context) -> InlineReplacement {
        let url: URL?
        if let parsed = URL(string: address), let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            url = parsed
        } else if address.hasPrefix("file://") {
            url = URL(string: address)
        } else if let folder = context.documentURL?.deletingLastPathComponent() {
            let path = address.removingPercentEncoding ?? address
            url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.appendingPathComponent(path).standardizedFileURL
        } else {
            url = nil
        }
        let isRemote = url.map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } ?? false
        let image: NSImage? = isRemote ? url.flatMap { remote[$0] } : url.flatMap { NSImage(contentsOf: $0) }
        guard let image, image.size.width > 0, image.size.height > 0 else {
            let note = isRemote ? "Image from \(url?.host ?? "the web") \u{00B7} \u{2318}-click to load" : "Image not found: \(address)"
            return placeholder(note, range: range, context: context)
        }
        let fit = min(1, context.columnWidth / image.size.width, 480 / image.size.height)
        let size = CGSize(width: (image.size.width * fit).rounded(), height: (image.size.height * fit).rounded())
        let stamp = url.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }?.timeIntervalSince1970 ?? 0
        let key = "picture|\(url?.absoluteString ?? address)|\(stamp)|\(size.width)x\(size.height)|\(context.scale)"
        if pictures[key] == nil, let rendered = render(size, context, { image.draw(in: NSRect(origin: .zero, size: size)) }) {
            if pictures.count > 60 { pictures.removeAll() }
            pictures[key] = (rendered, size)
        }
        guard let made = pictures[key] else { return placeholder("Image couldn't be drawn: \(address)", range: range, context: context) }
        return InlineReplacement(range: range, image: made.image, size: made.size, descent: 0, key: key)
    }

    private func placeholder(_ note: String, range: Range<Int>, context: Context) -> InlineReplacement {
        let font = DS.Text.caption()
        let textSize = (note as NSString).size(withAttributes: [.font: font])
        let size = CGSize(width: min(context.columnWidth, ceil(textSize.width) + 28), height: 30)
        let key = "placeholder|\(note)|\(size.width)|\(context.scale)|\(context.textColor)"
        if pictures[key] == nil, let image = render(size, context, {
            context.textColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: DS.Radius.control, yRadius: DS.Radius.control).fill()
            (note as NSString).draw(at: NSPoint(x: 14, y: (size.height - textSize.height) / 2),
                                    withAttributes: [.font: font, .foregroundColor: context.textColor.withAlphaComponent(0.6)])
        }) { pictures[key] = (image, size) }
        let made = pictures[key]!
        return InlineReplacement(range: range, image: made.image, size: made.size, descent: 0, key: key)
    }

    // MARK: Tables

    /// The table a line is in (a header row, then a `|---|` row, then rows), laid out once per
    /// edit: each column as wide as its widest cell, every pipe padded to its column's edge.
    private func layOutTable(around line: Int, text: Rope, context: Context) {
        func row(_ index: Int) -> String? {
            guard index >= 0, index < text.lineCount else { return nil }
            let string = text.substring(text.range(ofLine: index))
            return string.contains("|") ? string : nil
        }
        var first = line, last = line
        while first > 0, line - first < 500, row(first - 1) != nil { first -= 1 }
        while last + 1 < text.lineCount, last - line < 500, row(last + 1) != nil { last += 1 }
        guard last > first, let delimiter = row(first + 1),
              Self.delimiterRow.firstMatch(in: delimiter, range: NSRange(location: 0, length: (delimiter as NSString).length)) != nil else {
            tables[line] = []
            return
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: context.font]
        let pipeWidth = ("|" as NSString).size(withAttributes: attributes).width
        // Each row's cells: (start, end) of the text between pipes, and its pipes' offsets.
        struct Row { var pipes: [Int]; var widths: [CGFloat]; var leading: Bool }
        var rows: [Int: Row] = [:]
        var columns: [CGFloat] = []
        for index in first...last {
            let units = Array(text.substring(text.range(ofLine: index)).utf16)
            var pipes: [Int] = []
            for (offset, unit) in units.enumerated() where unit == 0x7C && (offset == 0 || units[offset - 1] != 0x5C) { pipes.append(offset) }
            let leading = String(utf16CodeUnits: units, count: units.count).trimmingCharacters(in: .whitespaces).hasPrefix("|")
            // The text before each pipe; a leading pipe's (indent) isn't a cell.
            var widths: [CGFloat] = []
            var start = 0
            for pipe in pipes {
                let cell = String(utf16CodeUnits: Array(units[start..<pipe]), count: pipe - start)
                widths.append((cell as NSString).size(withAttributes: attributes).width)
                start = pipe + 1
            }
            if leading, !widths.isEmpty { widths.removeFirst() }
            rows[index] = Row(pipes: pipes, widths: widths, leading: leading)
            guard index != first + 1 else { continue }
            for (column, width) in widths.enumerated() {
                if column < columns.count { columns[column] = max(columns[column], width) } else { columns.append(width) }
            }
        }
        let ascent = ceil(context.font.ascender), descent = ceil(-context.font.descender)
        let tableWidth = columns.reduce(0, +) + pipeWidth * CGFloat(columns.count + 1)
        for index in first...last {
            guard let row = rows[index] else { continue }
            if index == first + 1 {
                let length = text.range(ofLine: index).count
                tables[index] = [rule(width: min(context.columnWidth, tableWidth), range: 0..<length, context: context)]
                continue
            }
            var items: [InlineReplacement] = []
            // The pipe after each cell sits at its column's edge: padded by what the cell lacks.
            // A leading pipe has no cell before it (no padding), but is drawn as quietly.
            let closing = row.leading ? Array(row.pipes.dropFirst()) : row.pipes
            var pipes: [(pipe: Int, pad: CGFloat)] = row.leading && !row.pipes.isEmpty ? [(row.pipes[0], 0)] : []
            for (column, pipe) in closing.enumerated() where column < row.widths.count && column < columns.count {
                pipes.append((pipe, max(0, (columns[column] - row.widths[column]).rounded())))
            }
            for (pipe, pad) in pipes {
                let size = CGSize(width: pad + pipeWidth, height: ascent + descent)
                let key = "pipe|\(pad)|\(context.scale)|\(context.textColor)|\(context.font.pointSize)"
                if pictures[key] == nil, let image = render(size, context, {
                    ("|" as NSString).draw(at: NSPoint(x: pad, y: descent - ceil(-context.font.descender)),
                                           withAttributes: [.font: context.font, .foregroundColor: context.textColor.withAlphaComponent(0.35)])
                }) { pictures[key] = (image, size) }
                guard let made = pictures[key] else { continue }
                items.append(InlineReplacement(range: pipe..<(pipe + 1), image: made.image, size: made.size, descent: descent, key: key, persistent: true))
            }
            tables[index] = items
        }
        if tables[line] == nil { tables[line] = [] }
    }
}
