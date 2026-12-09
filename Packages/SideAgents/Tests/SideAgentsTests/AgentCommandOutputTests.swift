import XCTest
@testable import SideAgents

/// An outside agent's command output as it arrives (SIDE_RFC_LIVE_COMMAND_OUTPUT.md).
@MainActor
final class AgentCommandOutputTests: XCTestCase {
    func testColourEscapesGoAndProgressLinesSettle() {
        var command = AgentCommandPresentation(command: "npm test")
        command.appendOutput("\u{1B}[32m✓\u{1B}[0m auth\r\n")
        command.appendOutput("Downloading 10%\rDownloading 50%\r")
        command.appendOutput("Downloading 100%\nDone\n")
        XCTAssertEqual(command.output, "✓ auth\nDownloading 100%\nDone\n")
    }

    func testOutputIsBoundedFromTheFrontAtALine() {
        var command = AgentCommandPresentation(command: "yes")
        let line = String(repeating: "y", count: 99) + "\n"
        for _ in 0..<3000 { command.appendOutput(line) }
        XCTAssertLessThanOrEqual(command.output.utf8.count, AgentCommandPresentation.outputLimit)
        XCTAssertTrue(command.isTruncated)
        XCTAssertTrue(command.output.hasPrefix(String(repeating: "y", count: 99) + "\n"), "starts at a whole line")
    }

    func testDeltasThenAnExitFinishTheCommand() {
        var command = AgentCommandPresentation(command: "")
        ACPHarness.apply(["_meta": ["terminal_output_delta": ["terminal_id": "t", "data": "1\n"]]], to: &command)
        ACPHarness.apply(["_meta": ["terminal_output_delta": ["terminal_id": "t", "data": "2\n"]]], to: &command)
        XCTAssertEqual(command.state, .running)
        ACPHarness.apply(["status": "completed", "_meta": ["terminal_exit": ["terminal_id": "t", "exit_code": 0, "signal": NSNull()]]], to: &command)
        XCTAssertEqual(command.output, "1\n2\n")
        XCTAssertEqual(command.state, .finished(exitCode: 0))
    }

    func testANonzeroExitFails() {
        var command = AgentCommandPresentation(command: "")
        ACPHarness.apply(["status": "completed", "_meta": ["terminal_output": ["terminal_id": "t", "data": "boom\n"], "terminal_exit": ["terminal_id": "t", "exit_code": 2, "signal": NSNull()]]], to: &command)
        XCTAssertEqual(command.state, .failed(exitCode: 2))
        XCTAssertEqual(command.output, "boom\n")
    }

    func testAnAgentThatStreamsNothingStillShowsItsResult() {
        var command = AgentCommandPresentation(command: "ls")
        ACPHarness.apply(["status": "completed", "content": [["type": "content", "content": ["type": "text", "text": "a.txt\nb.txt"]]]], to: &command)
        XCTAssertEqual(command.output, "a.txt\nb.txt")
        XCTAssertEqual(command.state, .finished(exitCode: nil))
    }

    func testTheCommandLineDropsAShellWrapper() {
        XCTAssertEqual(ACPHarness.commandLine(["command": "npm test"]), "npm test")
        XCTAssertEqual(ACPHarness.commandLine(["command": ["bash", "-lc", "make -j8"]]), "make -j8")
        XCTAssertEqual(ACPHarness.commandLine(["command": ["git", "status"]]), "git status")
        XCTAssertNil(ACPHarness.commandLine(["description": "x"]))
    }

    func testAFinishedCommandIsKeptInTheRecord() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("command-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let running = RunTranscriptEntry(kind: .agentCommand(AgentCommandPresentation(command: "sleep 9")))
        XCTAssertNil(OutsideSessionLog.record(for: running), "written once it ends")
        let done = RunTranscriptEntry(kind: .agentCommand(AgentCommandPresentation(command: "make", output: "error: x\n", state: .failed(exitCode: 2))))
        OutsideSessionLog.append([try XCTUnwrap(OutsideSessionLog.record(for: done))], to: url)
        guard case .agentCommand(let read)? = OutsideSessionLog.read(url).entries.first?.kind else { return XCTFail("no command") }
        XCTAssertEqual(read.command, "make")
        XCTAssertEqual(read.output, "error: x\n")
        XCTAssertEqual(read.state, .failed(exitCode: 2))
    }

    /// Step 4: a tool's kind, files and lines survive the record; a tool line written before
    /// them still reads as one.
    func testAToolIsKeptWithItsFilesAndAnOldOneStillReads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tool-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let tool = AgentToolPresentation(kind: .read, title: "Read Pill.swift", locations: [.init(path: "SIDE/Pill.swift", line: 12), .init(path: "README.md")], status: .failed, result: "No such file",
                                         diffs: [.init(path: "SIDE/Pill.swift", oldText: "a\n", newText: "b\n"), .init(path: "New.swift", oldText: nil, newText: "new\n")])
        OutsideSessionLog.append([try XCTUnwrap(OutsideSessionLog.record(for: RunTranscriptEntry(kind: .agentTool(tool)))),
                                  OutsideSessionLog.Record(kind: .tool, text: "Read README.md", detail: " · ✓ done")], to: url)
        let entries = OutsideSessionLog.read(url).entries
        guard case .agentTool(let read)? = entries.first?.kind else { return XCTFail("no tool") }
        XCTAssertEqual(read, tool)
        guard case .toolCall(let name, let summary)? = entries.last?.kind else { return XCTFail("no old tool line") }
        XCTAssertEqual(name + summary, "Read README.md · ✓ done")
    }

    /// A subagent is kept with its task, type, report and steps, once it has ended.
    func testASubagentIsKeptWithItsSteps() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("subagent-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        var subagent = SubagentPresentation(title: "Look around", agentType: "general-purpose", prompt: "List the files.")
        XCTAssertNil(OutsideSessionLog.record(for: RunTranscriptEntry(kind: .subagent(subagent))), "written once it ends")
        subagent.steps = [.command(AgentCommandPresentation(command: "ls", output: "a.txt", state: .finished(exitCode: 0))),
                          .tool(AgentToolPresentation(kind: .read, title: "Read a.txt", locations: [.init(path: "a.txt")], status: .completed))]
        subagent.state = .finished
        subagent.report = "Found a.txt."
        OutsideSessionLog.append([try XCTUnwrap(OutsideSessionLog.record(for: RunTranscriptEntry(kind: .subagent(subagent))))], to: url)
        guard case .subagent(let read)? = OutsideSessionLog.read(url).entries.first?.kind else { return XCTFail("no subagent") }
        XCTAssertEqual(read.title, "Look around")
        XCTAssertEqual(read.agentType, "general-purpose")
        XCTAssertEqual(read.prompt, "List the files.")
        XCTAssertEqual(read.report, "Found a.txt.")
        XCTAssertEqual(read.state, .finished)
        XCTAssertEqual(read.steps.count, 2)
        guard case .command(let command) = read.steps[0], case .tool(let tool) = read.steps[1] else { return XCTFail("steps") }
        XCTAssertEqual(command.command, "ls")
        XCTAssertEqual(command.output, "a.txt")
        XCTAssertEqual(tool.title, "Read a.txt")
        XCTAssertEqual(tool.locations.map(\.path), ["a.txt"])
    }

    /// A command started in the background (Claude Code's run_in_background) is reported done at
    /// once, its output where it went: it's marked as running on, with no output, and kept so.
    func testABackgroundCommandRunsOnAndIsKeptSo() throws {
        var command = AgentCommandPresentation(command: "python3 -m http.server 8765")
        ACPHarness.apply(["rawInput": ["command": "python3 -m http.server 8765", "run_in_background": true]], to: &command)
        ACPHarness.apply(["status": "completed", "rawOutput": "Command running in background with ID: bnzc05ar8. Output is being written to: /tmp/x.output"], to: &command)
        XCTAssertTrue(command.runsInBackground)
        XCTAssertEqual(command.output, "")
        XCTAssertEqual(command.state, .finished(exitCode: nil))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("background-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        OutsideSessionLog.append([try XCTUnwrap(OutsideSessionLog.record(for: RunTranscriptEntry(kind: .agentCommand(command))))], to: url)
        guard case .agentCommand(let read)? = OutsideSessionLog.read(url).entries.first?.kind else { return XCTFail("no command") }
        XCTAssertTrue(read.runsInBackground)
    }

    /// A compaction is kept with its counts once it's done; one in progress isn't.
    func testACompactionIsKeptWithItsCounts() throws {
        XCTAssertNil(OutsideSessionLog.record(for: RunTranscriptEntry(kind: .agentCompaction(CompactionPresentation(isRunning: true)))))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("compaction-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let done = CompactionPresentation(isRunning: false, automatic: true, tokensBefore: 180_000, tokensAfter: 21_000)
        OutsideSessionLog.append([try XCTUnwrap(OutsideSessionLog.record(for: RunTranscriptEntry(kind: .agentCompaction(done))))], to: url)
        guard case .agentCompaction(let read)? = OutsideSessionLog.read(url).entries.first?.kind else { return XCTFail("no compaction") }
        XCTAssertEqual(read, done)
    }
}
