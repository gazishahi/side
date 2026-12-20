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
        let reverted = ChangeLedger.build(events: [], commits: [commit("abc", 20, "Revert \"The pill counts its own: it summed every conversation's\"")])[0]
        XCTAssertEqual(reverted.title, "Revert \u{201C}The pill counts its own\u{201D}")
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

    // MARK: Acting on a change (phase 3)

    func testACommitMadeFromSideIsItsSessionsAndAnUndoneChangeIsGone() {
        let asked = [event(.request, "Add the logout helper to the session", 0), event(.edit, "/repo/a", 1), event(.turnEnd, "", 5)]
        let committed = ChangeLedger.build(events: asked + [event(.commit, "abc", 900)], commits: [commit("abc", 900, "Add the logout helper")])
        XCTAssertEqual(committed.count, 1, "not listed again as a commit nobody made")
        XCTAssertEqual(committed.first?.session, "s1")
        XCTAssertEqual(committed.first?.commits.map(\.sha), ["abc"])
        XCTAssertEqual(committed.first?.requests.count, 1)

        XCTAssertTrue(ChangeLedger.build(events: asked + [event(.undone, "", 10)], commits: []).isEmpty)
        let after = ChangeLedger.build(events: asked + [event(.undone, "", 10), event(.request, "Try it another way instead", 20), event(.edit, "/repo/b", 21)], commits: [])
        XCTAssertEqual(after.map(\.title), ["Try it another way instead"], "what the session does next is another change")
    }

    func testUnderstoodIsKeptPerCheckout() throws {
        let name = "changes-understood-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let seen = ChangesSeen(defaults: defaults)
        let here = URL(fileURLWithPath: "/tmp/a"), there = URL(fileURLWithPath: "/tmp/b")
        seen.setUnderstood("abc", true, in: here)
        seen.setUnderstood("def", true, in: here)
        XCTAssertEqual(ChangesSeen(defaults: defaults).understood(in: here), ["abc", "def"])
        XCTAssertTrue(seen.understood(in: there).isEmpty)
        seen.setUnderstood("abc", false, in: here)
        XCTAssertEqual(seen.understood(in: here), ["def"])
    }

    func testOpenedIsKeptPerCheckout() throws {
        let name = "changes-opened-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let seen = ChangesSeen(defaults: defaults)
        let here = URL(fileURLWithPath: "/tmp/a"), there = URL(fileURLWithPath: "/tmp/b")
        seen.setOpened("abc", in: here)
        seen.setOpened("abc", in: here)
        XCTAssertEqual(ChangesSeen(defaults: defaults).opened(in: here), ["abc"])
        XCTAssertTrue(seen.opened(in: there).isEmpty)
        XCTAssertTrue(seen.understood(in: here).isEmpty)
    }

    /// A push is the step that can't be taken back: it says what leaves and what nobody checked.
    func testAPushSaysWhatLeavesAndWhichOfItNobodyChecked() {
        let events = [
            event(.request, "Fix the first thing that broke", 0, session: "s1"), event(.edit, "/repo/a", 1, session: "s1"), event(.command, "npm test", 5, session: "s1", ok: true),
            event(.command, "git commit -qm first", 10, session: "s1", ok: true, duration: 1),
            event(.request, "Fix the second thing that broke", 100, session: "s2"), event(.edit, "/repo/b", 101, session: "s2"),
            event(.command, "git commit -qm second", 110, session: "s2", ok: true, duration: 1),
            event(.request, "And a third", 300, session: "s2"), event(.edit, "/repo/c", 301, session: "s2"),
        ]
        let changes = ChangeLedger.build(events: events, commits: [commit("aaa", 10, "First fix"), commit("bbb", 110, "Second fix"), commit("ccc", 200, "By hand")])
        XCTAssertEqual(Array(changes.map(\.id).dropFirst()), ["ccc", "bbb", "aaa"])
        var state = ChangeActions.PushState(branch: "main", remote: "origin", destination: "/tmp/there.git", unpushed: ["ccc", "bbb", "aaa"])
        let leaving = ChangeWords.unpushed(changes, commits: state.unpushed)
        XCTAssertEqual(leaving.map(\.id), ["ccc", "bbb", "aaa"], "the change in progress has nothing to push")
        XCTAssertEqual(ChangeWords.push(state, changes: leaving, opened: []),
                       "3 changes aren\u{2019}t on origin yet. 1 was tested after its last edit; 1 ran nothing. You haven\u{2019}t opened 1 that wasn\u{2019}t tested.")
        XCTAssertEqual(ChangeWords.push(state, changes: leaving, opened: ["bbb"]), "3 changes aren\u{2019}t on origin yet. 1 was tested after its last edit; 1 ran nothing.",
                       "a commit by hand is nobody's to have tested, and a tested change needn't be opened")
        XCTAssertEqual(ChangeWords.pushWarning(state, changes: leaving, opened: [], inProgress: 1),
                       "Publishes 3 changes (3 commits) to /tmp/there.git. Anyone with access to that repository can see them, and Side can\u{2019}t take a push back."
                       + "\n\nNot tested after its last edit, and not opened by you:\n\u{2022} Second fix (nothing was run)"
                       + "\n\n1 change in progress isn\u{2019}t committed and stays here.")
        XCTAssertFalse(ChangeWords.pushWarning(state, changes: leaving, opened: ["bbb"], inProgress: 0).contains("Not tested"))

        state.unpushed = ["ccc"]
        XCTAssertEqual(ChangeWords.push(state, changes: ChangeWords.unpushed(changes, commits: state.unpushed), opened: []), "1 change isn\u{2019}t on origin yet.")
        state.unpushed = ["older", "oldest"]
        XCTAssertEqual(ChangeWords.push(state, changes: ChangeWords.unpushed(changes, commits: state.unpushed), opened: []), "2 commits aren\u{2019}t on origin yet.",
                       "commits from before the record began are still pushed")
        state.remoteOnly = 2
        XCTAssertEqual(ChangeWords.push(state, changes: [], opened: []), "origin has 2 commits main doesn\u{2019}t. Bring them in before pushing.")
        state.unpushed = []
        XCTAssertEqual(ChangeWords.push(state, changes: [], opened: []), "")
    }

    func testWhatAPushWouldPublishIsReadFromTheRemotesRefs() throws {
        try repository { repo, git in
            XCTAssertNil(ChangeActions.pushState(cwd: repo.path), "no remote, nothing to push to")
            let there = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-remote.git")
            defer { try? FileManager.default.removeItem(at: there) }
            _ = git(["init", "-q", "--bare", there.path])
            _ = git(["remote", "add", "origin", there.path])
            let first = git(["rev-parse", "HEAD"])
            var state = try XCTUnwrap(ChangeActions.pushState(cwd: repo.path))
            XCTAssertEqual(state.branch, "main")
            XCTAssertEqual(state.remote, "origin")
            XCTAssertEqual(state.destination, there.path)
            XCTAssertEqual(state.unpushed, [first], "never pushed: everything the remote has no branch with")

            XCTAssertTrue(Publishing.push(branch: "main", remote: "origin", cwd: repo.path).succeeded)
            XCTAssertEqual(ChangeActions.pushState(cwd: repo.path)?.unpushed, [])
            try write(repo, "a.txt", "one\nTWO\nthree\n")
            _ = git(["commit", "-qam", "Shout the second line"])
            state = try XCTUnwrap(ChangeActions.pushState(cwd: repo.path))
            XCTAssertEqual(state.unpushed, [git(["rev-parse", "HEAD"])])
            XCTAssertEqual(state.remoteOnly, 0)

            // The remote moves on without this branch: its commit has to come in first.
            _ = git(["update-ref", "refs/remotes/origin/main", git(["commit-tree", "HEAD^{tree}", "-p", first, "-m", "Theirs"])])
            XCTAssertEqual(ChangeActions.pushState(cwd: repo.path)?.remoteOnly, 1)
            _ = git(["checkout", "-q", "--detach"])
            XCTAssertNil(ChangeActions.pushState(cwd: repo.path), "no branch checked out")
        }
    }

    func testWhatGitCouldNotApplyToIsNamed() {
        XCTAssertEqual(ChangeActions.failedPaths("error: patch failed: Sources/a.txt:3\nerror: Sources/a.txt: patch does not apply\nerror: b.txt: No such file or directory\nwarning: x"),
                       ["Sources/a.txt", "b.txt"])
    }

    /// A repository with one file and one commit; `git` runs in it as a person would.
    private func repository(_ body: (URL, ([String]) -> String) throws -> Void) throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-act-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try "one\ntwo\nthree\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let git: ([String]) -> String = { arguments in GitPaths.runGit(["-c", "user.email=t@t", "-c", "user.name=t"] + arguments, cwd: repo.path).output }
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "t"], ["config", "commit.gpgsign", "false"], ["add", "-A"]] { _ = git(arguments) }
        // Long before any record begins: history, not a change (a commit within the clock's
        // slack of the first event would be listed).
        let then = ["GIT_COMMITTER_DATE": "2020-01-01T00:00:00Z", "GIT_AUTHOR_DATE": "2020-01-01T00:00:00Z"]
        XCTAssertTrue(GitPaths.runGit(["commit", "-qm", "init"], cwd: repo.path, extraEnvironment: then).success)
        try body(repo, git)
    }

    /// Why it was refused; nil when it was done.
    private func refusal(_ result: Result<Void, ChangeActions.Refusal>) -> ChangeActions.Refusal? {
        if case .failure(let refusal) = result { return refusal }
        return nil
    }

    private func read(_ repo: URL, _ name: String) -> String? { try? String(contentsOf: repo.appendingPathComponent(name), encoding: .utf8) }
    private func write(_ repo: URL, _ name: String, _ text: String) throws { try text.write(to: repo.appendingPathComponent(name), atomically: true, encoding: .utf8) }

    func testUndoingACommittedChangeRevertsItOrRefusesWhole() throws {
        try repository { repo, git in
            let checkout = try XCTUnwrap(Attribution.checkout(of: repo.appendingPathComponent("a.txt")))
            try write(repo, "a.txt", "one\nTWO\nthree\n")
            _ = git(["commit", "-qam", "Shout the second line"])
            let sha = git(["rev-parse", "HEAD"])
            let change = Change(session: "s1", agent: "claude", commits: [Change.Commit(sha: sha, at: Date(), author: "t", subject: "Shout the second line")], startedAt: Date(), endedAt: Date())

            // Work that isn't committed in a file it would rewrite: refused, the work kept.
            try write(repo, "a.txt", "one\nTWO\nthree\nfour\n")
            XCTAssertEqual(refusal(ChangeActions.undo(change, in: checkout)), .uncommitted(["a.txt"]))
            XCTAssertEqual(read(repo, "a.txt"), "one\nTWO\nthree\nfour\n")
            _ = git(["checkout", "-q", "--", "a.txt"])

            // Later work on the same line: refused, and git isn't left mid-revert.
            try write(repo, "a.txt", "one\nTWO!\nthree\n")
            _ = git(["commit", "-qam", "Louder"])
            let head = git(["rev-parse", "HEAD"])
            XCTAssertEqual(refusal(ChangeActions.undo(change, in: checkout)), .builtOn(["a.txt"]))
            XCTAssertEqual(git(["rev-parse", "HEAD"]), head)
            XCTAssertEqual(git(["status", "--porcelain"]), "")
            XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/REVERT_HEAD").path))

            // With that out of the way, it's reverted by a new commit; nothing is rewritten.
            _ = git(["revert", "--no-edit", head])
            XCTAssertNil(refusal(ChangeActions.undo(change, in: checkout)))
            XCTAssertEqual(read(repo, "a.txt"), "one\ntwo\nthree\n")
            XCTAssertEqual(git(["log", "-1", "--format=%s"]), "Revert \"Shout the second line\"")
            XCTAssertEqual(git(["rev-list", "--count", "HEAD"]), "5")
        }
    }

    func testAChangeInProgressIsCommittedAsItsSessionsWithOnlyItsFiles() throws {
        try repository { repo, git in
            try write(repo, "notes.txt", "mine\n")
            let store = ChangeLedgerStore()
            func now() -> TimeInterval { Date().timeIntervalSince1970.rounded(.down) }
            store.note(hook("UserPromptSubmit", at: now(), cwd: repo.path, ["prompt": "Shout the second line and add a helper"]))
            _ = store.changes(in: repo)
            try write(repo, "a.txt", "one\nTWO\nthree\n")
            try write(repo, "helper.txt", "helper\n")

            var change = try XCTUnwrap(store.changes(in: repo).first)
            XCTAssertEqual(refusal(store.commit(change, message: "Shout", in: repo)), .stillWorking)
            store.note(hook("Stop", at: now(), cwd: repo.path))
            change = try XCTUnwrap(store.changes(in: repo).first)
            XCTAssertNil(refusal(store.commit(change, message: "Shout the second line", in: repo)))

            XCTAssertEqual(git(["log", "-1", "--format=%s"]), "Shout the second line")
            XCTAssertEqual(git(["show", "--name-only", "--format=", "HEAD"]).split(separator: "\n").map(String.init).sorted(), ["a.txt", "helper.txt"])
            XCTAssertEqual(git(["status", "--porcelain"]), "?? notes.txt", "what was there before the request isn't its")
            let changes = store.changes(in: repo)
            XCTAssertEqual(changes.count, 1, "the commit is the change's, not a stray one")
            XCTAssertEqual(changes.first?.session, "s1")
            XCTAssertEqual(changes.first?.inProgress, false)
            XCTAssertEqual(changes.first?.requests.count, 1)
        }
    }

    func testUndoingAChangeInProgressTakesItOutOfTheFilesOrRefuses() throws {
        try repository { repo, git in
            try write(repo, "notes.txt", "mine\n")
            let store = ChangeLedgerStore()
            func now() -> TimeInterval { Date().timeIntervalSince1970.rounded(.down) }
            store.note(hook("UserPromptSubmit", at: now(), cwd: repo.path, ["prompt": "Shout the second line and add a helper"]))
            _ = store.changes(in: repo)
            try write(repo, "a.txt", "one\nTWO\nthree\n")
            try write(repo, "helper.txt", "helper\n")
            store.note(hook("Stop", at: now(), cwd: repo.path))
            let change = try XCTUnwrap(store.changes(in: repo).first)

            // Someone changed the same line since: refused, everything as it was.
            try write(repo, "a.txt", "one\nTWO!\nthree\n")
            XCTAssertEqual(refusal(store.undo(change, in: repo)), .builtOn(["a.txt"]))
            XCTAssertEqual(read(repo, "a.txt"), "one\nTWO!\nthree\n")
            XCTAssertNotNil(read(repo, "helper.txt"))
            XCTAssertEqual(store.changes(in: repo).count, 1)

            try write(repo, "a.txt", "one\nTWO\nthree\nfour, added later elsewhere\n")
            XCTAssertNil(refusal(store.undo(change, in: repo)))
            XCTAssertEqual(read(repo, "a.txt"), "one\ntwo\nthree\nfour, added later elsewhere\n", "what came after, on other lines, stays")
            XCTAssertNil(read(repo, "helper.txt"), "the file it made is gone")
            XCTAssertEqual(read(repo, "notes.txt"), "mine\n")
            XCTAssertTrue(store.changes(in: repo).isEmpty, "an undone change leaves the ledger")
            _ = git(["status"])
        }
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

    /// A folder with no repository: the record is kept in Side's history of it, outside the
    /// folder, and a change there is a session's work, which can be read and taken back out.
    func testAFolderWithNoRepositoryIsRecordedInSidesHistoryOfIt() throws {
        ShadowHistory.resetForTesting()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-plain-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: ShadowHistory.gitDirectory(for: root).deletingLastPathComponent())
            try? FileManager.default.removeItem(at: root)
            ShadowHistory.resetForTesting()
        }
        try write(root, "a.txt", "one\ntwo\nthree\n")
        let store = ChangeLedgerStore()
        func now() -> TimeInterval { Date().timeIntervalSince1970.rounded(.down) }
        store.note(hook("UserPromptSubmit", at: now(), cwd: root.path, ["prompt": "Before Side kept any history here"]))
        XCTAssertTrue(store.changes(in: root).isEmpty, "nothing is recorded for a folder Side keeps no history of")

        XCTAssertNoThrow(try ShadowHistory.ensure(root).get())
        store.note(hook("UserPromptSubmit", at: now(), cwd: root.path, ["prompt": "Shout the second line"]))
        _ = store.changes(in: root)
        try write(root, "a.txt", "one\nTWO\nthree\n")
        store.note(hook("Stop", at: now(), cwd: root.path))
        let change = try XCTUnwrap(store.changes(in: root).first)
        XCTAssertTrue(change.plain)
        XCTAssertEqual(change.title, "Shout the second line")
        XCTAssertEqual(ChangeWords.verdict(change).text, "Nothing was run", "with no commit to end at, it isn't called in progress")
        XCTAssertFalse(ChangeWords.meta(change, footprint: nil).contains("committed"))
        XCTAssertEqual(store.footprint(of: change, in: root).files, [Footprint.File(path: "a.txt", added: 1, removed: 1)])
        XCTAssertTrue(store.diff(of: change, in: root).contains("+TWO"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path), "nothing written into the folder")
        XCTAssertEqual(refusal(store.commit(change, message: "x", in: root)), .nothingToDo, "there is nothing to commit to")

        // Later work elsewhere in the file stays when the change is taken out.
        try write(root, "a.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\n")
        XCTAssertNil(refusal(store.undo(change, in: root)))
        XCTAssertEqual(read(root, "a.txt"), "one\ntwo\nthree\nfour\nfive\nsix\nseven\n")
        XCTAssertTrue(store.changes(in: root).isEmpty, "undone, it leaves the record")
    }

    /// A folder past the limit gets no history (and says so), rather than a slow copy of everything.
    func testAFolderTooBigGetsNoHistory() throws {
        ShadowHistory.resetForTesting()
        let savedLimit = ShadowHistory.fileLimit
        ShadowHistory.fileLimit = 2
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-big-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { ShadowHistory.fileLimit = savedLimit; try? FileManager.default.removeItem(at: root); ShadowHistory.resetForTesting() }
        for name in ["a", "b", "c"] { try write(root, name, name) }
        guard case .failure(.tooBig(2)) = ShadowHistory.ensure(root) else { return XCTFail("refused as too big") }
        XCTAssertFalse(ShadowHistory.isKept(root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ShadowHistory.gitDirectory(for: root).path))
    }

    // MARK: Signals (phase 5): what Side can state as fact about a change

    func testAClaimIsAReportNotAConditionOrAWish() {
        for text in ["All tests pass.", "The suite passes and the build is clean", "684 of 684 tests pass", "Unit tests are green.", "tests passed locally", "Fixed the parser.\nTests pass"] {
            XCTAssertTrue(ChangeSignals.saysTestsPass(text), text)
        }
        for text in ["Run it until the tests pass", "so that tests pass on CI", "The tests pass a fake clock to the store", "tests don't pass yet", "Once the suite passes, merge",
                     "Added tests for the parser", "make the tests pass again", "It should check whether tests pass."] {
            XCTAssertFalse(ChangeSignals.saysTestsPass(text), text)
        }
    }

    func testSayingTestsPassIsFlaggedOnlyWhenTheRecordDoesNotShowIt() {
        let said = commit("abc", 20, "Retry the login: tests pass")
        let commitCommand = event(.command, "git commit -qm x", 20, ok: true, duration: 1)
        XCTAssertEqual(ChangeSignals.claim(change([commitCommand], commits: [said]))?.text, "It says its tests pass; no test ran while it worked.")
        XCTAssertEqual(ChangeSignals.claim(change([event(.command, "npm test", 5, ok: true), event(.edit, "/repo/b", 8), commitCommand], commits: [said]))?.text,
                       "It says its tests pass; it edited files after its last test run.")
        XCTAssertEqual(ChangeSignals.claim(change([event(.command, "npm test", 5, ok: false), commitCommand], commits: [said]))?.text,
                       "It says its tests pass; the last test run it made failed.")
        XCTAssertNil(ChangeSignals.claim(change([event(.command, "npm test", 5, ok: true), commitCommand], commits: [said])), "it did run them, after its last edit")
        XCTAssertNil(ChangeSignals.claim(change([commitCommand], commits: [commit("abc", 20, "Retry the login twice")])), "it says nothing about tests")
        XCTAssertNil(ChangeSignals.claim(ChangeLedger.build(events: [], commits: [said])[0]), "a commit no session made has no record to hold it to")
    }

    private func diff(_ files: [(path: String, lines: [String], deleted: Bool)]) -> UnifiedDiff {
        UnifiedDiff.parse(files.map { file in
            "diff --git a/\(file.path) b/\(file.path)\n" + (file.deleted ? "deleted file mode 100644\n--- a/\(file.path)\n+++ /dev/null\n" : "--- a/\(file.path)\n+++ b/\(file.path)\n")
                + "@@ -1,\(file.lines.count) +1,\(file.lines.count) @@\n" + file.lines.joined(separator: "\n")
        }.joined(separator: "\n"))
    }

    func testTestsTakenAwayAreSaidAndTestsRenamedOrMovedAreNot() {
        let removed = diff([("SIDETests/LoginTests.swift", ["-    func testRetriesTwice() {", "-    func testGivesUp() throws {", " }", "+    func testRetries() {"], false)])
        XCTAssertEqual(ChangeSignals.tests(in: removed), [ChangeSignal(kind: .testsRemoved, label: "removes tests", text: "It removes 2 tests and adds 1: 1 fewer than before.", detail: "testRetriesTwice, testGivesUp")])
        let renamed = diff([("SIDETests/LoginTests.swift", ["-    func testRetriesTwice() {", "+    func testRetriesThreeTimes() {"], false)])
        XCTAssertTrue(ChangeSignals.tests(in: renamed).isEmpty)
        let moved = diff([("SIDETests/OldTests.swift", ["-    func testA() {", "-    func testB() {"], true), ("SIDETests/NewTests.swift", ["+    func testA() {", "+    func testB() {"], false)])
        XCTAssertTrue(ChangeSignals.tests(in: moved).isEmpty, "the same tests in another file")
        let deleted = diff([("spec/fixtures_spec.rb", ["-  let(:user) { build(:user) }"], true)])
        XCTAssertEqual(ChangeSignals.tests(in: deleted).map(\.text), ["It deletes a test file."])
        let notATest = diff([("Sources/Login.swift", ["-    func testConnection() {"], false)])
        XCTAssertTrue(ChangeSignals.tests(in: notATest).isEmpty, "only in test files")
        let skipped = diff([("tests/test_login.py", ["+@pytest.mark.skip(reason=\"flaky\")", " def test_login():"], false), ("web/login.test.ts", ["+  it.skip('retries', () => {", "-  it('retries', () => {"], false)])
        XCTAssertEqual(ChangeSignals.tests(in: skipped).map(\.text), ["It adds 2 skips to tests."])
        XCTAssertEqual(ChangeSignals.tests(in: skipped).first?.detail, "test_login.py, login.test.ts")
        let optional = diff([("SIDETests/BudgetTests.swift", ["+        guard let path = env[\"SIDE_DIFF\"] else { throw XCTSkip(\"set SIDE_DIFF\") }"], false)])
        XCTAssertTrue(ChangeSignals.tests(in: optional).isEmpty, "a skip decided as the test runs is how an optional test is written")
        let quoted = diff([("SIDETests/SignalTests.swift", ["+        let a = [\"+@pytest.mark.skip\", \"+  it.skip('retries', () => {\"]", "-        let b = \"-    func testGone() {\""], false)])
        XCTAssertTrue(ChangeSignals.tests(in: quoted).isEmpty, "code quoted in a string isn't a test or a skip")
    }

    func testADependencyAddedIsSaidAndAVersionMovedIsNot() {
        let added = diff([("Package.swift", ["+        .package(url: \"https://github.com/apple/swift-collections.git\", from: \"1.1.0\"),", "-        .package(url: \"https://github.com/apple/swift-log\", from: \"1.5.0\"),",
                                             "+        .package(url: \"https://github.com/apple/swift-log\", from: \"1.6.0\"),"], false),
                          ("web/package.json", ["-  \"version\": \"1.0.0\",", "+  \"version\": \"1.1.0\",", "+    \"left-pad\": \"^1.3.0\",", "-    \"react\": \"^18.0.0\",", "+    \"react\": \"^19.0.0\","], false)])
        XCTAssertEqual(ChangeSignals.dependencies(in: added), ChangeSignal(kind: .dependency, label: "new dependencies", text: "It adds 2 dependencies: swift-collections, left-pad.", detail: "Package.swift, web/package.json"))
        let others = diff([("requirements.txt", ["+requests==2.32.0", "+# pinned"], false), ("go.mod", ["+\tgithub.com/stretchr/testify v1.9.0", "+\tgolang.org/x/sys v0.20.0 // indirect"], false),
                           ("Cargo.toml", ["+serde = { version = \"1\", features = [\"derive\"] }", "+version = \"0.2.0\""], false), ("Gemfile", ["+gem 'rspec', '~> 3.0'"], false)])
        XCTAssertEqual(ChangeSignals.dependencies(in: others)?.text, "It adds 4 dependencies: requests, github.com/stretchr/testify, serde, rspec.")
        XCTAssertNil(ChangeSignals.dependencies(in: diff([("Sources/Package.swift.md", ["+ .package(url: \"https://x/y\")"], false), ("package.json", ["+  \"name\": \"side\","], false),
                                                          ("Benchmarks/Package.swift", ["+        .package(path: \"../../Packages/Alloy\"),"], false)])), "a package at a local path is the project's own")
    }

    func testAFlaggedChangeIsWorthALookEvenWhenTested() {
        let events = [event(.request, "Fix the first thing that broke", 0), event(.edit, "/repo/a", 1), event(.command, "npm test", 5, ok: true), event(.command, "git commit -qm first", 10, ok: true, duration: 1)]
        let changes = ChangeLedger.build(events: events, commits: [commit("aaa", 10, "First fix")])
        let flag = ChangeSignal(kind: .testsRemoved, label: "removes tests", text: "", detail: "")
        let state = ChangeActions.PushState(branch: "main", remote: "origin", destination: "/tmp/there.git", unpushed: ["aaa"])
        XCTAssertEqual(ChangeWords.push(state, changes: changes, opened: []), "1 change isn\u{2019}t on origin yet. 1 was tested after its last edit.")
        XCTAssertEqual(ChangeWords.push(state, changes: changes, opened: [], signals: ["aaa": [flag]]), "1 change isn\u{2019}t on origin yet. 1 was tested after its last edit. You haven\u{2019}t opened 1 worth a look first.")
        XCTAssertTrue(ChangeWords.pushWarning(state, changes: changes, opened: [], inProgress: 0, signals: ["aaa": [flag]]).hasSuffix("Worth a look first, and not opened by you:\n\u{2022} First fix (tested \u{00B7} removes tests)"))
        XCTAssertEqual(ChangeWords.push(state, changes: changes, opened: ["aaa"], signals: ["aaa": [flag]]), "1 change isn\u{2019}t on origin yet. 1 was tested after its last edit.")
        XCTAssertEqual(ChangeWords.verdict(changes[0], signals: [flag]), "Tested \u{00B7} removes tests")
    }

    func testWhatIsMechanicalIsSetAsideAndTheRestComesFirst() {
        let text = [
            "diff --git a/package-lock.json b/package-lock.json\n--- a/package-lock.json\n+++ b/package-lock.json\n@@ -1,1 +1,1 @@\n-  \"version\": \"1\"\n+  \"version\": \"2\"",
            "diff --git a/Sources/Login.swift b/Sources/Login.swift\n--- a/Sources/Login.swift\n+++ b/Sources/Login.swift\n@@ -1,2 +1,2 @@\n func login() {\n-  send()\n+  retry(2)",
            "diff --git a/Old.swift b/New.swift\nsimilarity index 100%\nrename from Old.swift\nrename to New.swift",
            "diff --git a/Sources/Spaces.swift b/Sources/Spaces.swift\n--- a/Sources/Spaces.swift\n+++ b/Sources/Spaces.swift\n@@ -1,2 +1,2 @@\n-func a() {return 1}\n+func a() { return 1 }",
            "diff --git a/Moved.swift b/Renamed.swift\nsimilarity index 90%\nrename from Moved.swift\nrename to Renamed.swift\n--- a/Moved.swift\n+++ b/Renamed.swift\n@@ -1,1 +1,1 @@\n-let a = 1\n+let a = 2",
            "diff --git a/api.pb.swift b/api.pb.swift\n--- a/api.pb.swift\n+++ b/api.pb.swift\n@@ -1,1 +1,1 @@\n-let x = 1\n+let x = 2",
            "diff --git a/logo.png b/logo.png\nBinary files a/logo.png and b/logo.png differ",
            "diff --git a/Schema.swift b/Schema.swift\n--- a/Schema.swift\n+++ b/Schema.swift\n@@ -1,2 +1,2 @@\n // Code generated by sqlc. DO NOT EDIT.\n-let v = 1\n+let v = 2",
        ].joined(separator: "\n")
        let plan = ChangeReading.plan(text)
        XCTAssertEqual(plan.skipped, [.init(path: "package-lock.json", reason: .lockfile), .init(path: "New.swift", reason: .renamed), .init(path: "Sources/Spaces.swift", reason: .whitespace),
                                      .init(path: "api.pb.swift", reason: .generated), .init(path: "logo.png", reason: .binary), .init(path: "Schema.swift", reason: .generated)])
        XCTAssertEqual(UnifiedDiff.parse(plan.text).files.map(\.path), ["Sources/Login.swift", "Renamed.swift", "package-lock.json", "New.swift", "Sources/Spaces.swift", "api.pb.swift", "logo.png", "Schema.swift"],
                       "what's worth reading first (a file renamed and edited is), then the rest")
        XCTAssertEqual(plan.folded, [2, 3, 4, 5, 6, 7])
        XCTAssertEqual(ChangeReading.sentence(files: plan.files, skipped: plan.skipped),
                       "2 of 8 files are worth reading. The other 6 are mechanical: 1 renamed, 1 lockfile, 2 generated, 1 whitespace only, 1 binary.")

        let nothing = "diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n@@ -1,1 +1,1 @@\n-let a = 1\n+let a = 2"
        XCTAssertEqual(ChangeReading.plan(nothing), ChangeReading.Plan(text: nothing, files: 1))
        let onlyALockfile = "diff --git a/yarn.lock b/yarn.lock\n--- a/yarn.lock\n+++ b/yarn.lock\n@@ -1,1 +1,1 @@\n-a\n+b"
        XCTAssertEqual(ChangeReading.plan(onlyALockfile), ChangeReading.Plan(text: onlyALockfile, files: 1), "with nothing else to read, nothing is folded away")
        XCTAssertEqual(ChangeReading.sentence(files: 2, skipped: [.init(path: "go.sum", reason: .lockfile)]), "1 of 2 files is worth reading. The other is mechanical: 1 lockfile.")
    }

    func testWhatItChoseOrLeftUndoneIsQuotedFromItsOwnWords() {
        let first = "Done.\n\n- **Retries** are capped at two rather than three, since the server rate-limits the third.\n- I left the legacy path alone.\nThe build is clean."
        let last = "Committed. I couldn't run the UI check here, so the sheet is not verified on screen. Everything else is as you asked."
        let events = [event(.turnEnd, first, 20), event(.request, "Yes, commit it", 30), event(.command, "git commit -qm x", 40, ok: true, duration: 1), event(.turnEnd, last, 45)]
        let change = change(events, commits: [commit("abc", 40, "Login retries twice: it gave up after one failure. Not yet: the sign-up form")])
        XCTAssertEqual(change.replies, [first, last])
        XCTAssertEqual(ChangeSignals.notes(change), [
            "Retries are capped at two rather than three, since the server rate-limits the third.",
            "I left the legacy path alone.",
            "I couldn\u{2019}t run the UI check here, so the sheet is not verified on screen.".replacingOccurrences(of: "\u{2019}", with: "'"),
            "Not yet: the sign-up form",
        ])
        XCTAssertEqual(ChangeSignals.notes(change, limit: 2).count, 2)
        XCTAssertEqual(ChangeSignals.notes(change, limit: 2).last, "Not yet: the sign-up form", "the later ones, nearer how it ended")
        XCTAssertTrue(ChangeSignals.notes(ChangeLedger.build(events: [], commits: [commit("abc", 40, "Left for now: nothing")])[0]).isEmpty, "a commit no session made has nobody's account")
        XCTAssertEqual(ChangeSignals.sentences("1. First thing done here. Second thing done too.\n## A heading line\nok"), ["First thing done here.", "Second thing done too."])
    }

    func testTheTestsAChangeAddsAreNamed() {
        let added = diff([("SIDETests/LoginTests.swift", ["+    func testRetriesTwice() {", "-    func testOld() {", "+    func testOld() throws {", "+    func testRetriesTwice() {"], false),
                          ("Sources/Login.swift", ["+    func testHook() {"], false)])
        XCTAssertEqual(ChangeSignals.newTests(in: added), ["testRetriesTwice"], "once each, not one whose line only changed, and only in test files")
    }

    func testPromoteSaysWhatTheRecordHasOfTheBranch() throws {
        try repository { repo, git in
            let store = ChangeLedgerStore.shared
            func now() -> TimeInterval { Date().timeIntervalSince1970.rounded(.down) }
            XCTAssertNil(TrackLanding.recordNote(branch: "main", baseRef: "main", cwd: repo.path))
            _ = git(["checkout", "-q", "-b", "feature"])
            store.note(hook("UserPromptSubmit", at: now(), cwd: repo.path, ["prompt": "Shout the second line"]))
            _ = store.changes(in: repo)
            try write(repo, "a.txt", "one\nTWO\nthree\n")
            _ = git(["commit", "-qam", "Shout the second line"])
            store.note(hook("PostToolUse", at: now(), cwd: repo.path, ["tool_name": "Bash", "tool_input": ["command": "git commit -qam msg"], "duration_ms": 900]))
            store.note(hook("Stop", at: now(), cwd: repo.path))
            XCTAssertEqual(store.changes(in: repo).first?.commits.count, 1)
            XCTAssertEqual(TrackLanding.recordNote(branch: "feature", baseRef: "main", cwd: repo.path),
                           "The record has 1 change in it. 1 ran nothing. You haven\u{2019}t opened 1 that wasn\u{2019}t tested.")
        }
    }

    func testExplainingBackAndASecondReadingSayWhatTheyAskFor() {
        let committed = change([event(.command, "git commit -qm x", 20, ok: true, duration: 1), event(.turnEnd, "All done, and it is perfect.", 25)], commits: [commit("abcdef0123456789", 20, "Login retries twice: it gave up")])
        XCTAssertEqual(ChangeWords.explanation("It retries twice", about: committed),
                       "Here is what I understand your change \u{201C}Login retries twice\u{201D} to do: It retries twice\nCorrect anything I got wrong and say what I missed, briefly; if it\u{2019}s right, say so. Don\u{2019}t change any code.")
        let review = ChangeWords.secondReading(committed, summary: false, files: ["Sources/Login.swift"])
        XCTAssertTrue(review.hasPrefix("Read one change in this folder and tell me what you make of it. Do not edit, stage or commit anything, and run nothing that changes files.\n\nThe change: \u{201C}Login retries twice\u{201D}. Its commit is abcdef012345: read it with git show.\nWhat was asked for: \u{201C}Do the thing that was asked for\u{201D}"), review)
        XCTAssertTrue(review.hasSuffix("This is a second opinion for the person, who decides."))
        XCTAssertFalse(review.contains("perfect"), "not its author's account, which a second reader would tend to agree with")
        let inProgress = change([event(.turnEnd, "", 25)])
        XCTAssertTrue(ChangeWords.secondReading(inProgress, summary: true, files: ["a.txt", "b.txt"]).contains("It isn\u{2019}t committed. Its files are a.txt, b.txt: read them with git diff."))
        XCTAssertTrue(ChangeWords.secondReading(inProgress, summary: true, files: []).hasSuffix("then list what a person should look at first, with file and line."))
        var plain = inProgress
        plain.plain = true
        XCTAssertTrue(ChangeWords.secondReading(plain, summary: false, files: ["notes.txt"]).contains("This folder has no git repository. Its files are notes.txt."))
    }

    /// Calibration: the signals over a real repository's record (`SIDE_SIGNALS_REPO`, a clone
    /// outside ~/Documents with its `.git/side/changes.jsonl`), written to `SIDE_SIGNALS_OUT`
    /// for reading. A signal is kept only if what this prints is nearly always true.
    func testSignalsOverARealRecord() throws {
        let environment = ProcessInfo.processInfo.environment
        // Real replies (`SIDE_SIGNALS_REPLIES`, a JSON list of them): what would be quoted from each.
        if let replies = environment["SIDE_SIGNALS_REPLIES"], let data = FileManager.default.contents(atPath: replies), let texts = try? JSONDecoder().decode([String].self, from: data) {
            var out: [String] = [], quoted = 0, sentences = 0
            for text in texts {
                let notes = ChangeSignals.notes(change([event(.turnEnd, text, 20)]), limit: 100)
                sentences += ChangeSignals.sentences(text).count
                quoted += notes.count
                out += ["---"] + notes.map { "> " + $0 }
            }
            out.append("\(quoted) of \(sentences) sentences quoted, from \(texts.count) replies")
            try out.joined(separator: "\n").write(toFile: (environment["SIDE_SIGNALS_OUT"] ?? "/tmp/side-signals.txt") + ".notes", atomically: true, encoding: .utf8)
        }
        guard let path = environment["SIDE_SIGNALS_REPO"] else { throw XCTSkip("set SIDE_SIGNALS_REPO") }
        let repo = URL(fileURLWithPath: path)
        let store = ChangeLedgerStore()
        let changes = store.changes(in: repo)
        var lines = ["\(changes.count) changes"]
        var flagged = 0, setAside = 0, mechanical = 0, files = 0
        for change in changes {
            let footprint = store.footprint(of: change, in: repo)
            let look = store.look(of: change, in: repo, lines: footprint.added + footprint.removed)
            let signals = look.signals
            if !signals.isEmpty { flagged += 1 }
            if !look.skipped.isEmpty { setAside += 1; mechanical += look.skipped.count; files += look.files }
            lines.append("\(change.commits.first.map { String($0.sha.prefix(7)) } ?? "in progress") [\(ChangeWords.verdict(change, signals: signals))] \(change.title)")
            for signal in signals { lines.append("    \(signal.text) \(signal.detail)") }
            for note in ChangeSignals.notes(change) { lines.append("    > \(note)") }
            let worth = ChangeReading.sentence(files: look.files, skipped: look.skipped)
            if !worth.isEmpty { lines.append("    \(worth) \(look.skipped.map { ($0.path as NSString).lastPathComponent }.joined(separator: ", "))") }
        }
        lines.append("\(flagged) of \(changes.count) flagged")
        lines.append("\(setAside) of \(changes.count) have files set aside: \(mechanical) of their \(files) files")
        try lines.joined(separator: "\n").write(toFile: environment["SIDE_SIGNALS_OUT"] ?? "/tmp/side-signals.txt", atomically: true, encoding: .utf8)
    }
}
