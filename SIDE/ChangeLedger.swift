import Foundation
import SideAgents

/// One thing a session did, as the ledger keeps it (SIDE_RFC_CHANGES_LEDGER.md, phase 1): a
/// request, a shell command and how it ended, an edit, or a turn's end. One JSON line each.
struct LedgerEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        case request, command, edit, turnEnd
        /// From Side, not a hook: the person committed the session's change in progress (the
        /// text is the commit), or took it back out of the files.
        case commit, undone
    }
    var kind: Kind
    var at: Date
    var session: String
    var agent: String
    /// The request, the command, the edited file's path, or the turn's last reply.
    var text: String
    /// A command: whether it succeeded.
    var ok: Bool?
    /// A command: how long it ran, in seconds.
    var duration: Double?
    /// A request or a turn's end: the checkout then (`ChangeSnapshots`), when one was taken.
    var snapshot: String?

    /// What a hook event adds to the ledger; most add nothing.
    static func from(_ event: HookEvent) -> [LedgerEvent] {
        func make(_ kind: Kind, _ text: String, ok: Bool? = nil, duration: Double? = nil) -> LedgerEvent {
            LedgerEvent(kind: kind, at: event.at, session: event.sessionID, agent: event.agent, text: text, ok: ok, duration: duration)
        }
        let fields = event.fields
        switch event.name {
        case "UserPromptSubmit":
            let prompt = (fields["prompt"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return prompt.isEmpty ? [] : [make(.request, String(prompt.prefix(2000)))]
        case "PostToolUse", "PostToolUseFailure":
            var events: [LedgerEvent] = []
            if fields["tool_name"] == "Bash", let command = fields["tool_input.command"] {
                // A command that exits with an error arrives as PostToolUseFailure (checked
                // against Claude Code 2.1.339).
                events.append(make(.command, String(command.prefix(1000)), ok: event.name == "PostToolUse",
                                   duration: fields["duration_ms"].flatMap(Double.init).map { $0 / 1000 }))
            }
            if let edit = event.edit { events.append(make(.edit, edit.file.path)) }
            events += event.shellChanges.map { make(.edit, $0.path) }
            return events
        case "Stop":
            return [make(.turnEnd, String((fields["last_assistant_message"] ?? "").prefix(4000)))]
        default:
            return []
        }
    }
}

/// A change: one session's work in a checkout from one commit to the next, with what was asked,
/// what was run to check it and what it touched. What follows a session's last commit is its
/// change in progress. A commit no session explains is a change of its own.
struct Change: Equatable, Sendable {
    struct Request: Equatable, Sendable {
        let at: Date
        let text: String
    }

    struct Evidence: Equatable, Sendable {
        enum Kind: String, Sendable {
            case test, build, check
        }
        let kind: Kind
        let command: String
        let ok: Bool
        let at: Date
    }

    struct Commit: Equatable, Sendable {
        let sha: String
        let at: Date
        let author: String
        let subject: String
    }

    /// What the evidence amounts to, said literally: nothing here means "correct".
    enum Verdict: Equatable, Sendable {
        /// Tests ran, the last run succeeded, and nothing was edited after it.
        case tested
        /// The last test run failed.
        case failing
        /// Something was edited after the last test run.
        case editedAfterTest
        /// A build succeeded; no test ran.
        case built
        case nothingRun
    }

    /// Nil for a commit no session explains.
    var session: String?
    var agent: String?
    var requests: [Request] = []
    var evidence: [Evidence] = []
    var commits: [Commit] = []
    /// The files edits were seen in, in order. Not the whole footprint: most edits are made by
    /// shell commands that report nothing, so a committed change's files come from its commits.
    var editedFiles: [String] = []
    /// What the agent said when its last turn ended (`Stop` carries it: `last_assistant_message`,
    /// checked against Claude Code 2.1.353).
    var account = ""
    /// What it said at the end of each of its turns, in order; `account` is the last.
    var replies: [String] = []
    var startedAt: Date
    var endedAt: Date
    var lastEditAt: Date?
    /// The checkout when the change's first request was made, and when its last turn ended (nil
    /// while a turn is under way): what a change in progress is measured between.
    var startSnapshot: String?
    var endSnapshot: String?

    var inProgress: Bool { commits.isEmpty }
    /// In a folder with no repository: there's no commit for it to end at, so it is a session's
    /// whole work there, and it's neither in progress nor committed.
    var plain = false

    /// What it's known by while it's listed: its first commit, or its session and start.
    var id: String { commits.first?.sha ?? "\(session ?? "")@\(startedAt.timeIntervalSince1970)" }

    var verdict: Verdict {
        guard let lastTest = evidence.last(where: { $0.kind == .test }) else {
            return evidence.contains { $0.kind == .build && $0.ok } ? .built : .nothingRun
        }
        if !lastTest.ok { return .failing }
        if let lastEditAt, lastEditAt > lastTest.at { return .editedAfterTest }
        return .tested
    }

    /// Its first commit's subject up to a colon, else the first request that says something
    /// ("Yes" and "go ahead" don't).
    var title: String {
        if let subject = commits.first?.subject {
            func short(_ subject: String) -> String { subject.range(of: ": ").map { String(subject[..<$0.lowerBound]) } ?? subject }
            // git's own `Revert "<subject>"`: the title inside it, not cut at its colon.
            if subject.hasPrefix("Revert \""), subject.hasSuffix("\"") {
                return "Revert \u{201C}\(short(String(subject.dropFirst(8).dropLast())))\u{201D}"
            }
            return short(subject)
        }
        let texts = requests.map { ChangeLedger.firstLine($0.text) }
        return texts.first { $0.count > 24 } ?? texts.first ?? ""
    }
}

/// Builds changes from what sessions did and what git has. Pure, so it's tested without a hook
/// or a repository.
enum ChangeLedger {
    /// How far a commit's time may be from the command that made it: the hook's clock counts
    /// whole seconds.
    static let slack: TimeInterval = 2

    /// The changes, newest first.
    static func build(events: [LedgerEvent], commits: [Change.Commit]) -> [Change] {
        let events = events.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)

        // A commit is a session's when it was made while that session's `git commit` ran. One
        // made while two sessions' commands ran is nobody's: shown as it is, not guessed.
        var lastSeen: [String: Date] = [:]
        var claims: [String: Set<Int>] = [:]
        for (index, event) in events.enumerated() {
            defer { lastSeen[event.session] = event.at }
            guard event.kind == .command, event.ok == true, isCommit(event.text) else { continue }
            // Without a duration, from the session's previous event on.
            let start = event.duration.map { event.at.addingTimeInterval(-$0) } ?? lastSeen[event.session] ?? event.at
            let window = start.addingTimeInterval(-slack)...event.at.addingTimeInterval(slack)
            for commit in commits where window.contains(commit.at) { claims[commit.sha, default: []].insert(index) }
        }
        var commitsByEvent: [Int: [Change.Commit]] = [:]
        // A commit Side made for a session's change is that session's, whenever it was made.
        var claimed = Set(events.filter { $0.kind == .commit }.map(\.text))
        for commit in commits.sorted(by: { $0.at < $1.at }) where !claimed.contains(commit.sha) {
            guard let indices = claims[commit.sha], Set(indices.map { events[$0].session }).count == 1, let index = indices.min() else { continue }
            commitsByEvent[index, default: []].append(commit)
            claimed.insert(commit.sha)
        }

        var open: [String: Change] = [:]
        var changes: [Change] = []
        for (index, event) in events.enumerated() {
            // The request after a commit starts the next change; commits before it are one.
            if event.kind == .request, let current = open[event.session], !current.commits.isEmpty {
                changes.append(current)
                open[event.session] = nil
            }
            var change = open[event.session] ?? Change(session: event.session, agent: event.agent, startedAt: event.at, endedAt: event.at)
            change.endedAt = event.at
            switch event.kind {
            case .request:
                if change.requests.isEmpty { change.startSnapshot = event.snapshot }
                change.endSnapshot = nil
                change.requests.append(Change.Request(at: event.at, text: event.text))
            case .command:
                if let made = commitsByEvent[index] {
                    change.commits += made
                } else if let kind = evidenceKind(of: event.text) {
                    change.evidence.append(Change.Evidence(kind: kind, command: event.text, ok: event.ok ?? false, at: event.at))
                }
            case .edit:
                if !change.editedFiles.contains(event.text) { change.editedFiles.append(event.text) }
                change.lastEditAt = event.at
            case .turnEnd:
                if !event.text.isEmpty {
                    change.account = event.text
                    change.replies.append(event.text)
                }
                change.endSnapshot = event.snapshot
            case .commit:
                if let commit = commits.first(where: { $0.sha == event.text }) { change.commits.append(commit) }
            case .undone:
                // Taken back out of the files: it isn't a change any more, and what the session
                // does next starts another.
                open[event.session] = nil
                continue
            }
            open[event.session] = change
        }
        // A question that changed nothing isn't a change: no commit, no edit seen, and the
        // checkout the same after its turn as before (while a turn is under way, nobody knows).
        changes += open.values.filter { change in
            if !change.commits.isEmpty || !change.editedFiles.isEmpty { return true }
            guard let start = change.startSnapshot else { return false }
            return change.endSnapshot != start
        }
        // The record begins with its first event: commits from before it are the project's
        // history, not changes Side saw being made.
        let began = events.first?.at.addingTimeInterval(-slack)
        changes += commits.filter { commit in !claimed.contains(commit.sha) && began.map { commit.at >= $0 } ?? true }.map {
            Change(session: nil, agent: nil, commits: [$0], startedAt: $0.at, endedAt: $0.at)
        }
        return changes.sorted { ($0.endedAt, $0.startedAt) > ($1.endedAt, $1.startedAt) }
    }

    static func isCommit(_ command: String) -> Bool {
        command.range(of: #"\bgit\b[^\n|;&]*\bcommit\b"#, options: .regularExpression) != nil
    }

    /// What a command is evidence of, if anything. Patterns for the common toolchains; a
    /// project's own are phase 5.
    static func evidenceKind(of command: String) -> Change.Evidence.Kind? {
        func has(_ pattern: String) -> Bool { command.range(of: pattern, options: .regularExpression) != nil }
        if has(#"xcodebuild\b[^\n|;&]*\btest\b|\b(swift|cargo|go|npm|pnpm|yarn|bun|deno|mix|gradle|dotnet) (run )?test\b|\b(pytest|jest|vitest|rspec|phpunit)\b|scripts/test\b|\bmake test\b"#) { return .test }
        if has(#"\b(eslint|swiftlint|tsc|mypy|ruff|clippy|typecheck|lint)\b|uitest|check-[\w-]+\.sh"#) { return .check }
        if has(#"\bxcodebuild\b|\b(swift|cargo|go|npm|pnpm|yarn|bun|gradle|dotnet) (run )?build\b|\bmake\b"#) { return .build }
        return nil
    }

    static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }
}

/// What a change touched: its files, with the lines added and removed in each.
struct Footprint: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let path: String
        var added: Int
        var removed: Int
    }

    struct Area: Equatable, Sendable {
        /// The top-level folder, or "" for files at the root.
        let name: String
        var files: [File]
    }

    var files: [File] = []
    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }

    /// The files by top-level folder, the folder with the most files first.
    var areas: [Area] {
        var areas: [Area] = []
        for file in files {
            let name = file.path.contains("/") ? String(file.path.prefix { $0 != "/" }) : ""
            if let index = areas.firstIndex(where: { $0.name == name }) { areas[index].files.append(file) } else { areas.append(Area(name: name, files: [file])) }
        }
        return areas.enumerated().sorted { ($1.element.files.count, $0.offset) < ($0.element.files.count, $1.offset) }.map(\.element)
    }

    /// Adds `git diff --numstat` lines: a file seen before has its counts summed (a change of
    /// several commits); a binary file counts no lines.
    mutating func add(numstat: String) {
        for line in numstat.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, !parts[2].isEmpty else { continue }
            let added = Int(parts[0]) ?? 0, removed = Int(parts[1]) ?? 0
            if let index = files.firstIndex(where: { $0.path == parts[2] }) {
                files[index].added += added
                files[index].removed += removed
            } else {
                files.append(File(path: parts[2], added: added, removed: removed))
            }
        }
    }
}

extension Attribution.Checkout {
    /// The checkout's ledger, beside its attribution: never in the project's files.
    var ledger: URL { gitDirectory.appendingPathComponent("side/changes.jsonl") }
}

/// Keeps each checkout's events and reads its changes.
final class ChangeLedgerStore: @unchecked Sendable {
    static let shared = ChangeLedgerStore()
    static let didChangeNotification = Notification.Name("SideChangeLedgerDidChange")

    /// The most commits read for one checkout.
    static let commitLimit = 500
    private let queue = DispatchQueue(label: "side.change-ledger", qos: .utility)

    /// How long after it happened an event still gets a snapshot: one read later (Side wasn't
    /// running) would record the checkout as it is now, not as it was.
    static let snapshotWindow: TimeInterval = 30

    /// A hook event, into the ledger of the checkout its session is in. A request and a turn's
    /// end take a snapshot of the checkout with them.
    func note(_ event: HookEvent) {
        var events = LedgerEvent.from(event)
        guard !events.isEmpty, let cwd = event.cwd,
              let checkout = Attribution.checkout(of: URL(fileURLWithPath: cwd).appendingPathComponent("x")) else { return }
        queue.async {
            if let index = events.firstIndex(where: { $0.kind == .request || $0.kind == .turnEnd }),
               abs(event.at.timeIntervalSinceNow) < Self.snapshotWindow {
                events[index].snapshot = ChangeSnapshots.take(checkout)
            }
            Self.append(events, to: checkout)
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChangeNotification, object: nil) }
        }
    }

    /// The changes of the checkout `folder` is in, newest first, after everything noted so far.
    func changes(in folder: URL) -> [Change] {
        queue.sync {
            guard let checkout = Attribution.checkout(of: folder.appendingPathComponent("x")) else { return [] }
            let events = Self.events(in: checkout)
            var changes = ChangeLedger.build(events: events, commits: Self.commits(in: checkout, since: events.map(\.at).min()))
            if !ChangeSnapshots.applies(to: checkout) { for index in changes.indices { changes[index].plain = true } }
            return changes
        }
    }

    /// What `change` touched in the checkout `folder` is in: its commits' files, or for a change
    /// in progress what differs between the checkout when it began and when its last turn ended
    /// (now, while a turn is under way). In progress, that includes what anyone else changed
    /// there in the meantime.
    func footprint(of change: Change, in folder: URL) -> Footprint {
        queue.sync {
            var footprint = Footprint()
            guard let checkout = Attribution.checkout(of: folder.appendingPathComponent("x")) else { return footprint }
            if !change.commits.isEmpty {
                for commit in change.commits {
                    footprint.add(numstat: GitPaths.runGitRaw(["show", "--numstat", "--no-renames", "--format=", commit.sha], cwd: checkout.root.path).output)
                }
            } else if let start = change.startSnapshot, let end = change.endSnapshot ?? ChangeSnapshots.take(checkout) {
                footprint.add(numstat: ChangeSnapshots.numstat(checkout, from: start, to: end))
            }
            return footprint
        }
    }

    /// `change` as one `git diff`: its commits in order, or for a change in progress what
    /// differs between the checkout when it began and when its last turn ended (now, while a
    /// turn is under way).
    func diff(of change: Change, in folder: URL) -> String {
        queue.sync {
            guard let checkout = Attribution.checkout(of: folder.appendingPathComponent("x")) else { return "" }
            var text = ""
            if !change.commits.isEmpty {
                text = change.commits.map { GitPaths.runGitRaw(["show", "--no-color", "--no-ext-diff", "--format=", $0.sha], cwd: checkout.root.path).output }
                    .filter { !$0.isEmpty }.joined(separator: "\n")
            } else if let start = change.startSnapshot, let end = change.endSnapshot ?? ChangeSnapshots.take(checkout) {
                text = ChangeSnapshots.diff(checkout, from: start, to: end)
            }
            // Without its last newline, as the diff's reader expects.
            while text.hasSuffix("\n") { text.removeLast() }
            return text
        }
    }

    /// What's worth a look in `change` (`ChangeSignals`) and which of its files needn't be read
    /// (`ChangeReading`): from the record, and from its diff unless that is too large to read
    /// (`lines`, its footprint's).
    func look(of change: Change, in folder: URL, lines: Int) -> ChangeLook {
        guard lines <= ChangeSignals.lineLimit else { return ChangeLook(signals: ChangeSignals.read(change, diff: nil)) }
        let text = diff(of: change, in: folder)
        let plan = ChangeReading.plan(text)
        let parsed = UnifiedDiff.parse(text)
        return ChangeLook(signals: ChangeSignals.read(change, diff: parsed), files: plan.files, skipped: plan.skipped, newTests: ChangeSignals.newTests(in: parsed))
    }

    /// Takes `change` back out (`ChangeActions.undo`); an undone change in progress leaves the
    /// ledger with it.
    func undo(_ change: Change, in folder: URL) -> Result<Void, ChangeActions.Refusal> {
        queue.sync {
            guard let checkout = Attribution.checkout(of: folder.appendingPathComponent("x")) else { return .failure(.nothingToDo) }
            let result = ChangeActions.undo(change, in: checkout)
            if case .success = result, change.inProgress, let session = change.session {
                Self.append([LedgerEvent(kind: .undone, at: Date(), session: session, agent: change.agent ?? "", text: "")], to: checkout)
            }
            Self.changed()
            return result
        }
    }

    /// Commits a change in progress (`ChangeActions.commit`); the commit is recorded as its
    /// session's, so the change becomes a committed one and no stray commit is listed.
    func commit(_ change: Change, message: String, in folder: URL) -> Result<Void, ChangeActions.Refusal> {
        queue.sync {
            guard let checkout = Attribution.checkout(of: folder.appendingPathComponent("x")) else { return .failure(.nothingToDo) }
            let result = ChangeActions.commit(change, message: message, in: checkout)
            if case .success(let sha) = result, let session = change.session {
                Self.append([LedgerEvent(kind: .commit, at: Date(), session: session, agent: change.agent ?? "", text: sha)], to: checkout)
            }
            Self.changed()
            return result.map { _ in () }
        }
    }

    private static func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChangeNotification, object: nil) }
    }

    private static func append(_ events: [LedgerEvent], to checkout: Attribution.Checkout) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let lines = events.compactMap { try? encoder.encode($0) }.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }
        try? FileManager.default.createDirectory(at: checkout.ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: checkout.ledger) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lines)
        } else {
            try? lines.write(to: checkout.ledger)
        }
    }

    private static func events(in checkout: Attribution.Checkout) -> [LedgerEvent] {
        guard let data = try? Data(contentsOf: checkout.ledger) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(LedgerEvent.self, from: $0) }
    }

    /// The checkout's commits since the ledger began (an hour before, for a commit under way),
    /// newest first. None for a folder that isn't a repository: its history is Side's own.
    private static func commits(in checkout: Attribution.Checkout, since: Date?) -> [Change.Commit] {
        guard let since, FileManager.default.fileExists(atPath: checkout.root.appendingPathComponent(".git").path) else { return [] }
        let log = GitPaths.runGitRaw(["log", "-n", String(commitLimit), "--since=\(Int(since.timeIntervalSince1970) - 3600)", "--format=%H%x1f%ct%x1f%an%x1f%s"], cwd: checkout.root.path)
        guard log.success else { return [] }
        return log.output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, let seconds = TimeInterval(parts[1]) else { return nil }
            return Change.Commit(sha: parts[0], at: Date(timeIntervalSince1970: seconds), author: parts[2], subject: parts[3])
        }
    }
}

/// What Side says of a change beyond its evidence: what's worth a look, and what needn't be read.
struct ChangeLook: Equatable, Sendable {
    var signals: [ChangeSignal] = []
    var files = 0
    var skipped: [ChangeReading.Skipped] = []
    /// The tests it adds, by name.
    var newTests: [String] = []
    var isEmpty: Bool { signals.isEmpty && skipped.isEmpty && newTests.isEmpty }
}

/// When you last looked at each checkout's changes (what came after is new), and which of them
/// you marked understood.
final class ChangesSeen: @unchecked Sendable {
    static let shared = ChangesSeen(defaults: .standard)
    private static let key = "changes.seen"
    private static let understoodKey = "changes.understood"
    private static let openedKey = "changes.opened"
    /// The most changes remembered as understood, or as opened, per checkout; the oldest marks go first.
    static let understoodLimit = 500

    func understood(in root: URL) -> Set<String> { marks(Self.understoodKey, in: root) }
    func setUnderstood(_ id: String, _ understood: Bool, in root: URL) { mark(Self.understoodKey, id, understood, in: root) }

    /// The changes whose page you've opened here: what a push can say you haven't looked at.
    func opened(in root: URL) -> Set<String> { marks(Self.openedKey, in: root) }
    func setOpened(_ id: String, in root: URL) { mark(Self.openedKey, id, true, in: root) }

    private func marks(_ key: String, in root: URL) -> Set<String> {
        Set(defaults.dictionary(forKey: key)?[root.standardizedFileURL.path] as? [String] ?? [])
    }

    private func mark(_ key: String, _ id: String, _ on: Bool, in root: URL) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        var ids = (all[root.standardizedFileURL.path] as? [String] ?? []).filter { $0 != id }
        if on { ids.append(id) }
        all[root.standardizedFileURL.path] = Array(ids.suffix(Self.understoodLimit))
        defaults.set(all, forKey: key)
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    func date(for root: URL) -> Date? {
        (defaults.dictionary(forKey: Self.key)?[root.standardizedFileURL.path] as? Double).map(Date.init(timeIntervalSince1970:))
    }

    func look(at root: URL, now: Date = Date()) {
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        all[root.standardizedFileURL.path] = now.timeIntervalSince1970
        defaults.set(all, forKey: Self.key)
    }
}
