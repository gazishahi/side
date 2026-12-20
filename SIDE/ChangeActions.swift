import Foundation
import SideAgents

/// What a person does to a change (SIDE_RFC_CHANGES_LEDGER.md, phase 3): take it back out, or
/// commit it when its agent hasn't. Each either happens whole or is refused with the reason;
/// nothing is left half done. Run off the main thread.
enum ChangeActions {
    enum Refusal: Error, Equatable {
        /// Its agent's turn hasn't ended: what it would undo or commit is still moving.
        case stillWorking
        case nothingToDo
        /// Later work changed the same lines; the files, when git names them.
        case builtOn([String])
        /// Files it would rewrite hold work that isn't committed.
        case uncommitted([String])
        case gitFailed(String)

        var message: String {
            switch self {
            case .stillWorking: return "Its agent is still working. Wait for the turn to end, or stop it first."
            case .nothingToDo: return "There\u{2019}s nothing of this change left in the files."
            case .builtOn(let files):
                let place = files.isEmpty ? "the same lines" : "the same lines of " + ReviewWorkspaceViewController.fileList(files)
                return "Later work changed \(place), so taking this out would take that with it. Nothing was changed."
            case .uncommitted(let files):
                return "\(ReviewWorkspaceViewController.fileList(files)) \(files.count == 1 ? "has" : "have") changes that aren\u{2019}t committed, which this would overwrite. Commit or set them aside first. Nothing was changed."
            case .gitFailed(let output): return "Git couldn\u{2019}t do it: \(output)"
            }
        }
    }

    /// Takes the change back out. Committed: its commits are reverted by new commits, newest
    /// first, so nothing is rewritten. In progress: what differs between its snapshots is taken
    /// out of the files. Either way, refused where later work is built on it.
    static func undo(_ change: Change, in checkout: Attribution.Checkout) -> Result<Void, Refusal> {
        let cwd = checkout.root.path
        guard change.inProgress else {
            let reverted = GitPaths.runGit(["revert", "--no-edit"] + change.commits.reversed().map(\.sha), cwd: cwd)
            if reverted.success { return .success(()) }
            let conflicted = lines(GitPaths.runGitRaw(["diff", "--name-only", "--diff-filter=U"], cwd: cwd).output)
            // Back to where it was: a revert stopped part-way keeps git waiting on it.
            _ = GitPaths.runGit(["revert", "--abort"], cwd: cwd)
            if !conflicted.isEmpty { return .failure(.builtOn(conflicted)) }
            if reverted.output.contains("would be overwritten") {
                return .failure(.uncommitted(reverted.output.split(separator: "\n").filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }))
            }
            return .failure(.gitFailed(ChangeLedger.firstLine(reverted.output)))
        }
        guard let start = change.startSnapshot else { return .failure(.nothingToDo) }
        guard let end = change.endSnapshot else { return .failure(.stillWorking) }
        let patch = ChangeSnapshots.diff(checkout, from: start, to: end, binary: true)
        guard !patch.isEmpty else { return .failure(.nothingToDo) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("side-undo-\(UUID().uuidString).patch")
        defer { try? FileManager.default.removeItem(at: file) }
        do { try (patch.hasSuffix("\n") ? patch : patch + "\n").write(to: file, atomically: true, encoding: .utf8) } catch { return .failure(.gitFailed(error.localizedDescription)) }
        // A plain folder has no repository of its own for git to stand in: Side's history of it.
        let git = ChangeSnapshots.applies(to: checkout) ? [] : ChangeSnapshots.arguments(for: checkout)
        let check = GitPaths.runGit(git + ["apply", "-R", "--check", "--whitespace=nowarn", file.path], cwd: cwd)
        guard check.success else { return .failure(.builtOn(failedPaths(check.output))) }
        let applied = GitPaths.runGit(git + ["apply", "-R", "--whitespace=nowarn", file.path], cwd: cwd)
        return applied.success ? .success(()) : .failure(.gitFailed(ChangeLedger.firstLine(applied.output)))
    }

    /// Commits a change in progress: the files that differ between its snapshots, as they are
    /// now, and nothing else in the checkout. The new commit's id.
    static func commit(_ change: Change, message: String, in checkout: Attribution.Checkout) -> Result<String, Refusal> {
        let cwd = checkout.root.path
        guard change.inProgress, !change.plain, let start = change.startSnapshot else { return .failure(.nothingToDo) }
        guard let end = change.endSnapshot else { return .failure(.stillWorking) }
        var footprint = Footprint()
        footprint.add(numstat: ChangeSnapshots.numstat(checkout, from: start, to: end))
        // Only what still differs from the last commit: a file changed back has nothing to commit.
        let changed = GitPaths.runGitRaw(["ls-files", "--modified", "--others", "--deleted", "--exclude-standard", "--"] + footprint.files.map(\.path), cwd: cwd).output
        let staged = GitPaths.runGitRaw(["diff", "--cached", "--name-only", "--"] + footprint.files.map(\.path), cwd: cwd).output
        let dirty = Set(lines(changed) + lines(staged))
        let paths = footprint.files.map(\.path).filter(dirty.contains)
        guard !paths.isEmpty else { return .failure(.nothingToDo) }
        let added = GitPaths.runGit(["add", "-A", "--"] + paths, cwd: cwd)
        guard added.success else { return .failure(.gitFailed(ChangeLedger.firstLine(added.output))) }
        let committed = GitPaths.runGit(["commit", "-q", "-m", message, "--only", "--"] + paths, cwd: cwd)
        guard committed.success else { return .failure(.gitFailed(ChangeLedger.firstLine(committed.output))) }
        let head = GitPaths.runGit(["rev-parse", "HEAD"], cwd: cwd)
        return head.success ? .success(head.output) : .failure(.gitFailed(ChangeLedger.firstLine(head.output)))
    }

    /// What pushing the checkout's branch would publish, from the remote-tracking refs as of the
    /// last fetch (no network). Nil with no remote, or with no branch checked out.
    struct PushState: Equatable, Sendable {
        var branch: String
        /// The remote's name ("origin"), and where that is as a person would say it
        /// ("github.com/owner/repo", else its URL).
        var remote: String
        var destination: String
        /// The commits the remote doesn't have, newest first: not on the remote's branch, or on
        /// none of its branches when this one was never pushed.
        var unpushed: [String]
        /// Commits the remote's branch has that this one doesn't: it can't be pushed until they're in.
        var remoteOnly = 0
    }

    /// The most unpushed commits read: past this the count stops, the push doesn't.
    static let unpushedLimit = 500

    static func pushState(cwd: String) -> PushState? {
        let head = GitPaths.runGit(["symbolic-ref", "--quiet", "--short", "HEAD"], cwd: cwd)
        guard head.success, !head.output.isEmpty, let remote = Publishing.remote(cwd: cwd) else { return nil }
        let local = "refs/heads/\(head.output)", there = "refs/remotes/\(remote.name)/\(head.output)"
        let isOnRemote = GitPaths.runGit(["rev-parse", "--verify", "--quiet", there], cwd: cwd).success
        let unpushed = GitPaths.runGitRaw(["rev-list", "--max-count=\(unpushedLimit)", local, "--not"] + (isOnRemote ? [there] : ["--remotes=\(remote.name)"]), cwd: cwd)
        let remoteOnly = isOnRemote ? Int(GitPaths.runGit(["rev-list", "--count", there, "--not", local], cwd: cwd).output) ?? 0 : 0
        return PushState(branch: head.output, remote: remote.name, destination: remote.web?.displayName ?? remote.url, unpushed: lines(unpushed.output), remoteOnly: remoteOnly)
    }

    private static func lines(_ text: String) -> [String] { text.split(separator: "\n").map(String.init) }

    /// The files `git apply --check` couldn't apply to: "error: patch failed: a.txt:3",
    /// "error: a.txt: patch does not apply", "error: a.txt: No such file or directory".
    static func failedPaths(_ output: String) -> [String] {
        var paths: [String] = []
        for line in lines(output) where line.hasPrefix("error: ") {
            var rest = String(line.dropFirst("error: ".count))
            if rest.hasPrefix("patch failed: ") {
                rest = String(rest.dropFirst("patch failed: ".count))
                if let colon = rest.lastIndex(of: ":") { rest = String(rest[..<colon]) }
            } else if let colon = rest.range(of: ": ") {
                rest = String(rest[..<colon.lowerBound])
            } else { continue }
            if !rest.isEmpty, !paths.contains(rest) { paths.append(rest) }
        }
        return paths
    }
}
