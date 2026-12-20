import AppKit
import SideAgents

/// Landing a branch: promoting it into its base, pushing it, opening its pull request. Branches
/// is where this is done (SIDE_RFC_CHANGES_LEDGER.md, phase 3: Changes records work and no
/// longer lands it). Whoever hosts it says where its sheets attach and where what happened is
/// said.
@MainActor
final class TrackLanding {
    weak var trackStore: TrackStore?
    weak var sessionStore: AgentSessionStore?
    /// The project's shared checkout, where a root track's base is checked out.
    var canonicalRoot: URL?
    var window: () -> NSWindow? = { nil }
    var onStatus: (String, NSColor) -> Void = { _, _ in }
    /// A promote is under way, or has ended.
    var onWorking: (Bool) -> Void = { _ in }
    var onLanded: () -> Void = {}

    private func say(_ text: String, _ color: NSColor = .secondaryLabelColor) { onStatus(text, color) }

    // MARK: - Publish: push the branch, open a pull request, check the remote

    /// Reads the remote state (and any pull request) off the main thread, then shows the menu.
    func publish(_ track: Track, cwd: String, show: @escaping @MainActor (NSMenu) -> Void) {
        guard let trackStore else { return }
        let baseRef = Self.baseRef(for: track, trackStore: trackStore)
        let branch = track.branchName
        say("Checking the remote\u{2026}")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = Publishing.state(branch: branch, baseRef: baseRef, cwd: cwd)
            let hasGH = GitHubCLI.executable() != nil
            let pullRequest: GitHubCLI.PullRequest?
            if hasGH, state.isOnRemote, case .github? = state.remote?.web {
                pullRequest = GitHubCLI.pullRequest(branch: branch, cwd: cwd)
            } else {
                pullRequest = nil
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.say("")
                self.showPublishMenu(track: track, baseRef: baseRef, cwd: cwd, state: state, hasGH: hasGH, pullRequest: pullRequest, show: show)
            }
        }
    }

    private func showPublishMenu(track: Track, baseRef: String, cwd: String, state: Publishing.State, hasGH: Bool, pullRequest: GitHubCLI.PullRequest?, show: @MainActor (NSMenu) -> Void) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, subtitle: String? = nil, enabled: Bool = true, action: (() -> Void)? = nil) {
            let entry = PublishMenuItem(title: title, handler: action)
            entry.subtitle = subtitle
            entry.isEnabled = enabled && action != nil
            menu.addItem(entry)
        }
        guard let remote = state.remote else {
            item("No remote", subtitle: "Add one in a terminal: git remote add origin <url>", enabled: false)
            show(menu)
            return
        }
        let branch = track.branchName
        item("\(remote.name) \u{00B7} \(remote.web?.displayName ?? remote.url)", enabled: false)
        menu.addItem(.separator())

        let pushSubtitle: String
        var canPush = true
        if state.remoteOnly > 0 {
            pushSubtitle = "\(remote.name) has \(state.remoteOnly) commit\(state.remoteOnly == 1 ? "" : "s") this branch doesn't. Pull them into the track first."
            canPush = false
        } else if !state.isOnRemote {
            pushSubtitle = "Not on \(remote.name) yet \u{00B7} \(state.unpushed) commit\(state.unpushed == 1 ? "" : "s")"
        } else if state.unpushed > 0 {
            pushSubtitle = "\(state.unpushed) commit\(state.unpushed == 1 ? "" : "s") to push"
        } else {
            pushSubtitle = "Up to date with \(remote.name)"
            canPush = false
        }
        item("Push \u{201C}\(branch)\u{201D}", subtitle: pushSubtitle, enabled: canPush) { [weak self] in
            self?.confirmPush(branch: branch, remote: remote, cwd: cwd, commits: state.unpushed)
        }

        if let pullRequest {
            item("View Pull Request #\(pullRequest.number)", subtitle: pullRequest.state.capitalized) { NSWorkspace.shared.open(pullRequest.url) }
        } else if let web = remote.web {
            let needsPush = !state.isOnRemote || state.unpushed > 0
            let kind = { if case .gitlab = web { return "Merge Request" } else { return "Pull Request" } }()
            if !state.baseIsOnRemote {
                item("Open \(kind)\u{2026}", subtitle: "\(baseRef) isn't on \(remote.name). Push it first.", enabled: false)
            } else {
                let finishes = hasGH && { if case .github = web { return true } else { return false } }() ? "" : " \u{00B7} finishes on \(web.displayName.split(separator: "/").first ?? "")"
                item(needsPush ? "Push and Open \(kind)\u{2026}" : "Open \(kind)\u{2026}", subtitle: "Into \(baseRef)\(finishes)", enabled: canPush || !needsPush) { [weak self] in
                    self?.confirmPullRequest(track: track, baseRef: baseRef, remote: remote, web: web, cwd: cwd, pushFirst: needsPush, commits: state.unpushed, useGH: hasGH)
                }
            }
        }

        menu.addItem(.separator())
        item("Check \(remote.name) for New Commits", subtitle: nil) { [weak self] in
            self?.fetchRemote(remote: remote, baseRef: baseRef, branch: branch, cwd: cwd)
        }
        show(menu)
    }

    private func confirmPush(branch: String, remote: Publishing.Remote, cwd: String, commits: Int) {
        guard let window = window() else { return }
        let alert = NSAlert()
        alert.messageText = "Push \u{201C}\(branch)\u{201D} to \(remote.name)?"
        alert.informativeText = "Publishes \(commits) commit\(commits == 1 ? "" : "s") to \(remote.web?.displayName ?? remote.url). Anyone with access to that repository can see them."
        alert.addButton(withTitle: "Push")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.say("Pushing\u{2026}")
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Publishing.push(branch: branch, remote: remote.name, cwd: cwd)
                DispatchQueue.main.async {
                    self?.say(result.message, result.succeeded ? DS.Color.statusVerified : DS.Color.statusNeedsYou)
                }
            }
        }
    }

    private func confirmPullRequest(track: Track, baseRef: String, remote: Publishing.Remote, web: Publishing.WebHost, cwd: String, pushFirst: Bool, commits: Int, useGH: Bool) {
        guard let window = window() else { return }
        let direct = useGH && { if case .github = web { return true } else { return false } }()
        let alert = NSAlert()
        alert.messageText = "Open a pull request into \(baseRef)?"
        var detail = pushFirst ? "Pushes \(commits) commit\(commits == 1 ? "" : "s") to \(remote.name) first. " : ""
        detail += direct
            ? "Side opens it on GitHub with gh, as you. The description lists the track's checkpoints and what was verified."
            : "Your browser opens the new pull request page with the title and description filled in; you finish it there."
        alert.informativeText = detail
        let title = NSTextField(frame: NSRect(x: 0, y: 0, width: TracksWorkspaceViewController.alertFieldWidth, height: 24))
        title.stringValue = track.intent.isEmpty ? track.branchName : track.intent
        title.setAccessibilityLabel("Pull request title")
        alert.accessoryView = title
        alert.addButton(withTitle: "Open Pull Request")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = title
        let body = Publishing.pullRequestBody(intent: track.intent, checkpoints: sessionStore?.checkpoints(forTrackKey: track.branchName) ?? [])
        let branch = track.branchName
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let titleText = title.stringValue.trimmingCharacters(in: .whitespaces).isEmpty ? branch : title.stringValue
            self?.say(pushFirst ? "Pushing\u{2026}" : "Opening the pull request\u{2026}")
            DispatchQueue.global(qos: .userInitiated).async {
                if pushFirst {
                    let pushed = Publishing.push(branch: branch, remote: remote.name, cwd: cwd)
                    guard pushed.succeeded else {
                        DispatchQueue.main.async { self?.say(pushed.message, DS.Color.statusNeedsYou) }
                        return
                    }
                }
                if direct {
                    let created = GitHubCLI.create(base: baseRef, branch: branch, title: titleText, body: body, cwd: cwd)
                    DispatchQueue.main.async {
                        switch created {
                        case .success(let url):
                            self?.say("Pull request opened.", DS.Color.statusVerified)
                            NSWorkspace.shared.open(url)
                        case .failure(let failure):
                            self?.say("Couldn't open the pull request: \(failure.message)", DS.Color.statusNeedsYou)
                        }
                    }
                } else if let url = Publishing.newPullRequestURL(host: web, base: baseRef, branch: branch, title: titleText, body: body) {
                    DispatchQueue.main.async {
                        self?.say("Finish the pull request in your browser.")
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    private func fetchRemote(remote: Publishing.Remote, baseRef: String, branch: String, cwd: String) {
        say("Checking \(remote.name)\u{2026}")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Publishing.fetch(remote: remote.name, cwd: cwd)
            let state = Publishing.state(branch: branch, baseRef: baseRef, cwd: cwd)
            DispatchQueue.main.async {
                guard fetched.succeeded else { self?.say(fetched.message, DS.Color.statusNeedsYou); return }
                if state.baseBehindRemote > 0 {
                    self?.say("\(baseRef) on \(remote.name) has \(state.baseBehindRemote) commit\(state.baseBehindRemote == 1 ? "" : "s") you don't have yet. Update \(baseRef) before promoting.", DS.Color.statusNeedsYou)
                } else if state.remoteOnly > 0 {
                    self?.say("\(remote.name) has \(state.remoteOnly) commit\(state.remoteOnly == 1 ? "" : "s") on \(branch) this track doesn't.", DS.Color.statusNeedsYou)
                } else {
                    self?.say("Up to date with \(remote.name).", DS.Color.statusVerified)
                }
            }
        }
    }

    // MARK: - Promote

    func promote(_ track: Track) {
        guard let trackStore, let window = window() else { return }
        let baseRef = Self.baseRef(for: track, trackStore: trackStore)
        guard let target = mergeTarget(for: track, trackStore: trackStore) else {
            say("\u{201C}\(baseRef)\u{201D}'s working copy has been removed. Resume it in Bracks before promoting into it.", DS.Color.statusNeedsYou)
            return
        }
        // Verification is the point of recording it: promoting known-broken work should take a
        // deliberate second decision, not the same click as promoting verified work. A *failed*
        // verification is stated as such and the default button becomes Cancel; merely
        // unverified is mentioned without obstructing, since plenty of work legitimately has no
        // test to run.
        let checkpoints = sessionStore?.checkpoints(forTrackKey: track.branchName) ?? []
        let latestVerified = checkpoints.sorted { $0.createdAt > $1.createdAt }.first { $0.verification != nil }
        let failedVerification = latestVerified?.verification.flatMap { $0.passed ? nil : $0 }
        let staleness = Self.verificationStalenessCaveat(checkpoints: checkpoints)
        let orphaned = Self.orphanedStackNote(for: track, trackStore: trackStore, checkpoints: checkpoints)
        let unpromoted = trackStore.unpromotedChildren(of: track)

        let alert = NSAlert()
        alert.messageText = failedVerification == nil ? "Promote to \(baseRef)?" : "Promote work that failed \(failedVerification!.taskName)?"
        var detail = "This merges \(track.branchName) into \(baseRef) in \(target.isParent ? "that track's" : "your main") working copy. \(track.intent.isEmpty ? "" : "\u{201C}\(track.intent)\u{201D}")"
        if let failedVerification {
            alert.alertStyle = .warning
            detail += "\n\n\(failedVerification.taskName) last ran against this track and did not pass"
                + (failedVerification.exitCode.map { " (exit \($0))" } ?? "")
                + ". Promoting merges it anyway."
        } else if latestVerified == nil, !checkpoints.isEmpty {
            detail += "\n\nNothing has been verified on this track: no task has been run against these changes."
        } else if let staleness {
            detail += "\n\n" + staleness
        }
        if let recorded = Self.recordNote(branch: track.branchName, baseRef: baseRef, cwd: track.workingDirectoryPath ?? target.root.path) { detail += "\n\n" + recorded }
        if let orphaned {
            alert.alertStyle = .warning
            detail += "\n\n" + orphaned
        }
        if let stranded = Self.unpromotedStackNote(unpromoted, baseRef: baseRef) {
            alert.alertStyle = .warning
            detail += "\n\n" + stranded
        }
        alert.informativeText = detail
        alert.addButton(withTitle: unpromoted.isEmpty ? "Promote" : "Promote and Restack")
        alert.addButton(withTitle: "Cancel")
        // Cancel is the safe default when the evidence says the work is broken, isn't all this
        // track's, or would leave stacked work behind.
        if failedVerification != nil || orphaned != nil || !unpromoted.isEmpty { alert.buttons.last?.keyEquivalent = "\r"; alert.buttons.first?.keyEquivalent = "" }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.promote(track: track, baseRef: baseRef, mergeRoot: target.root, trackStore: trackStore, restack: !unpromoted.isEmpty)
        }
    }

    /// Where a track's changes actually land, and what they land on top of. A root track's base
    /// is the project default, merged into the canonical (shared) checkout — unchanged from
    /// before stacking existed. A stacked track's base is its *parent's own branch*, and that
    /// only exists checked out in the parent's own worktree — never the canonical root, which
    /// might be sitting on a completely different branch. `nil` means there's nowhere to merge
    /// into right now (a stacked track whose parent's worktree was removed via "Remove Working
    /// Copy" and hasn't been re-materialized).
    func mergeTarget(for track: Track, trackStore: TrackStore) -> (root: URL, isParent: Bool)? {
        guard let parentId = track.parentTrackId, let parent = trackStore.tracks.first(where: { $0.id == parentId }) else {
            guard let canonicalRoot else { return nil }
            return (canonicalRoot, false)
        }
        guard let parentPath = parent.workingDirectoryPath else { return nil }
        return (URL(fileURLWithPath: parentPath), true)
    }

    /// A stacked track whose parent track was deleted: with no parent, its base falls back to
    /// the default branch, and its branch still carries the parent's commits, so promoting it
    /// merges the deleted track's work into main too (2026-09-30 audit, H14). Nil for any
    /// other track. Says how many of the commits are this track's own checkpoints.
    static func orphanedStackNote(for track: Track, trackStore: TrackStore, checkpoints: [Checkpoint]) -> String? {
        guard let parentId = track.parentTrackId, !trackStore.tracks.contains(where: { $0.id == parentId }) else { return nil }
        let baseRef = trackStore.defaultBranchName()
        let ahead = GitPaths.runGit(["rev-list", "\(baseRef)..\(track.branchName)"], cwd: trackStore.projectRoot.path)
        let shas = ahead.success ? ahead.output.split(separator: "\n").map(String.init) : []
        let own = shas.filter { sha in checkpoints.contains { $0.gitCommitSHA.map { sha.hasPrefix($0) || $0.hasPrefix(sha) } ?? false } }.count
        let others = shas.count - own
        guard others > 0 else { return nil }
        return "This track was stacked on a track that has since been deleted, so its branch also carries that track\u{2019}s work: \(others) of its \(shas.count) commit\(shas.count == 1 ? "" : "s") ahead of \(baseRef) aren\u{2019}t this track\u{2019}s checkpoints. Promoting merges all of them into \(baseRef)."
    }

    /// Promoting a track that still has stacked tracks on it: they promote into this track's
    /// branch, and once this track has landed nothing would carry their work further. Names
    /// them and says what Promote and Restack does. Nil when nothing is stacked and unpromoted.
    static func unpromotedStackNote(_ children: [Track], baseRef: String) -> String? {
        guard !children.isEmpty else { return nil }
        let one = children.count == 1
        let names = ListFormatter.localizedString(byJoining: children.map { "\u{201C}\($0.intent.isEmpty ? $0.branchName : $0.intent)\u{201D}" })
        return "\(names) \(one ? "is" : "are") stacked on this track and \(one ? "hasn\u{2019}t" : "haven\u{2019}t") been promoted into it. "
            + "Promote and Restack lands this track on \(baseRef) and stacks \(one ? "it" : "them") on \(baseRef) instead, so \(one ? "its" : "their") changes still reach \(baseRef) when promoted. "
            + "To land \(one ? "it" : "them") with this track, cancel and promote \(one ? "it" : "them") first."
    }

    /// "Verified, but not the newest changes." A pass on checkpoint N said nothing about N+1…N+3,
    /// yet the dialog treated the most recent pass as current. `ranAt` was stored and never
    /// compared. (2026-09-01 audit, H14c.) `nil` when the newest checkpoint is itself verified, or
    /// when nothing is verified at all — those cases have their own wording.
    nonisolated static func verificationStalenessCaveat(checkpoints: [Checkpoint]) -> String? {
        let newestFirst = checkpoints.sorted { $0.createdAt > $1.createdAt }
        guard let newest = newestFirst.first, newest.verification == nil,
              let verifiedIndex = newestFirst.firstIndex(where: { $0.verification?.passed == true }) else { return nil }
        let behind = verifiedIndex
        return "The last passing verification was \(behind) checkpoint\(behind == 1 ? "" : "s") ago. The newest changes have not been verified."
    }

    /// What the record of work says of the changes a promote would land (Changes): how many,
    /// how they were checked, and how many of the untested were never opened. Nil when the
    /// record has none of them.
    nonisolated static func recordNote(branch: String, baseRef: String, cwd: String) -> String? {
        let ahead = GitPaths.runGitRaw(["rev-list", "--max-count=\(ChangeActions.unpushedLimit)", "\(baseRef)..\(branch)"], cwd: cwd)
        let folder = URL(fileURLWithPath: cwd, isDirectory: true)
        let landing = ChangeWords.unpushed(ChangeLedgerStore.shared.changes(in: folder), commits: ahead.output.split(separator: "\n").map(String.init))
        guard ahead.success, !landing.isEmpty else { return nil }
        var note = "The record has \(ChangeWords.count(landing.count, "change")) in it." + ChangeWords.checked(landing)
        let unlooked = ChangeWords.unlooked(landing, opened: ChangesSeen.shared.opened(in: folder)).count
        if unlooked > 0 { note += " You haven\u{2019}t opened \(unlooked) that \(unlooked == 1 ? "wasn\u{2019}t" : "weren\u{2019}t") tested." }
        return note
    }

    static func baseRef(for track: Track, trackStore: TrackStore) -> String {
        guard let parentId = track.parentTrackId, let parent = trackStore.tracks.first(where: { $0.id == parentId }) else {
            return trackStore.defaultBranchName()
        }
        return parent.branchName
    }

    /// Runs entirely against `mergeRoot` — the track's actual base's own working copy (the
    /// canonical checkout for a root track, the parent track's own worktree for a stacked one) —
    /// never the track's own worktree, since promoting means moving the *base* forward, not the
    /// track's. Never leaves that working copy mid-merge: any conflict aborts immediately rather
    /// than leaving other windows/stages looking at a half-merged base.
    func promote(track: Track, baseRef: String, mergeRoot: URL, trackStore: TrackStore, restack: Bool = false) {
        onWorking(true)
        say("Promoting\u{2026}")
        let cwd = mergeRoot.path
        let branchName = track.branchName
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Self.performMerge(branchName: branchName, baseRef: baseRef, intent: track.intent, cwd: cwd)
            DispatchQueue.main.async {
                guard let self else { return }
                self.say(outcome.message, outcome.succeeded ? DS.Color.statusVerified : DS.Color.statusNeedsYou)
                self.onWorking(false)
                if outcome.succeeded {
                    if restack { trackStore.restackChildren(of: track) }
                    trackStore.setStatus(.completed, for: track)
                    self.onLanded()
                }
            }
        }
    }

    // Internal rather than private so the refusal paths can be exercised against a real repo.
    nonisolated static func performMerge(branchName: String, baseRef: String, intent: String, cwd: String) -> (succeeded: Bool, message: String) {
        // A status git couldn't read is not a clean tree (2026-09-30 audit, GIT-11).
        guard let dirty = GitPaths.dirtyPaths(cwd: cwd) else {
            return (false, "⚠︎ git couldn\u{2019}t read the status of \(cwd), so Side can\u{2019}t tell whether it has uncommitted changes. Nothing was promoted.")
        }
        guard dirty.isEmpty else {
            return (false, "⚠︎ Your main working copy has uncommitted changes. Commit or stash them first.")
        }
        // A detached HEAD is a hard refusal, not a skipped checkout. `symbolic-ref` fails when
        // HEAD points at a commit rather than a branch; the old code took that failure as "no
        // branch to compare against" and merged anyway — onto the detached commit — then printed
        // "✓ Promoted to main" and marked the track completed while main had not moved and the
        // merge commit was reachable only through the reflog. False success on the one action
        // "main is canonical" exists to protect. Found by the 2026-09-01 audit.
        let currentBranch = GitPaths.runGit(["symbolic-ref", "--short", "HEAD"], cwd: cwd)
        guard currentBranch.success else {
            return (false, "⚠︎ The checkout at \(cwd) is detached, not on any branch. Check out \(baseRef) there first, then promote.")
        }
        if currentBranch.output != baseRef {
            let checkout = GitPaths.runGit(["checkout", baseRef], cwd: cwd)
            guard checkout.success else { return (false, "⚠︎ Couldn't check out \(baseRef): \(checkout.output.prefix(200))") }
            // Trust the branch we are on, not the command that was supposed to put us there.
            let landed = GitPaths.runGit(["symbolic-ref", "--short", "HEAD"], cwd: cwd)
            guard landed.success, landed.output == baseRef else {
                return (false, "⚠︎ Expected to be on \(baseRef) after checkout but HEAD is \(landed.output.isEmpty ? "detached" : landed.output). Nothing was merged.")
            }
        }
        let ahead = GitPaths.runGit(["rev-list", "--count", "\(baseRef)..\(branchName)"], cwd: cwd)
        if ahead.success, Int(ahead.output) == 0 {
            return (false, "Nothing to promote. There are no commits ahead of \(baseRef).")
        }
        let mergeAttempt = GitPaths.runGit(["merge", "--no-commit", "--no-ff", branchName], cwd: cwd)
        guard mergeAttempt.success else {
            GitPaths.runGit(["merge", "--abort"], cwd: cwd)
            return (false, "⚠︎ Merging would conflict with \(baseRef). Resolve it manually (for example, rebase the track) and try again.")
        }
        let message = intent.isEmpty ? "Merge \(branchName)" : "Merge: \(intent)"
        let commit = GitPaths.runGit(["commit", "-m", message], cwd: cwd)
        guard commit.success else {
            GitPaths.runGit(["merge", "--abort"], cwd: cwd)
            return (false, "⚠︎ Couldn't finalize the merge commit.")
        }
        let sha = GitPaths.runGit(["rev-parse", "--short", "HEAD"], cwd: cwd)
        return (true, "✓ Promoted to \(baseRef) (\(sha.success ? sha.output : "?")).")
    }
}

/// A menu item that runs a closure: Publish's items carry their action with them.
private final class PublishMenuItem: NSMenuItem {
    private let handler: (() -> Void)?
    init(title: String, handler: (() -> Void)?) {
        self.handler = handler
        super.init(title: title, action: handler == nil ? nil : #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { handler?() }
}
