import Foundation
import SideAgents

/// A repository's working tree as it was at a moment (SIDE_RFC_CHANGES_LEDGER.md, phase 1): what
/// a change in progress is measured between, since most of an agent's edits are made by shell
/// commands that report nothing.
///
/// Snapshots live in a repository of Side's own inside the checkout's git folder
/// (`<git dir>/side/snapshots.git`), used as `git --git-dir=<it> --work-tree=<checkout>`. It
/// borrows the real repository's objects (`objects/info/alternates`), so only what isn't
/// committed is stored; and nothing is written to the real repository: no objects, no refs,
/// nothing `git log --all` or a push would show. A plain folder's snapshots are kept in Side's
/// history of it (`ShadowHistory.ledgerSnapshot`), outside the folder.
enum ChangeSnapshots {
    static func gitDirectory(for checkout: Attribution.Checkout) -> URL {
        checkout.gitDirectory.appendingPathComponent("side/snapshots.git", isDirectory: true)
    }

    /// The arguments that point git at where the checkout's snapshots are.
    static func arguments(for checkout: Attribution.Checkout) -> [String] {
        guard applies(to: checkout) else { return ShadowHistory.arguments(for: checkout.root) }
        return ["--git-dir=\(gitDirectory(for: checkout).path)", "--work-tree=\(checkout.root.standardizedFileURL.path)"]
    }

    private static let branch = "refs/heads/snapshots"

    /// Whether the checkout is a real repository (not a folder whose history Side keeps).
    static func applies(to checkout: Attribution.Checkout) -> Bool {
        FileManager.default.fileExists(atPath: checkout.root.appendingPathComponent(".git").path)
    }

    /// Makes the snapshot repository if there is none.
    private static func ensure(_ checkout: Attribution.Checkout) -> Bool {
        let gitDir = gitDirectory(for: checkout)
        let manager = FileManager.default
        if manager.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) { return true }
        let cwd = checkout.root.path
        // Where the real repository keeps its objects (a worktree shares the main folder's).
        let objects = GitPaths.runGit(["rev-parse", "--git-path", "objects"], cwd: cwd)
        guard objects.success, !objects.output.isEmpty else { return false }
        let objectsPath = objects.output.hasPrefix("/") ? objects.output : checkout.root.appendingPathComponent(objects.output).standardizedFileURL.path
        try? manager.createDirectory(at: gitDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        let git = arguments(for: checkout)
        guard GitPaths.runGit(git + ["init", "-q", "-b", "snapshots"], cwd: cwd).success else { return false }
        try? manager.createDirectory(at: gitDir.appendingPathComponent("objects/info"), withIntermediateDirectories: true)
        try? (objectsPath + "\n").write(to: gitDir.appendingPathComponent("objects/info/alternates"), atomically: true, encoding: .utf8)
        // Dependencies and build output are never worth keeping, ignored by the project or not.
        try? manager.createDirectory(at: gitDir.appendingPathComponent("info"), withIntermediateDirectories: true)
        try? (ShadowHistory.excludedFolders.map { "\($0)/" } + [".DS_Store"]).joined(separator: "\n").appending("\n")
            .write(to: gitDir.appendingPathComponent("info/exclude"), atomically: true, encoding: .utf8)
        for (key, value) in [("user.name", "Side"), ("user.email", "side@localhost"), ("commit.gpgsign", "false"), ("core.autocrlf", "false"), ("gc.auto", "0")] {
            _ = GitPaths.runGit(git + ["config", key, value], cwd: cwd)
        }
        // Starting from the real index, the first snapshot reads only what changed since, not
        // every file in the project.
        try? manager.copyItem(at: checkout.gitDirectory.appendingPathComponent("index"), to: gitDir.appendingPathComponent("index"))
        return true
    }

    /// The working tree now, as a commit in the snapshot repository; the last snapshot again
    /// when nothing changed since. Nil when git failed.
    static func take(_ checkout: Attribution.Checkout) -> String? {
        guard applies(to: checkout) else { return ShadowHistory.ledgerSnapshot(checkout.root) }
        guard ensure(checkout) else { return nil }
        let git = arguments(for: checkout), cwd = checkout.root.path
        if !GitPaths.runGit(git + ["add", "-A"], cwd: cwd).success {
            // An index borrowed from the real repository that this one can't read (a split
            // index): start a fresh one.
            try? FileManager.default.removeItem(at: gitDirectory(for: checkout).appendingPathComponent("index"))
            guard GitPaths.runGit(git + ["add", "-A"], cwd: cwd).success else { return nil }
        }
        let tree = GitPaths.runGit(git + ["write-tree"], cwd: cwd)
        guard tree.success, !tree.output.isEmpty else { return nil }
        let previous = GitPaths.runGit(git + ["rev-parse", "--verify", "--quiet", branch], cwd: cwd)
        let parent = previous.success && !previous.output.isEmpty ? previous.output : nil
        if let parent, GitPaths.runGit(git + ["rev-parse", "\(parent)^{tree}"], cwd: cwd).output == tree.output { return parent }
        let commit = GitPaths.runGit(git + ["commit-tree", tree.output] + (parent.map { ["-p", $0] } ?? []) + ["-m", "Snapshot"], cwd: cwd)
        guard commit.success, !commit.output.isEmpty else { return nil }
        // One branch holds every snapshot, each the parent of the next, so none is collected.
        _ = GitPaths.runGit(git + ["update-ref", branch, commit.output], cwd: cwd)
        return commit.output
    }

    /// What differs between two snapshots, as one `git diff`.
    static func diff(_ checkout: Attribution.Checkout, from: String, to: String, binary: Bool = false) -> String {
        GitPaths.runGitRaw(arguments(for: checkout) + ["diff", "--no-color", "--no-ext-diff"] + (binary ? ["--binary"] : []) + [from, to], cwd: checkout.root.path).output
    }

    /// What differs between two snapshots, as `git diff --numstat` says it.
    static func numstat(_ checkout: Attribution.Checkout, from: String, to: String) -> String {
        GitPaths.runGitRaw(arguments(for: checkout) + ["diff", "--numstat", "--no-renames", from, to], cwd: checkout.root.path).output
    }
}
