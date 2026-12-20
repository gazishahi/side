import Foundation

/// Something about a change that Side can state as fact and that is worth a look
/// (SIDE_RFC_CHANGES_LEDGER.md, phase 5): what its agent says against what ran, tests taken
/// away, a dependency added. Never a judgement that the change is wrong, and only what can be
/// read from the record and the diff without guessing: a list that is often wrong is ignored.
struct ChangeSignal: Equatable, Sendable {
    enum Kind: Sendable { case claim, testsRemoved, testsSkipped, dependency }
    var kind: Kind
    /// A few words for a row: "removes tests".
    var label: String
    /// A sentence for the change's page.
    var text: String
    /// The files or names it's about.
    var detail: String
}

enum ChangeSignals {
    /// Past this many changed lines a diff isn't read for signals: the change is its own flag.
    static let lineLimit = 20_000

    /// Everything said about `change`; `diff` nil when it couldn't be read or is too large.
    static func read(_ change: Change, diff: UnifiedDiff?) -> [ChangeSignal] {
        var signals: [ChangeSignal] = []
        if let claim = claim(change) { signals.append(claim) }
        if let diff {
            signals += tests(in: diff)
            if let added = dependencies(in: diff) { signals.append(added) }
        }
        return signals
    }

    // MARK: What it says against what ran

    /// "tests pass", "all tests passed", "the suite is green", "684 of 684 tests pass": said as
    /// a fact about now, not "until the tests pass" or "the tests pass a fake clock".
    private static let claims = try! NSRegularExpression(
        pattern: #"(?:\b(until|once|when|if|unless|so|make|makes|making|let|lets|before|after|whether|should|must|to|not|never)\s+(?:that\s+)?)?(?:all\s+|the\s+|\d[\d,]*\s+(?:of\s+\d[\d,]*\s+)?)?(?:unit\s+|ui\s+)?\b(?:tests?|test suite|suite)(?:\s+all|\s+now|\s+still)?\s+(?:pass(?:es|ed)?|(?:are|is)\s+(?:passing|green))(?=\s*(?:[.,;:)!]|$|and\b|on\b|with\b|locally\b|again\b))"#,
        options: [.caseInsensitive, .anchorsMatchLines])

    /// Whether `text` says its tests pass.
    static func saysTestsPass(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        // The first capture is a word that makes it a condition or a wish, not a report.
        return claims.matches(in: text, range: range).contains { $0.range(at: 1).location == NSNotFound }
    }

    /// The agent's words say its tests pass, and the record doesn't show a passing test run
    /// after its last edit. Only for a session's change: a commit by hand has no record.
    static func claim(_ change: Change) -> ChangeSignal? {
        guard change.session != nil, change.verdict != .tested else { return nil }
        let words = (change.commits.map(\.subject) + [change.account]).joined(separator: "\n")
        guard saysTestsPass(words) else { return nil }
        let what: String
        switch change.verdict {
        case .failing: what = "the last test run it made failed"
        case .editedAfterTest: what = "it edited files after its last test run"
        default: what = "no test ran while it worked"
        }
        return ChangeSignal(kind: .claim, label: "says tests pass", text: "It says its tests pass; \(what).", detail: "")
    }

    // MARK: Tests taken away

    static func isTestFile(_ path: String) -> Bool {
        path.range(of: #"(^|/)(tests?|specs?|__tests__|[A-Za-z]+(UI)?Tests)/|Tests?\.(swift|cs|java|kt)$|_test\.(go|py|rb)$|(^|/)test_[^/]+\.py$|_spec\.rb$|\.(test|spec)\.[jt]sx?$"#, options: .regularExpression) != nil
    }

    /// A test declared at the start of a line: code quoted inside a string (a test of this
    /// very thing) isn't a declaration.
    private static let declarations = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:private|public|internal|open|override|static|final|@\w+)\s+)*func\s+(test\w+)\s*\(|^\s*(?:async\s+)?def\s+(test_\w+)|^func\s+(Test\w+)\s*\(|^\s*(?:it|test)(?:\.\w+)*\(\s*['"`]([^'"`]+)['"`]"#)

    /// The tests a line declares, by name.
    static func testNames(in line: String) -> [String] {
        declarations.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match in
            (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: line) }.first.map { String(line[$0]) }
        }
    }

    /// A test switched off where it is declared. Not a skip decided as it runs (`XCTSkip`,
    /// `t.Skip`): that is how an optional test is written, and on this repository's record it
    /// was 9 of 16 flags, none of them worth a look.
    private static let skips = try! NSRegularExpression(
        pattern: #"^\s*(?:it|test|describe)\.skip\(|^\s*x(?:it|describe)\(|^\s*@(?:Ignore|Disabled)\b|^\s*@Test\(.*\.disabled\(|^\s*@pytest\.mark\.skip|^\s*@unittest\.skip|^\s*#\[ignore\b"#)

    private static func count(_ expression: NSRegularExpression, in line: String) -> Int {
        expression.numberOfMatches(in: line, range: NSRange(line.startIndex..., in: line))
    }

    /// More tests removed than added (so a renamed or moved test isn't one), test files deleted
    /// whose tests couldn't be counted, and skips added to tests.
    static func tests(in diff: UnifiedDiff) -> [ChangeSignal] {
        var deleted: [String] = [], removed: [String] = [], added: [String] = []
        var skipsAdded = 0, skipsRemoved = 0
        var skipFiles: [String] = []
        for file in diff.files where isTestFile(file.path) {
            var skipsHere = 0, namesHere = 0
            for line in file.hunks.flatMap(\.lines) {
                switch line.kind {
                case .removed:
                    let names = testNames(in: line.text)
                    namesHere += names.count
                    removed += names
                    skipsRemoved += count(skips, in: line.text)
                case .added:
                    added += testNames(in: line.text)
                    skipsHere += count(skips, in: line.text)
                case .context: break
                }
            }
            // A deleted file whose tests could be counted is counted; one that couldn't is named.
            if file.isDeleted, namesHere == 0 { deleted.append(file.path) }
            if skipsHere > 0 { skipFiles.append(file.path) }
            skipsAdded += skipsHere
        }
        var signals: [ChangeSignal] = []
        let gone = removed.filter { !added.contains($0) }
        if removed.count > added.count, !gone.isEmpty {
            let net = removed.count - added.count
            signals.append(ChangeSignal(kind: .testsRemoved, label: "removes tests",
                                        text: "It removes \(ChangeWords.count(removed.count, "test")) and adds \(added.isEmpty ? "none" : String(added.count)): \(net) fewer than before.",
                                        detail: list(gone)))
        } else if !deleted.isEmpty {
            signals.append(ChangeSignal(kind: .testsRemoved, label: "removes tests",
                                        text: "It deletes \(deleted.count == 1 ? "a test file" : "\(deleted.count) test files").", detail: list(deleted.map(name))))
        }
        if skipsAdded > skipsRemoved {
            let net = skipsAdded - skipsRemoved
            signals.append(ChangeSignal(kind: .testsSkipped, label: "skips tests",
                                        text: "It adds \(net == 1 ? "a skip" : "\(net) skips") to tests.", detail: list(skipFiles.map(name))))
        }
        return signals
    }

    /// The tests a change adds, by name: declared on an added line and on no removed one.
    static func newTests(in diff: UnifiedDiff) -> [String] {
        var added: [String] = [], removed: Set<String> = []
        for file in diff.files where isTestFile(file.path) {
            for line in file.hunks.flatMap(\.lines) {
                if line.kind == .added { added += testNames(in: line.text) } else if line.kind == .removed { removed.formUnion(testNames(in: line.text)) }
            }
        }
        var seen: Set<String> = []
        return added.filter { !removed.contains($0) && seen.insert($0).inserted }
    }

    // MARK: What it chose, assumed or left undone

    /// Words an agent uses when it says it chose between things, assumed something, or left
    /// something undone or unchecked.
    private static let choices = try! NSRegularExpression(
        pattern: #"\b(?:instead of|rather than|I (?:chose|decided|opted|picked|went with|kept|left|skipped|assumed|did ?n[o'\u2019]t|have ?n[o'\u2019]t|could ?n[o'\u2019]t|was ?n[o'\u2019]t able)|assum(?:ed|ing|es)\b|not (?:yet|verified|tested|checked|run|implemented|done|covered|included|handled|carried over|calibrated)|un(?:tested|verified|checked)|left (?:out|as is|alone|unchanged|in place|for later)|for now|out of scope|TODO|follow[- ]up|known (?:limitation|issue)|does ?n[o'\u2019]t (?:yet |)(?:handle|cover|support)|still (?:fails?|failing|needs?|missing|broken)|trade-?off|workaround|temporar(?:y|ily)|hard-?coded|placeholder|stubbed)"#,
        options: [.caseInsensitive])

    /// The sentences in which the change's agent says what it chose, assumed or left undone, in
    /// its own words and in the order it said them: from each turn's last reply and from its
    /// commits. The last `limit` when there are more, since later ones are nearer how it ended.
    static func notes(_ change: Change, limit: Int = 6) -> [String] {
        guard change.session != nil else { return [] }
        var notes: [String] = []
        for text in change.replies + change.commits.map(\.subject) {
            for sentence in sentences(text) where choices.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) != nil {
                let note = sentence.count > 320 ? String(sentence.prefix(320)) + "\u{2026}" : sentence
                if !notes.contains(note) { notes.append(note) }
            }
        }
        return Array(notes.suffix(limit))
    }

    /// A reply as sentences: by line, then at a full stop, without headings, list marks or
    /// emphasis.
    static func sentences(_ text: String) -> [String] {
        text.split(separator: "\n").flatMap { line -> [String] in
            var line = line.trimmingCharacters(in: .whitespaces)
            // A heading names what follows; it says nothing itself.
            if line.hasPrefix("#") { return [] }
            if let mark = line.range(of: #"^(?:[-*\u2022]|\d+[.)])\s+"#, options: .regularExpression) { line.removeSubrange(mark) }
            line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            return line.replacingOccurrences(of: #"(?<=[.!?])\s+(?=[A-Z\u201C"`])"#, with: "\n", options: .regularExpression)
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 12 }
        }
    }

    // MARK: Dependencies added

    /// A dependency a manifest's added line names, by the manifest's file name.
    static func dependency(in line: String, manifest: String) -> String? {
        func first(_ pattern: String) -> String? {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let range = Range(match.range(at: 1), in: line) else { return nil }
            return String(line[range])
        }
        switch manifest {
        case "Package.swift":
            // By URL only: a package at a local path is the project's own.
            return first(#"\.package\(\s*(?:name:\s*"[^"]*",\s*)?url:\s*"([^"]+)""#).map { url in
                var last = (url as NSString).lastPathComponent
                if last.hasSuffix(".git") { last.removeLast(4) }
                return last
            }
        case "package.json":
            guard let key = first(#"^\s*"([^"]+)"\s*:\s*"(?:[\^~>=<*]?\d|latest|next|workspace:|npm:|git|github:|file:|link:)"#) else { return nil }
            return ["version", "node", "npm", "yarn", "pnpm", "packageManager"].contains(key) ? nil : key
        case "Cargo.toml":
            guard let key = first(#"^\s*([A-Za-z0-9_\-]+)\s*=\s*(?:"[\^~=<>]?\d|\{\s*(?:version|git|path)\b)"#) else { return nil }
            return ["version", "edition", "rust-version", "resolver"].contains(key) ? nil : key
        case "go.mod":
            return line.contains("// indirect") ? nil : first(#"^\s*(?:require\s+)?([\w.\-]+\.[\w.\-]+/[\w.\-/]+)\s+v\d"#)
        case "Gemfile": return first(#"^\s*gem\s+['"]([^'"]+)['"]"#)
        case "Podfile": return first(#"^\s*pod\s+['"]([^'"]+)['"]"#)
        default:
            guard manifest.hasPrefix("requirements"), manifest.hasSuffix(".txt") else { return nil }
            return first(#"^\s*([A-Za-z0-9][A-Za-z0-9_.\-]*)"#)
        }
    }

    /// Dependencies the change adds to a manifest: named on an added line and on no removed
    /// one, so a version moving isn't one.
    static func dependencies(in diff: UnifiedDiff) -> ChangeSignal? {
        var names: [String] = [], manifests: [String] = []
        for file in diff.files {
            let manifest = name(file.path)
            var added: [String] = [], removed: Set<String> = []
            for line in file.hunks.flatMap(\.lines) where line.kind != .context {
                guard let found = dependency(in: line.text, manifest: manifest) else { continue }
                if line.kind == .added { added.append(found) } else { removed.insert(found) }
            }
            let new = added.filter { !removed.contains($0) && !names.contains($0) }
            if !new.isEmpty { names += new; manifests.append(file.path) }
        }
        guard !names.isEmpty else { return nil }
        return ChangeSignal(kind: .dependency, label: names.count == 1 ? "new dependency" : "new dependencies",
                            text: "It adds \(names.count == 1 ? "a dependency" : "\(names.count) dependencies"): \(list(names)).", detail: list(manifests))
    }

    private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    private static func list(_ items: [String]) -> String { ChangeWords.names(items) }
}

/// Which of a change's files are worth reading (SIDE_RFC_CHANGES_LEDGER.md, phase 5): most of a
/// large change is mechanical, and a diff that opens on a lockfile is a diff nobody reads. Only
/// what can be told without judging the code: a file renamed and not edited, a lockfile, a
/// generated file, a file whose only changes are whitespace, a binary.
enum ChangeReading {
    enum Reason: Equatable, Sendable { case renamed, lockfile, generated, whitespace, binary }

    struct Skipped: Equatable, Sendable {
        var path: String
        var reason: Reason
    }

    /// A change's diff arranged for reading: the files worth reading first, in their order,
    /// then the mechanical ones, which start folded (`folded`, by their place in `text`).
    struct Plan: Equatable, Sendable {
        var text: String
        var files = 0
        var skipped: [Skipped] = []
        var folded: Set<Int> = []
    }

    static let lockfiles: Set<String> = ["package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb", "bun.lock", "Package.resolved", "Cargo.lock", "Gemfile.lock",
                                         "Podfile.lock", "poetry.lock", "uv.lock", "Pipfile.lock", "composer.lock", "go.sum", "flake.lock"]

    /// Why a file's part of a diff (from its `diff --git` line to the next) needn't be read; nil
    /// when it should be.
    static func reason(path: String, block: [Substring]) -> Reason? {
        let name = (path as NSString).lastPathComponent
        if lockfiles.contains(name) { return .lockfile }
        let hasHunks = block.contains { $0.hasPrefix("@@") }
        if !hasHunks {
            if block.contains(where: { $0.hasPrefix("Binary files") || $0.hasPrefix("GIT binary patch") }) { return .binary }
            return block.contains { $0.hasPrefix("rename from ") } ? .renamed : nil
        }
        if path.range(of: #"\.min\.(js|css)$|\.map$|\.pb\.(go|swift|cc|h)$|_pb2\.py$|\.generated\.\w+$|\.g\.dart$|\.snap$|(^|/)(generated|__generated__)/|\.xcodeproj/project\.pbxproj$"#, options: .regularExpression) != nil {
            return .generated
        }
        var removed = "", added = ""
        var inHunk = false, marked = false
        for line in block {
            if line.hasPrefix("@@") { inHunk = true; continue }
            guard inHunk else { continue }
            if line.hasPrefix("+") { added += line.dropFirst().filter { !$0.isWhitespace } }
            else if line.hasPrefix("-") { removed += line.dropFirst().filter { !$0.isWhitespace } }
            // A file that says of itself that a tool wrote it.
            else if !marked, line.contains("@generated") || line.contains("DO NOT EDIT") || line.contains("Code generated by") { marked = true }
        }
        if marked || added.contains("@generated") || added.contains("DONOTEDIT") { return .generated }
        return removed == added ? .whitespace : nil
    }

    static func plan(_ diffText: String) -> Plan {
        var blocks: [(path: String, lines: [Substring])] = []
        for line in diffText.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                blocks.append((line.range(of: " b/").map { String(line[$0.upperBound...]) } ?? String(line), [line]))
            } else if !blocks.isEmpty {
                blocks[blocks.count - 1].lines.append(line)
            }
        }
        var read: [[Substring]] = [], mechanical: [[Substring]] = []
        var skipped: [Skipped] = []
        for block in blocks {
            if let reason = reason(path: block.path, block: block.lines) {
                mechanical.append(block.lines)
                skipped.append(Skipped(path: block.path, reason: reason))
            } else {
                read.append(block.lines)
            }
        }
        // Nothing to set aside, or nothing else to read: the diff as it is.
        guard !skipped.isEmpty, !read.isEmpty else { return Plan(text: diffText, files: blocks.count, skipped: read.isEmpty ? [] : skipped) }
        var text = (read + mechanical).map { $0.joined(separator: "\n") }.joined(separator: "\n")
        while text.hasSuffix("\n") { text.removeLast() }
        return Plan(text: text, files: blocks.count, skipped: skipped, folded: Set(read.count..<blocks.count))
    }

    /// "3 of 12 files are worth reading. The other 9 are mechanical: 4 renamed, 3 lockfiles,
    /// 2 whitespace only." Empty when nothing is set aside.
    static func sentence(files: Int, skipped: [Skipped]) -> String {
        guard !skipped.isEmpty, files > skipped.count else { return "" }
        let names: [(Reason, String, String)] = [(.renamed, "renamed", "renamed"), (.lockfile, "lockfile", "lockfiles"), (.generated, "generated", "generated"),
                                                 (.whitespace, "whitespace only", "whitespace only"), (.binary, "binary", "binary")]
        let parts = names.compactMap { reason, one, many -> String? in
            let count = skipped.filter { $0.reason == reason }.count
            return count == 0 ? nil : "\(count) \(count == 1 ? one : many)"
        }
        let read = files - skipped.count
        let rest = skipped.count == 1 ? "The other is mechanical" : "The other \(skipped.count) are mechanical"
        return "\(read) of \(ChangeWords.count(files, "file")) \(read == 1 ? "is" : "are") worth reading. \(rest): \(parts.joined(separator: ", "))."
    }
}
