import XCTest
@testable import Side
@testable import SideAgents

/// The explorer's two pure pieces: what a folder lists, and what `git status` marks.
final class FileExplorerTests: XCTestCase {
    func testGitStatusMarksFilesAndEveryFolderAboveThem() {
        let root = URL(fileURLWithPath: "/tmp/proj")
        // porcelain v1 -z: modified, untracked, renamed (source follows), conflicted, deleted.
        let raw = " M src/app.swift\u{0}?? docs/new.md\u{0}R  lib/b.swift\u{0}lib/a.swift\u{0}UU core/merge.swift\u{0} D gone.txt\u{0}"
        let marks = FileExplorer.parseStatus(Data(raw.utf8), root: root)
        let cases: [(String, FileExplorer.GitMark?)] = [
            ("src/app.swift", .modified), ("src", .modified),
            ("docs/new.md", .added), ("docs", .added),  // only new inside → green
            ("lib/b.swift", .modified), ("lib/a.swift", nil),
            ("core/merge.swift", .conflicted), ("core", .conflicted),
            ("gone.txt", nil),
        ]
        // A folder with new and modified files inside reads as modified.
        let mixed = FileExplorer.parseStatus(Data(" M a/x.swift\u{0}?? a/y.swift\u{0}".utf8), root: root)
        XCTAssertEqual(mixed[root.appendingPathComponent("a").path], .modified)
        for (path, expected) in cases {
            XCTAssertEqual(marks[root.appendingPathComponent(path).path], expected, path)
        }
    }

    func testAFolderListsFoldersFirstAndSkipsHiddenAndGeneratedEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("explorer-\(UUID().uuidString)", isDirectory: true)
        for folder in ["b-folder", "node_modules", ".git"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["Makefile", "a.swift", "B.md", ".env", ".DS_Store"] {
            try Data().write(to: root.appendingPathComponent(file))
        }
        let names = FileExplorer.listDirectory(root).map(\.url.lastPathComponent)
        // Extension-less files (Makefile) are listed — the old tree came from an index that
        // dropped them. Dotfiles are too (`.env`, 2026-10-29); `.git` and `.DS_Store` aren't.
        XCTAssertEqual(Set(names), ["b-folder", ".env", "a.swift", "B.md", "Makefile"])
        XCTAssertEqual(names.first, "b-folder", "folders first")
    }

    /// 2026-10-29, the owner: the shortcut sometimes did nothing. A second press while it slid
    /// out hid it again, and the slide-out's end took away a panel shown again meanwhile.
    @MainActor
    func testTogglingQuicklyLeavesItWhereThePressesSay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("explorer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let explorer = FileExplorer()
        explorer.setRoot(root)
        defer { explorer.tearDown() }
        explorer.toggle(in: window)
        XCTAssertTrue(explorer.isShown)
        explorer.toggle(in: window)
        XCTAssertFalse(explorer.isShown, "the second press hides it")
        explorer.toggle(in: window)
        XCTAssertTrue(explorer.isShown, "a third, mid-slide, shows it again")
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(explorer.isVisible, "the slide-out's end didn't take it away")
    }

    /// 2026-11-28, the owner: "I can't open a file I newly created in the file explorer", and
    /// couldn't select several files. A new file, named, opens; several selected open together.
    @MainActor
    func testANewFileOpensAndSeveralOpenTogether() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("explorer-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "a".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let explorer = FileExplorer()
        explorer.setRoot(root)
        defer { explorer.tearDown() }
        var opened: [String] = []
        explorer.onOpen = { opened.append($0.lastPathComponent) }
        explorer.toggle(in: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        explorer.newFileForTesting(named: "notes.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes.md").path), "renamed on disk")
        XCTAssertFalse(explorer.nameTakesClicksForTesting("notes.md"), "its row's clicks reach the list, so a double-click opens it")
        explorer.openForTesting(["notes.md"])
        XCTAssertEqual(opened, ["notes.md"], "the new file opens")
        opened = []
        explorer.toggle(in: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        if !explorer.isShown { explorer.toggle(in: window); RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }
        explorer.openForTesting(["a.txt", "notes.md"])
        XCTAssertEqual(Set(opened), ["a.txt", "notes.md"], "several at once")
    }

    /// 2026-11-29, the owner: New File's name field closed by itself a moment later, leaving
    /// "untitled". The watcher's report of the new file reloaded its folder mid-rename.
    @MainActor
    func testTheWatcherDoesntEndANameBeingTyped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("explorer-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let explorer = FileExplorer()
        explorer.setRoot(root)
        defer { explorer.tearDown() }
        explorer.toggle(in: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        explorer.startNewFileForTesting()
        XCTAssertTrue(explorer.isRenamingForTesting)
        explorer.filesChanged([root.appendingPathComponent("untitled")])
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(explorer.isRenamingForTesting, "still naming it after the watcher's report")
        explorer.finishRenameForTesting("notes.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes.md").path))
    }
}
