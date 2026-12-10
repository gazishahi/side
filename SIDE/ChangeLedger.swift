import Foundation
import SideAgents

/// One thing a session did, as the ledger keeps it (SIDE_RFC_CHANGES_LEDGER.md, phase 1): a
/// request, a shell command and how it ended, an edit, or a turn's end. One JSON line each.
struct LedgerEvent: Codable, Equatable {
    enum Kind: String, Codable {
        case request, command, edit, turnEnd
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
struct Change: Equatable {
    struct Request: Equatable {
        let at: Date
        let text: String
    }

    struct Evidence: Equatable {
        enum Kind: String {
            case test, build, check
        }
        let kind: Kind
        let command: String
        let ok: Bool
        let at: Date
    }

    struct Commit: Equatable {
        let sha: String
        let at: Date
        let author: String
        let subject: String
    }

    /// What the evidence amounts to, said literally: nothing here means "correct".
    enum Verdict: Equatable {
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
    /// What the agent said when its last turn ended, when the hook carries it.
    var account = ""
    var startedAt: Date
    var endedAt: Date
    var lastEditAt: Date?

    var inProgress: Bool { commits.isEmpty }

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
            return subject.range(of: ": ").map { String(subject[..<$0.lowerBound]) } ?? subject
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
        var claimed: Set<String> = []
        for commit in commits.sorted(by: { $0.at < $1.at }) {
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
                if !event.text.isEmpty { change.account = event.text }
            }
            open[event.session] = change
        }
        // A question that changed nothing isn't a change.
        changes += open.values.filter { !$0.commits.isEmpty || !$0.editedFiles.isEmpty }
        changes += commits.filter { !claimed.contains($0.sha) }.map {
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

    /// A hook event, into the ledger of the checkout its session is in.
    func note(_ event: HookEvent) {
        let events = LedgerEvent.from(event)
        guard !events.isEmpty, let cwd = event.cwd,
              let checkout = Attribution.checkout(of: URL(fileURLWithPath: cwd).appendingPathComponent("x")) else { return }
        queue.async {
            Self.append(events, to: checkout)
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChangeNotification, object: nil) }
        }
    }

    /// The changes of the checkout `folder` is in, newest first, after everything noted so far.
    func changes(in folder: URL) -> [Change] {
        queue.sync {
            guard let checkout = Attribution.checkout(of: folder.appendingPathComponent("x")) else { return [] }
            let events = Self.events(in: checkout)
            return ChangeLedger.build(events: events, commits: Self.commits(in: checkout, since: events.map(\.at).min()))
        }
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
