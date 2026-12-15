import XCTest
@testable import Side
import SideAgents

/// Changes as the record of work (SIDE_RFC_CHANGES_LEDGER.md, phase 1): changes built from what
/// sessions did and what git has.
final class ChangeLedgerTests: XCTestCase {
    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + seconds) }

    private func event(_ kind: LedgerEvent.Kind, _ text: String, _ seconds: TimeInterval, session: String = "s1", ok: Bool? = nil, duration: Double? = nil, snapshot: String? = nil) -> LedgerEvent {
        LedgerEvent(kind: kind, at: at(seconds), session: session, agent: "claude", text: text, ok: ok, duration: duration, snapshot: snapshot)
    }

    private func commit(_ sha: String, _ seconds: TimeInterval, _ subject: String = "A subject") -> Change.Commit {
        Change.Commit(sha: sha, at: at(seconds), author: "t", subject: subject)
    }

    /// "Do it", "now fix this", "yes, commit" are one change, titled by its commit, with the
    /// tests that ran along the way.
    func testRequestsUpToACommitAreOneChange() {
        let events = [
            event(.request, "Make the pill count checkpoints of its own conversation", 0),
            event(.edit, "/repo/Pill.swift", 10),
            event(.command, "scripts/test.sh", 60, ok: false, duration: 40),
            event(.request, "Fix the failing test", 100),
            event(.edit, "/repo/PillTests.swift", 110),
            event(.command, "scripts/test.sh", 160, ok: true, duration: 40),
            event(.turnEnd, "The suite passes.", 165),
            event(.request, "Yes", 200),
            event(.command, "git add Pill.swift && git commit -qF msg.txt", 205, ok: true, duration: 1),
        ]
        let changes = ChangeLedger.build(events: events, commits: [commit("abc", 204, "The pill counts its own checkpoints: it summed every conversation's")])
        XCTAssertEqual(changes.count, 1)
        let change = changes[0]
        XCTAssertEqual(change.title, "The pill counts its own checkpoints")
        XCTAssertEqual(change.requests.map(\.text), ["Make the pill count checkpoints of its own conversation", "Fix the failing test", "Yes"])
        XCTAssertEqual(change.evidence.map(\.ok), [false, true])
        XCTAssertEqual(change.editedFiles, ["/repo/Pill.swift", "/repo/PillTests.swift"])
        XCTAssertEqual(change.commits.map(\.sha), ["abc"])
        XCTAssertEqual(change.account, "The suite passes.")
        XCTAssertEqual(change.verdict, .tested)
        XCTAssertFalse(change.inProgress)
    }

    /// Several commits before the next request are one change; the request after starts the
    /// next, which is in progress until it commits.
    func testTheRequestAfterACommitStartsTheNextChange() {
        let events = [
            event(.request, "Commit the fix and the docs separately, then run the tests", 0),
            event(.command, "git commit -m fix", 10, ok: true, duration: 1),
            event(.command, "git commit -m docs", 20, ok: true, duration: 1),
            event(.command, "swift test", 60, ok: true, duration: 30),
            event(.request, "Now rename the helper everywhere it is used", 100),
            event(.edit, "/repo/Helper.swift", 110),
        ]
        let changes = ChangeLedger.build(events: events, commits: [commit("two", 20), commit("one", 10)])
        XCTAssertEqual(changes.count, 2)
        XCTAssertTrue(changes[0].inProgress, "newest first")
        XCTAssertEqual(changes[0].title, "Now rename the helper everywhere it is used")
        XCTAssertEqual(changes[1].commits.map(\.sha), ["one", "two"])
        XCTAssertEqual(changes[1].evidence.count, 1, "tests run after the commit are still its evidence")
    }

    /// A commit made while two sessions' commit commands ran is nobody's; so is one no command
    /// explains. A question that changed nothing isn't a change.
    func testACommitIsClaimedOnlyWhenOneSessionCanHaveMadeIt() {
        let events = [
            event(.request, "Commit", 0, session: "s1"),
            event(.request, "Commit", 0, session: "s2"),
            event(.command, "git commit -qm a", 12, session: "s1", ok: true, duration: 4),
            event(.command, "git -C /repo commit -qm b", 13, session: "s2", ok: true, duration: 4),
            event(.request, "What does this function do?", 50, session: "s3"),
            event(.command, "git commit -m failed", 60, session: "s3", ok: false, duration: 1),
        ]
        let changes = ChangeLedger.build(events: events, commits: [commit("both", 10), commit("stray", 500), commit("failed", 60), commit("history", -3600)])
        XCTAssertEqual(changes.count, 3, "a commit from before the record began is history, not a change")
        XCTAssertTrue(changes.allSatisfy { $0.session == nil }, "\(changes.map(\.session))")
        XCTAssertEqual(Set(changes.flatMap(\.commits).map(\.sha)), ["both", "stray", "failed"])
    }

    func testACommandWithoutADurationReachesBackToTheSessionsLastEvent() {
        let events = [event(.request, "Commit it", 0), event(.command, "git commit -m x", 30, ok: true)]
        XCTAssertEqual(ChangeLedger.build(events: events, commits: [commit("abc", 15)]).first?.session, "s1")
    }

    func testTheVerdictSaysOnlyWhatHappened() {
        func verdict(_ events: [LedgerEvent]) -> Change.Verdict? {
            ChangeLedger.build(events: [event(.request, "Do it", 0), event(.edit, "/repo/a", 1)] + events, commits: []).first?.verdict
        }
        XCTAssertEqual(verdict([]), .nothingRun)
        XCTAssertEqual(verdict([event(.command, "xcodebuild -scheme Side build", 5, ok: true)]), .built)
        XCTAssertEqual(verdict([event(.command, "npm test", 5, ok: true)]), .tested)
        XCTAssertEqual(verdict([event(.command, "npm test", 5, ok: true), event(.command, "npm test", 9, ok: false)]), .failing)
        XCTAssertEqual(verdict([event(.command, "npm test", 5, ok: true), event(.edit, "/repo/a", 9)]), .editedAfterTest)
        XCTAssertEqual(verdict([event(.command, "ls -la", 5, ok: true)]), .nothingRun, "not every command is evidence")
    }

    func testCommandsAreReadForWhatTheyCheck() {
        XCTAssertEqual(ChangeLedger.evidenceKind(of: "xcodebuild -project SIDE.xcodeproj -scheme SIDE test -only-testing:SIDETests"), .test)
        XCTAssertEqual(ChangeLedger.evidenceKind(of: "cd Packages/Alloy && swift test"), .test)
        XCTAssertEqual(ChangeLedger.evidenceKind(of: "pnpm run build"), .build)
        XCTAssertEqual(ChangeLedger.evidenceKind(of: "cargo build --release"), .build)
        XCTAssertEqual(ChangeLedger.evidenceKind(of: "scripts/uitest/check-review-queue.sh"), .check)
        XCTAssertNil(ChangeLedger.evidenceKind(of: "git status --short"))
        XCTAssertTrue(ChangeLedger.isCommit("git add -A && git -c user.name=t commit -qm x"))
        XCTAssertFalse(ChangeLedger.isCommit("git log --oneline | grep commit"))
    }

    /// A change in progress is measured between the checkout at its first request and at its
    /// last turn's end; a turn that left the checkout as it found it changed nothing.
    func testAChangeInProgressKeepsTheSnapshotsItIsMeasuredBetween() {
        let asked = [event(.request, "What does this do?", 0, snapshot: "aaa"), event(.command, "grep -r login .", 5, ok: true), event(.turnEnd, "", 9, snapshot: "aaa")]
        XCTAssertTrue(ChangeLedger.build(events: asked, commits: []).isEmpty, "a question isn't a change")

        let edited = [event(.request, "Format everything", 0, snapshot: "aaa"), event(.command, "swift format -i .", 5, ok: true), event(.turnEnd, "", 9, snapshot: "bbb"),
                      event(.request, "And the tests", 20, snapshot: "bbb")]
        var change = ChangeLedger.build(events: edited, commits: []).first
        XCTAssertEqual(change?.startSnapshot, "aaa", "the first request's")
        XCTAssertNil(change?.endSnapshot, "a turn is under way")
        change = ChangeLedger.build(events: edited + [event(.turnEnd, "", 30, snapshot: "ccc")], commits: []).first
        XCTAssertEqual(change?.endSnapshot, "ccc")
        XCTAssertEqual(change?.startSnapshot, "aaa")
    }

    func testAFootprintSumsItsFilesAndGroupsThemByFolder() {
        var footprint = Footprint()
        footprint.add(numstat: "10\t2\tSIDE/Pill.swift\n3\t0\tREADME.md\n-\t-\tSIDE/Assets/mark.png\n")
        footprint.add(numstat: "5\t5\tSIDE/Pill.swift\n1\t0\tdocs/RFC.md")
        XCTAssertEqual(footprint.files.map(\.path), ["SIDE/Pill.swift", "README.md", "SIDE/Assets/mark.png", "docs/RFC.md"])
        XCTAssertEqual(footprint.files.first, Footprint.File(path: "SIDE/Pill.swift", added: 15, removed: 7))
        XCTAssertEqual(footprint.added, 19)
        XCTAssertEqual(footprint.removed, 7)
        XCTAssertEqual(footprint.areas.map(\.name), ["SIDE", "", "docs"])
        XCTAssertEqual(footprint.areas.first?.files.count, 2)
    }

    // MARK: In words (phase 2)

    private func change(_ events: [LedgerEvent], commits: [Change.Commit] = []) -> Change {
        ChangeLedger.build(events: [event(.request, "Do the thing that was asked for", 0), event(.edit, "/repo/a", 1)] + events, commits: commits)[0]
    }

    func testEvidenceIsSaidLiterally() {
        let tested = change([event(.command, "npm test", 5, ok: false), event(.command, "npm test", 9, ok: true), event(.command, "npm run build", 12, ok: true)])
        let lines = ChangeWords.evidence(tested) { _ in "14:02" }
        XCTAssertEqual(lines.map(\.kind), ["Tests", "Builds"])
        XCTAssertEqual(lines[0].text, "2 runs, 1 failed along the way; the last succeeded at 14:02")
        XCTAssertEqual(lines[1].text, "1 run; it succeeded at 14:02")
        XCTAssertEqual(lines[0].command, "npm test")
        XCTAssertEqual(ChangeWords.verdict(tested).text, "In progress \u{00B7} Tested")

        let stale = change([event(.command, "npm test", 5, ok: true), event(.edit, "/repo/a", 9)])
        XCTAssertEqual(ChangeWords.evidence(stale) { _ in "14:02" }.first?.text, "1 run; it succeeded at 14:02, before the last edit")
        XCTAssertEqual(ChangeWords.verdict(stale).state, .needsYou)
        XCTAssertTrue(ChangeWords.evidence(change([])).isEmpty)
        XCTAssertEqual(ChangeWords.verdict(change([])).text, "In progress \u{00B7} Nothing was run")
    }

    func testTheAccountIsTheCommitsOwnWordsThenTheLastReply() {
        let committed = change([event(.command, "git commit -m x", 20, ok: true, duration: 1), event(.turnEnd, "Done, committed.", 22)],
                               commits: [commit("abc", 20, "The pill counts its own: it summed every conversation's")])
        XCTAssertEqual(ChangeWords.account(committed), "It summed every conversation's")
        XCTAssertEqual(ChangeWords.verdict(committed).text, "Nothing was run")
        XCTAssertEqual(ChangeWords.account(change([event(.turnEnd, "I renamed the helper.", 5)])), "I renamed the helper.")
        XCTAssertEqual(ChangeWords.account(change([])), "It left no account.")
        let stray = ChangeLedger.build(events: [], commits: [commit("abc", 20, "Bump the version")])[0]
        XCTAssertEqual(ChangeWords.account(stray), "Committed by t outside any session Side saw.")
        XCTAssertEqual(ChangeWords.verdict(stray).text, "By commit only")
    }

    func testTheDigestCountsWhatIsNewSinceYouLooked() {
        let events = [
            event(.request, "Fix the first thing that broke", 0, session: "s1"), event(.edit, "/repo/a", 1, session: "s1"), event(.command, "npm test", 5, session: "s1", ok: true),
            event(.request, "Fix the second thing that broke", 100, session: "s2"), event(.edit, "/repo/b", 101, session: "s2"),
        ]
        let changes = ChangeLedger.build(events: events, commits: [commit("stray", 200)])
        XCTAssertEqual(ChangeWords.digest(changes, since: nil), "3 changes from 2 sessions. 1 was tested after its last edit; 1 ran nothing.")
        XCTAssertEqual(ChangeWords.digest(changes, since: at(50)), "Since you last looked: 2 changes from 1 session. 1 ran nothing.")
        XCTAssertEqual(ChangeWords.digest(changes, since: at(500)), "Nothing new since you last looked.")
        XCTAssertEqual(ChangeWords.digest([], since: nil), "")
    }

    func testChangesAreListedByDayAndSized() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day: TimeInterval = 86_400
        let changes = ChangeLedger.build(events: [], commits: [commit("c", 2 * day + 60), commit("b", day + 60), commit("a2", 120), commit("a1", 60)])
        let days = ChangeWords.days(changes, now: at(2 * day + 3600), calendar: calendar)
        XCTAssertEqual(days.map(\.changes.count), [1, 1, 2])
        XCTAssertEqual(Array(days.map(\.title).prefix(2)), ["Today", "Yesterday"])
        XCTAssertFalse(days[2].title.isEmpty)

        var footprint = Footprint()
        XCTAssertEqual(ChangeWords.size(footprint), "")
        footprint.add(numstat: "-\t-\ta.png\n-\t-\tb.png")
        XCTAssertEqual(ChangeWords.size(footprint), "2 files")
        footprint.add(numstat: "1200\t3\ta.swift")
        XCTAssertEqual(ChangeWords.size(footprint), "+1,200 \u{2212}3")
    }

    func testWhenYouLastLookedIsKeptPerCheckout() throws {
        let name = "changes-seen-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let seen = ChangesSeen(defaults: defaults)
        let here = URL(fileURLWithPath: "/tmp/a"), there = URL(fileURLWithPath: "/tmp/b")
        XCTAssertNil(seen.date(for: here))
        seen.look(at: here, now: at(10))
        XCTAssertEqual(ChangesSeen(defaults: defaults).date(for: here), at(10))
        XCTAssertNil(seen.date(for: there))
    }

    // MARK: From hooks, into a checkout

    private func hook(_ name: String, at seconds: TimeInterval, cwd: String, _ body: [String: Any] = [:]) -> HookEvent {
        var event: [String: Any] = ["hook_event_name": name, "session_id": "s1", "cwd": cwd]
        event.merge(body) { $1 }
        return HookEvent.parse(try! JSONSerialization.data(withJSONObject: ["side": ["agent": "claude", "ppid": 0, "at": seconds], "event": event]))!
    }

    /// The fields as Claude Code 2.1.339 sends them: a failed command is PostToolUseFailure, and
    /// both carry `duration_ms`.
    func testHookEventsBecomeLedgerEvents() {
        let failed = LedgerEvent.from(hook("PostToolUseFailure", at: 9, cwd: "/repo", ["tool_name": "Bash", "tool_input": ["command": "swift test"], "duration_ms": 2500, "error": "Exit code 1"]))
        XCTAssertEqual(failed.map(\.kind), [.command])
        XCTAssertEqual(failed.first?.ok, false)
        XCTAssertEqual(failed.first?.duration, 2.5)
        let shell = LedgerEvent.from(hook("PostToolUse", at: 9, cwd: "/repo", ["tool_name": "Bash", "tool_input": ["command": "swift format -i ."], "tool_response": ["bashEditDiff": ["changedFiles": ["a.txt"]]]]))
        XCTAssertEqual(shell.map(\.kind), [.command, .edit])
        XCTAssertEqual(shell.last?.text, "/repo/a.txt")
        XCTAssertEqual(LedgerEvent.from(hook("PostToolUse", at: 9, cwd: "/repo", ["tool_name": "Edit", "tool_input": ["file_path": "/repo/b.txt", "new_string": "x"]])).map(\.text), ["/repo/b.txt"])
        XCTAssertEqual(LedgerEvent.from(hook("UserPromptSubmit", at: 1, cwd: "/repo", ["prompt": "  Fix it\n"])).map(\.text), ["Fix it"])
        XCTAssertEqual(LedgerEvent.from(hook("Stop", at: 1, cwd: "/repo")).map(\.kind), [.turnEnd])
        XCTAssertTrue(LedgerEvent.from(hook("PostToolUse", at: 1, cwd: "/repo", ["tool_name": "Read", "tool_input": ["file_path": "/repo/b.txt"]])).isEmpty)
    }

    /// Kept in the checkout's git folder, and read back against the repository's real commits.
    func testACheckoutsLedgerIsKeptBesideItsRepositoryAndReadWithItsCommits() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        func git(_ arguments: [String]) { XCTAssertTrue(GitPaths.runGitRaw(["-c", "user.email=t@t", "-c", "user.name=t"] + arguments, cwd: repo.path).success, "\(arguments)") }
        git(["init", "-q", "-b", "main"])
        let start = Date().timeIntervalSince1970.rounded(.down)
        let store = ChangeLedgerStore()
        store.note(hook("UserPromptSubmit", at: start, cwd: repo.path, ["prompt": "Add the file, test it and commit"]))
        store.note(hook("PostToolUse", at: start, cwd: repo.path, ["tool_name": "Write", "tool_input": ["file_path": "a.txt", "content": "one\n"]]))
        store.note(hook("PostToolUse", at: start, cwd: repo.path, ["tool_name": "Bash", "tool_input": ["command": "swift test"], "duration_ms": 10]))
        git(["add", "-A"])
        git(["commit", "-qm", "The file exists: it didn't"])
        store.note(hook("PostToolUse", at: Date().timeIntervalSince1970.rounded(.down), cwd: repo.path, ["tool_name": "Bash", "tool_input": ["command": "git add -A && git commit -qm x"], "duration_ms": 900]))

        let changes = store.changes(in: repo)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.title, "The file exists")
        XCTAssertEqual(changes.first?.session, "s1")
        XCTAssertEqual(changes.first?.verdict, .tested)
        XCTAssertEqual(changes.first?.editedFiles.map { ($0 as NSString).lastPathComponent }, ["a.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/side/changes.jsonl").path))
        XCTAssertFalse(GitPaths.runGitRaw(["status", "--porcelain"], cwd: repo.path).output.contains("side"), "nothing of Side's in the project's files")
        XCTAssertEqual(store.footprint(of: try XCTUnwrap(changes.first), in: repo).files, [Footprint.File(path: "a.txt", added: 1, removed: 0)], "a committed change's files are its commits'")
    }

    /// Edits no event reports (a shell command's) are found between snapshots, and the real
    /// repository gains nothing: no refs, no objects, nothing in its status.
    func testAChangeInProgressIsMeasuredBetweenSnapshotsThatStayOutOfTheRepository() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "one\ntwo\n".write(to: repo.appendingPathComponent("Sources/a.txt"), atomically: true, encoding: .utf8)
        try "ignored.log\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        func git(_ arguments: [String]) -> String {
            let result = GitPaths.runGitRaw(["-c", "user.email=t@t", "-c", "user.name=t"] + arguments, cwd: repo.path)
            XCTAssertTrue(result.success, "\(arguments)")
            return result.output
        }
        _ = git(["init", "-q", "-b", "main"])
        _ = git(["add", "-A"])
        _ = git(["commit", "-qm", "init"])
        try "mine, not committed\n".write(to: repo.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let objectsBefore = git(["count-objects"])
        let store = ChangeLedgerStore()
        func now() -> TimeInterval { Date().timeIntervalSince1970.rounded(.down) }

        store.note(hook("UserPromptSubmit", at: now(), cwd: repo.path, ["prompt": "Rewrite the second line and add a helper"]))
        _ = store.changes(in: repo)
        // What a shell command would do: no edit event for any of it.
        try "one\nTWO\nthree\n".write(to: repo.appendingPathComponent("Sources/a.txt"), atomically: true, encoding: .utf8)
        try "helper\n".write(to: repo.appendingPathComponent("Sources/helper.txt"), atomically: true, encoding: .utf8)
        try "noise\n".write(to: repo.appendingPathComponent("ignored.log"), atomically: true, encoding: .utf8)
        store.note(hook("PostToolUse", at: now(), cwd: repo.path, ["tool_name": "Bash", "tool_input": ["command": "python3 rewrite.py"], "duration_ms": 10]))

        var change = try XCTUnwrap(store.changes(in: repo).first)
        XCTAssertTrue(change.inProgress)
        XCTAssertNil(change.endSnapshot)
        let underway = store.footprint(of: change, in: repo)
        XCTAssertEqual(underway.files, [Footprint.File(path: "Sources/a.txt", added: 2, removed: 1), Footprint.File(path: "Sources/helper.txt", added: 1, removed: 0)],
                       "against the checkout now; what was there before the request (notes.txt) and what git ignores aren't its")

        store.note(hook("Stop", at: now(), cwd: repo.path))
        change = try XCTUnwrap(store.changes(in: repo).first)
        XCTAssertNotNil(change.endSnapshot)
        XCTAssertNotEqual(change.endSnapshot, change.startSnapshot)
        try "later, by someone else\n".write(to: repo.appendingPathComponent("later.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(store.footprint(of: change, in: repo), underway, "a finished turn is measured to its end, not to now")

        XCTAssertEqual(git(["for-each-ref"]).split(separator: "\n").count, 1, "only main")
        XCTAssertEqual(git(["count-objects"]), objectsBefore, "no objects written to the repository")
        XCTAssertEqual(Set(git(["status", "--porcelain"]).split(separator: "\n").map { String($0.dropFirst(3)) }), ["Sources/a.txt", "Sources/helper.txt", "notes.txt", "later.txt"])
        XCTAssertEqual(git(["log", "--all", "--oneline"]).split(separator: "\n").count, 1)
    }
}
