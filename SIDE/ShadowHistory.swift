import Foundation
import SideAgents

/// A folder's history kept by Side when the folder isn't a git repository
/// (SIDE_RFC_AGENTS_ANYWHERE.md, part B, phase 4): a repository of Side's own outside the folder,
/// used as `git --git-dir=<history> --work-tree=<folder>`, so Changes, review and "who changed
/// this" work in any folder and nothing is written into it.
///
/// Its HEAD is what the person last reviewed: it starts as the folder when Side first kept it,
/// and Mark Reviewed moves it on. What differs from HEAD is what Changes shows.
enum ShadowHistory {
    enum Refusal: Error, Equatable {
        /// More files than Side keeps a history of; the count it stopped at.
        case tooBig(Int)
        case gitFailed(String)
        /// What a turn changed was changed again since, on the same lines.
        case changedSince

        var message: String {
            switch self {
            case .tooBig(let count): return "This folder has more than \(count.formatted()) files, more than Side keeps a history of. Initialize Git to review changes here."
            case .gitFailed(let output): return "Git couldn\u{2019}t do it: \(output)"
            case .changedSince: return "Those lines have changed again since that turn, so undoing it would take later work with it. Nothing was changed."
            }
        }
    }

    /// The most files Side keeps a history of; tests set their own.
    nonisolated(unsafe) static var fileLimit = 20_000
    /// Files larger than this are left out, as build products and media usually are.
    nonisolated(unsafe) static var largeFile = 5 * 1024 * 1024

    /// Folders never worth keeping: dependencies, build products, environments.
    static let excludedFolders = ["node_modules", ".build", "build", "dist", "DerivedData", ".venv", "venv", "__pycache__", ".next", ".cache", "target", "Pods", ".gradle", ".git"]

    /// Where a folder's history lives: beside Side's other records for it, never in it.
    static func gitDirectory(for root: URL) -> URL {
        ProjectContext.plainFolderStateDirectory(for: root).appendingPathComponent("history.git", isDirectory: true)
    }

    /// The arguments that point git at the folder's history.
    static func arguments(for root: URL) -> [String] {
        ["--git-dir=\(gitDirectory(for: root).path)", "--work-tree=\(root.standardizedFileURL.path)"]
    }

    /// The folders whose history Side keeps, this run (read off the main thread too).
    private static let lock = NSLock()
    nonisolated(unsafe) private static var kept: Set<String> = []

    static func isKept(_ root: URL) -> Bool { lock.withLock { kept.contains(root.standardizedFileURL.path) } }

    /// Picks up a history kept before, if there is one (a project opening).
    static func adoptIfKept(_ root: URL) {
        guard FileManager.default.fileExists(atPath: gitDirectory(for: root).appendingPathComponent("HEAD").path) else { return }
        _ = lock.withLock { kept.insert(root.standardizedFileURL.path) }
    }

    /// The history's checkout holding `file`, for attribution: the kept folder deepest above it.
    static func checkout(containing file: URL) -> Attribution.Checkout? {
        let path = file.standardizedFileURL.path
        let root = lock.withLock { kept.filter { path.hasPrefix($0 + "/") }.max { $0.count < $1.count } }
        return root.map { Attribution.Checkout(root: URL(fileURLWithPath: $0, isDirectory: true), gitDirectory: gitDirectory(for: URL(fileURLWithPath: $0, isDirectory: true))) }
    }

    /// Starts the folder's history if it has none: its files now are the baseline. Off the main
    /// thread: the first time reads the whole folder.
    static func ensure(_ root: URL) -> Result<Void, Refusal> {
        adoptIfKept(root)
        if isKept(root) { return .success(()) }
        let (count, large) = survey(root)
        guard count <= fileLimit else { return .failure(.tooBig(fileLimit)) }
        let gitDir = gitDirectory(for: root)
        try? FileManager.default.createDirectory(at: gitDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        let git = arguments(for: root)
        let cwd = root.path
        let made = GitPaths.runGit(git + ["init", "-q", "-b", "reviewed"], cwd: cwd)
        guard made.success else { return .failure(.gitFailed(made.output)) }
        // What's never kept: the folders above, anywhere, and each file too large, by its path.
        try? FileManager.default.createDirectory(at: gitDir.appendingPathComponent("info"), withIntermediateDirectories: true)
        try? (excludedFolders.map { "\($0)/" } + [".DS_Store"] + large.map { "/" + escape($0) }).joined(separator: "\n").appending("\n")
            .write(to: gitDir.appendingPathComponent("info/exclude"), atomically: true, encoding: .utf8)
        for (key, value) in [("user.name", "Side"), ("user.email", "side@localhost"), ("commit.gpgsign", "false"), ("core.autocrlf", "false")] {
            _ = GitPaths.runGit(git + ["config", key, value], cwd: cwd)
        }
        let added = GitPaths.runGit(git + ["add", "-A"], cwd: cwd)
        guard added.success else { return .failure(.gitFailed(added.output)) }
        let committed = GitPaths.runGit(git + ["commit", "-q", "--allow-empty", "-m", "The folder when Side began keeping its history"], cwd: cwd)
        guard committed.success else { return .failure(.gitFailed(committed.output)) }
        _ = lock.withLock { kept.insert(root.standardizedFileURL.path) }
        return .success(())
    }

    /// Files in the folder (less the excluded folders), stopping past the limit; and the paths of
    /// those too large to keep.
    static func survey(_ root: URL) -> (count: Int, large: [String]) {
        let excluded = Set(excludedFolders)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey], options: []) else { return (0, []) }
        var count = 0
        var large: [String] = []
        let base = root.standardizedFileURL.path
        while let url = walker.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
            if values?.isDirectory == true {
                if excluded.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            count += 1
            if count > fileLimit { return (count, large) }
            if values?.isSymbolicLink != true, (values?.fileSize ?? 0) > largeFile {
                let path = url.standardizedFileURL.path
                if path.hasPrefix(base + "/") { large.append(String(path.dropFirst(base.count + 1))) }
            }
        }
        return (count, large)
    }

    /// A path as a gitignore line matches it literally.
    private static func escape(_ path: String) -> String {
        var out = ""
        for character in path {
            if "*?[]!#\\".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    // MARK: Turns (snapshots when an agent's turn starts and stops)

    /// One agent turn that changed the folder: what it was before and after.
    struct Turn: Equatable {
        let id: String
        let agent: String
        let session: String
        let request: String
        let start: String
        let end: String
        let at: Date
        let files: [String]
    }

    /// The history's size past which Side stops taking snapshots (the folder is still reviewed).
    nonisolated(unsafe) static var sizeCapKiB = 1_000_000

    /// A snapshot of the folder as it is now, as a commit off to the side of the review's HEAD
    /// (its own index, so the review's is never touched). Nil when the history is full or git
    /// failed.
    static func snapshot(_ root: URL, message: String, parent: String? = nil, index name: String = "side-snapshot-index") -> String? {
        let gitDir = gitDirectory(for: root)
        let git = arguments(for: root)
        let cwd = root.path
        guard !isFull(root) else { return nil }
        let index = ["GIT_INDEX_FILE": gitDir.appendingPathComponent(name).path]
        guard GitPaths.runGit(git + ["add", "-A"], cwd: cwd, extraEnvironment: index).success else { return nil }
        let tree = GitPaths.runGit(git + ["write-tree"], cwd: cwd, extraEnvironment: index)
        guard tree.success, !tree.output.isEmpty else { return nil }
        let commit = GitPaths.runGit(git + ["commit-tree", tree.output] + (parent.map { ["-p", $0] } ?? []) + ["-m", message], cwd: cwd)
        return commit.success && !commit.output.isEmpty ? commit.output : nil
    }

    private static let ledgerRef = "refs/side/ledger"

    /// The folder now, for the record of changes (`ChangeSnapshots`): each the parent of the
    /// next on a ref of their own, so none is collected; the last again when nothing changed.
    /// Nil when Side keeps no history of the folder, when it's full, or when git failed.
    static func ledgerSnapshot(_ root: URL) -> String? {
        guard isKept(root) else { return nil }
        let git = arguments(for: root), cwd = root.path
        let previous = GitPaths.runGit(git + ["rev-parse", "--verify", "--quiet", ledgerRef], cwd: cwd)
        let parent = previous.success && !previous.output.isEmpty ? previous.output : nil
        // An index of its own: a turn's snapshot is taken at the same moment, on another queue.
        guard let made = snapshot(root, message: "Snapshot", parent: parent, index: "side-ledger-index") else { return nil }
        if let parent, GitPaths.runGit(git + ["diff", "--quiet", parent, made], cwd: cwd).success { return parent }
        _ = GitPaths.runGit(git + ["update-ref", ledgerRef, made], cwd: cwd)
        return made
    }

    /// Over the size cap: snapshots stop.
    static func isFull(_ root: URL) -> Bool {
        let counted = GitPaths.runGit(arguments(for: root) + ["count-objects", "-v"], cwd: root.path).output
        let kib = counted.split(separator: "\n").reduce(0) { total, line in
            let parts = line.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == "size" || parts[0] == "size-pack", let value = Int(parts[1]) else { return total }
            return total + value
        }
        return kib > sizeCapKiB
    }

    private static func startRef(_ session: String) -> String { "refs/side/turn-start/" + session.filter { $0.isLetter || $0.isNumber || $0 == "-" } }
    private static let turnsRef = "refs/side/turns"

    /// A turn began (UserPromptSubmit): the folder as it was.
    static func turnStarted(_ root: URL, session: String) {
        guard isKept(root), let start = snapshot(root, message: "Before a turn") else { return }
        _ = GitPaths.runGit(arguments(for: root) + ["update-ref", startRef(session), start], cwd: root.path)
    }

    /// A turn ended (Stop): kept as a turn when it changed anything.
    static func turnEnded(_ root: URL, session: String, agent: String, request: String) {
        guard isKept(root) else { return }
        let git = arguments(for: root), cwd = root.path
        let start = GitPaths.runGit(git + ["rev-parse", "--verify", "--quiet", startRef(session)], cwd: cwd)
        guard start.success, !start.output.isEmpty else { return }
        _ = GitPaths.runGit(git + ["update-ref", "-d", startRef(session)], cwd: cwd)
        let previous = GitPaths.runGit(git + ["rev-parse", "--verify", "--quiet", turnsRef], cwd: cwd)
        // Subject: agent, session, start, request (tabs between); the tree is the folder after.
        let request = request.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        guard let end = snapshot(root, message: [agent, session, start.output, String(request.prefix(200))].joined(separator: "\t"),
                                 parent: previous.success && !previous.output.isEmpty ? previous.output : nil) else { return }
        guard !GitPaths.runGit(git + ["diff", "--quiet", start.output, end], cwd: cwd).success else { return }
        _ = GitPaths.runGit(git + ["update-ref", turnsRef, end], cwd: cwd)
    }

    /// The turns that changed the folder, newest first.
    static func turns(_ root: URL, limit: Int = 20) -> [Turn] {
        guard isKept(root) else { return [] }
        let git = arguments(for: root), cwd = root.path
        let log = GitPaths.runGitRaw(git + ["log", turnsRef, "-n", String(limit), "--format=%H%x1f%ct%x1f%s"], cwd: cwd)
        guard log.success else { return [] }
        return log.output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { return nil }
            let subject = parts[2].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard subject.count == 4 else { return nil }
            let files = GitPaths.runGit(git + ["diff", "--name-only", subject[2], parts[0]], cwd: cwd).output.split(separator: "\n").map(String.init)
            return Turn(id: parts[0], agent: subject[0], session: subject[1], request: subject[3], start: subject[2], end: parts[0],
                        at: Date(timeIntervalSince1970: TimeInterval(parts[1]) ?? 0), files: files)
        }
    }

    /// Takes a turn's changes back out of the folder, as Discard does: what changed after it
    /// stays, unless it changed the same lines, when nothing is touched and the reason given.
    static func undo(_ turn: Turn, in root: URL) -> Result<Void, Refusal> {
        let git = arguments(for: root), cwd = root.path
        let patch = GitPaths.runGitRaw(git + ["diff", "--binary", turn.start, turn.end], cwd: cwd)
        guard patch.success else { return .failure(.gitFailed(patch.output)) }
        guard !patch.output.isEmpty else { return .success(()) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("side-undo-\(UUID().uuidString).patch")
        defer { try? FileManager.default.removeItem(at: file) }
        do { try (patch.output.hasSuffix("\n") ? patch.output : patch.output + "\n").write(to: file, atomically: true, encoding: .utf8) } catch { return .failure(.gitFailed(error.localizedDescription)) }
        let check = GitPaths.runGit(git + ["apply", "-R", "--check", "--whitespace=nowarn", file.path], cwd: cwd)
        guard check.success else { return .failure(.changedSince) }
        let applied = GitPaths.runGit(git + ["apply", "-R", "--whitespace=nowarn", file.path], cwd: cwd)
        return applied.success ? .success(()) : .failure(.gitFailed(applied.output))
    }

    /// A hook event, for a folder whose history Side keeps: a turn starting or ending there.
    /// Off the main thread, one at a time.
    static func note(_ event: HookEvent, request: String) {
        guard let cwd = event.cwd, let root = checkout(containing: URL(fileURLWithPath: cwd).appendingPathComponent("x"))?.root else { return }
        let name = event.name, session = event.sessionID, agent = event.agent
        switch name {
        case "UserPromptSubmit": queue.async { turnStarted(root, session: session) }
        case "Stop", "StopFailure": queue.async { turnEnded(root, session: session, agent: agent, request: request) }
        default: break
        }
    }
    private static let queue = DispatchQueue(label: "side.shadow-history", qos: .utility)

    /// Tests: forget which folders are kept.
    static func resetForTesting() { lock.withLock { kept = [] } }
}
