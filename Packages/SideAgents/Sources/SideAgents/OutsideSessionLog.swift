import Foundation

/// Side's own record of a conversation with an outside agent (`SIDE_RFC_BYO_HARNESS.md` step 5,
/// D5): what Think showed, one JSON line per entry, appended as the conversation goes, plus the
/// agent's session id so the agent's own session can be reopened (`session/load`).
///
/// It is a record of what Side rendered, not the agent's transcript: the agent keeps that
/// itself. Resolved cards are stored as their outcome (an approval card becomes "Allowed"), since
/// nothing is left to decide once a turn has ended. Tool and failure text passes through
/// `SecretRedactor`, as Heron's tool results do. A picture the user sent is kept in its record,
/// base64, so it goes wherever the record goes (ADR 0003).
enum OutsideSessionLog {
    struct Record: Codable, Equatable {
        enum Kind: String, Codable { case header, user, image, question, cursor, assistant, thinking, tool, meta, failure, checkpoint, command, subagent, compaction }
        var kind: Kind
        var text: String = ""
        var detail: String?
        var checkpointId: UUID?
        /// On a header: the conversation and the agent's session it belongs to.
        var conversationId: UUID?
        var agentId: String?
        var agentSessionId: String?
        /// On a command: how it ended ("finished", "failed", "stopped") and its exit code.
        var outcome: String?
        var exitCode: Int?
        /// On a tool (step 4): its kind and status, and its files with their lines. A record
        /// without them is a tool line from before, read as one.
        var toolKind: String?
        var toolStatus: String?
        var paths: [String]?
        var lines: [Int?]?
        /// An edit's diffs, kept while they're small (`toolDiffsKept`); a larger edit reads back
        /// as its line.
        var diffs: [ToolDiff]?
        /// On a subagent: its type, what it was asked, and its steps (tools and commands) as
        /// records of their own. Its task is `text`, its report `detail`.
        var subagentType: String?
        var prompt: String?
        var steps: [Record]?
        /// On a command: started to run on in the background.
        var background: Bool?
        /// On a compaction: what the context went from and to, and whether it was automatic.
        var tokensBefore: Int?
        var tokensAfter: Int?
        var automatic: Bool?
        var at = Date()
    }

    struct ToolDiff: Codable, Equatable {
        var path: String
        var oldText: String?
        var newText: String
    }

    static let toolDiffsKept = 64 * 1024

    struct Contents {
        var conversationId: UUID?
        var agentSessionId: String?
        var entries: [RunTranscriptEntry] = []
        /// The agent's position before a user message (an ACP session cursor), by the message's
        /// index in `entries`: where the conversation can be forked to edit that message.
        var cursors: [Int: String] = [:]
    }

    static func read(_ url: URL) -> Contents {
        var contents = Contents()
        guard let data = try? Data(contentsOf: url) else { return contents }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Line by line: a truncated last line (a kill mid-write) costs that line, not the file.
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            guard let record = try? decoder.decode(Record.self, from: line) else { continue }
            switch record.kind {
            case .header:
                contents.conversationId = record.conversationId ?? contents.conversationId
                contents.agentSessionId = record.agentSessionId ?? contents.agentSessionId
            case .cursor:
                // Written when the agent announced it, after its message's own record.
                if let index = contents.entries.lastIndex(where: { if case .userText = $0.kind { return true } else { return false } }) {
                    contents.cursors[index] = record.text
                }
            default:
                if let kind = entryKind(record) { contents.entries.append(RunTranscriptEntry(kind: kind, createdAt: record.at)) }
            }
        }
        return contents
    }

    /// The last record of a kind, reading the file from its end (a window at a time), so a
    /// long conversation isn't read whole to find its latest answer.
    static func lastRecord(of kind: Record.Kind, in url: URL, window: Int = 64 * 1024) -> Record? {
        var found: Record?
        scanBackwards(url, window: window, cheapFilter: "\"\(kind.rawValue)\"") { record in
            guard record.kind == kind else { return false }
            found = record
            return true
        }
        return found
    }

    /// What the agent said in the turn that made a checkpoint: the last assistant text before
    /// the checkpoint's record, within that turn (it stops at the turn's prompt).
    static func account(forCheckpoint id: UUID, in url: URL, window: Int = 64 * 1024) -> Record? {
        var seenCheckpoint = false
        var found: Record?
        scanBackwards(url, window: window, cheapFilter: nil) { record in
            if !seenCheckpoint {
                seenCheckpoint = record.kind == .checkpoint && record.checkpointId == id
                return false
            }
            switch record.kind {
            case .assistant where !record.text.isEmpty: found = record; return true
            case .user, .checkpoint, .header: return true
            default: return false
            }
        }
        return found
    }

    /// Records from the end of the file back, until `visit` says stop. `cheapFilter` skips
    /// lines without that text before decoding them.
    private static func scanBackwards(_ url: URL, window: Int, cheapFilter: String?, visit: (Record) -> Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let filter = cheapFilter.map { Data($0.utf8) }
        var end = size
        var carry = Data()
        while end > 0 {
            let start = end > UInt64(window) ? end - UInt64(window) : 0
            try? handle.seek(toOffset: start)
            guard var chunk = try? handle.read(upToCount: Int(end - start)) else { return }
            chunk.append(carry)
            var lines = chunk.split(separator: 0x0A, omittingEmptySubsequences: false)
            // The first line may be cut off by the window; it's read whole with the next one.
            carry = start > 0 ? Data(lines.removeFirst()) : Data()
            for line in lines.reversed() where !line.isEmpty {
                if let filter, line.range(of: filter) == nil { continue }
                guard let record = try? decoder.decode(Record.self, from: line) else { continue }
                if visit(record) { return }
            }
            end = start
        }
    }

    /// The agent a record belongs to, from its header (the first line).
    static func agentId(in url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096), let line = data.split(separator: 0x0A).first else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Record.self, from: line))?.agentId
    }

    @discardableResult
    static func append(_ records: [Record], to url: URL) -> Bool {
        guard !records.isEmpty else { return true }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for record in records {
            guard let line = try? encoder.encode(record) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: .atomic)
            }
            return true
        } catch {
            return false
        }
    }

    static let commandOutputKept = 64 * 1024

    /// A finished entry as a record, or nil for what isn't worth keeping (a card still open).
    static func record(for entry: RunTranscriptEntry) -> Record? {
        let redact = SecretRedactor.redacted
        var record: Record
        switch entry.kind {
        case .userText(let text): record = Record(kind: .user, text: text)
        case .userImage(let data): record = Record(kind: .image, text: data.base64EncodedString())
        case .assistantText(let text): record = Record(kind: .assistant, text: text)
        case .thinking(let text): record = Record(kind: .thinking, text: text)
        case .toolCall(let name, let summary): record = Record(kind: .tool, text: name, detail: redact(summary))
        case .agentTool(let tool):
            record = Record(kind: .tool, text: tool.title, detail: redact(tool.result))
            record.toolKind = tool.kind.rawValue
            record.toolStatus = tool.status.rawValue
            record.paths = tool.locations.map(\.path)
            record.lines = tool.locations.map(\.line)
            let size = tool.diffs.reduce(0) { $0 + ($1.oldText?.utf8.count ?? 0) + $1.newText.utf8.count }
            if !tool.diffs.isEmpty, size <= toolDiffsKept {
                record.diffs = tool.diffs.map { ToolDiff(path: $0.path, oldText: $0.oldText.map(redact), newText: redact($0.newText)) }
            }
        case .meta(let text): record = Record(kind: .meta, text: text)
        case .failure(let text): record = Record(kind: .failure, text: redact(text))
        case .checkpoint(let id, let text): record = Record(kind: .checkpoint, text: text, checkpointId: id)
        case .question(let question):
            // Settled only: the question, and how it ended ("Postgres", "Skipped").
            guard let ended = question.outcomeText else { return nil }
            record = Record(kind: .question, text: question.message, detail: ended)
        case .permissionRequest(let presentation):
            guard let chosen = presentation.chosenOptionName else { return nil }
            record = Record(kind: .tool, text: presentation.title, detail: " · \(chosen)")
        case .proposal(let presentation):
            guard let resolution = presentation.resolution else { return nil }
            record = Record(kind: .tool, text: "Edit \(presentation.edit.relativePath)", detail: " · \(resolution.label.text)")
        case .agentCommand(let command):
            // The last 64 KB of output: enough to read what it ended with, without a long log
            // making the record heavy.
            let output = command.output.utf8.count > commandOutputKept
                ? String(decoding: command.output.utf8.suffix(commandOutputKept), as: UTF8.self) : command.output
            record = Record(kind: .command, text: command.command, detail: redact(output))
            if command.runsInBackground { record.background = true }
            switch command.state {
            case .running: return nil
            case .finished(let code): record.outcome = "finished"; record.exitCode = code
            case .failed(let code): record.outcome = "failed"; record.exitCode = code
            case .stopped: record.outcome = "stopped"
            }
        case .agentCompaction(let compaction):
            guard !compaction.isRunning else { return nil }
            record = Record(kind: .compaction)
            record.tokensBefore = compaction.tokensBefore
            record.tokensAfter = compaction.tokensAfter
            record.automatic = compaction.automatic ? true : nil
        case .subagent(let subagent):
            guard !subagent.isRunning else { return nil }
            record = Record(kind: .subagent, text: subagent.title, detail: redact(subagent.report))
            record.subagentType = subagent.agentType
            record.prompt = subagent.prompt
            record.outcome = subagent.state == .failed ? "failed" : subagent.state == .stopped ? "stopped" : "finished"
            record.steps = subagent.steps.compactMap { step in
                switch step {
                case .command(let command): return Self.record(for: RunTranscriptEntry(kind: .agentCommand(command), createdAt: entry.createdAt))
                case .tool(let tool): return Self.record(for: RunTranscriptEntry(kind: .agentTool(tool), createdAt: entry.createdAt))
                }
            }
        default:
            return nil
        }
        record.at = entry.createdAt
        return record
    }

    private static func entryKind(_ record: Record) -> RunTranscriptEntry.Kind? {
        switch record.kind {
        case .header: return nil
        case .user: return .userText(record.text)
        case .image: return Data(base64Encoded: record.text).map { .userImage($0) }
        case .cursor: return nil
        case .question: return .question(QuestionPresentation(message: record.text, fields: [], outcome: .answered(record.detail ?? "")))
        case .assistant: return .assistantText(record.text)
        case .thinking: return .thinking(record.text)
        case .tool:
            guard let kind = record.toolKind else { return .toolCall(name: record.text, summary: record.detail ?? "") }
            let paths = record.paths ?? [], lines = record.lines ?? []
            return .agentTool(AgentToolPresentation(
                kind: AgentToolPresentation.Kind(rawValue: kind) ?? .other, title: record.text,
                locations: paths.indices.map { AgentToolPresentation.Location(path: paths[$0], line: lines.indices.contains($0) ? lines[$0] : nil) },
                status: record.toolStatus.flatMap(AgentToolPresentation.Status.init(rawValue:)) ?? .completed,
                result: record.detail ?? "",
                diffs: (record.diffs ?? []).map { AgentToolPresentation.Diff(path: $0.path, oldText: $0.oldText, newText: $0.newText) }))
        case .meta: return .meta(record.text)
        case .failure: return .failure(record.text)
        case .checkpoint: return record.checkpointId.map { .checkpoint(id: $0, text: record.text) }
        case .command:
            let state: AgentCommandPresentation.State
            switch record.outcome {
            case "failed": state = .failed(exitCode: record.exitCode)
            case "stopped": state = .stopped
            default: state = .finished(exitCode: record.exitCode)
            }
            var command = AgentCommandPresentation(command: record.text, output: record.detail ?? "", state: state)
            command.runsInBackground = record.background == true
            return .agentCommand(command)
        case .compaction:
            return .agentCompaction(CompactionPresentation(isRunning: false, automatic: record.automatic == true,
                                                           tokensBefore: record.tokensBefore, tokensAfter: record.tokensAfter))
        case .subagent:
            let steps = (record.steps ?? []).compactMap { step -> SubagentPresentation.Step? in
                switch entryKind(step) {
                case .agentCommand(let command)?: return .command(command)
                case .agentTool(let tool)?: return .tool(tool)
                default: return nil
                }
            }
            let state: SubagentPresentation.State = record.outcome == "failed" ? .failed : record.outcome == "stopped" ? .stopped : .finished
            return .subagent(SubagentPresentation(title: record.text, agentType: record.subagentType, prompt: record.prompt ?? "",
                                                  state: state, report: record.detail ?? "", steps: steps))
        }
    }
}
