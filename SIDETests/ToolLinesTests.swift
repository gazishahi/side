import XCTest
import SideAgents
@testable import Side

/// SIDE_RFC_AGENT_STAGE_POLISH.md, step 4: tool lines.
final class ToolLinesTests: XCTestCase {
    private func read(_ path: String, line: Int? = nil, title: String? = nil, status: AgentToolPresentation.Status = .completed) -> AgentToolPresentation {
        AgentToolPresentation(kind: .read, title: title ?? "Read \((path as NSString).lastPathComponent)",
                              locations: [.init(path: path, line: line)], status: status)
    }

    private func files(_ parts: [ToolLines.Part]) -> [String] {
        parts.compactMap { if case .file(_, let target) = $0 { return target } else { return nil } }
    }

    func testTheFileATitleNamesIsItsLinkAtItsLine() {
        let parts = ToolLines.parts(for: [read("SIDE/TrackPill.swift", line: 40)])
        XCTAssertEqual(ToolLines.plainText(for: [read("SIDE/TrackPill.swift", line: 40)]), "Read TrackPill.swift")
        XCTAssertEqual(files(parts), ["SIDE/TrackPill.swift#L40"])
    }

    func testFilesTheTitleDoesntNameFollowIt() {
        let search = AgentToolPresentation(kind: .edit, title: "Edit two files", locations: [.init(path: "a/One.swift"), .init(path: "b/Two.swift")], status: .completed)
        XCTAssertEqual(ToolLines.plainText(for: [search]), "Edit two files One.swift, Two.swift")
        XCTAssertEqual(files(ToolLines.parts(for: [search])), ["a/One.swift", "b/Two.swift"])
    }

    func testReadsInARowAreOneLineOfTheirFiles() {
        let tools = [read("A.swift"), read("B.swift"), read("A.swift", line: 9), read("C.swift"), read("D.swift")]
        XCTAssertEqual(ToolLines.plainText(for: tools), "Read 4 files: A.swift, B.swift, C.swift +1", "the same file twice counts once")
    }

    func testSearchesInARow() {
        let grep = { (pattern: String) in AgentToolPresentation(kind: .search, title: "grep \"\(pattern)\"", status: .completed, result: "3 matches") }
        XCTAssertEqual(ToolLines.plainText(for: [grep("pill"), grep("width"), grep("host")]), "Searched 3 times: grep \"pill\", grep \"width\" +1")
        XCTAssertEqual(ToolLines.plainText(for: [grep("pill")]), "grep \"pill\" — 3 matches", "one search says what it found")
    }

    func testRunningAndFailing() {
        XCTAssertEqual(ToolLines.plainText(for: [read("A.swift", status: .inProgress)]), "Read A.swift …")
        var failed = read("A.swift")
        failed.status = .failed
        failed.result = "File does not exist."
        XCTAssertEqual(ToolLines.plainText(for: [failed]), "Read A.swift — File does not exist.")
        XCTAssertEqual(ToolLines.plainText(for: [read("B.swift"), failed]), "Read 2 files: B.swift, A.swift · 1 failed")
        XCTAssertTrue(ToolLines.parts(for: [failed]).contains(.text(" — File does not exist.", .problem)))
    }

    // MARK: Edits

    func testAnEditsSnippetIsNumberedWhereItSitsInItsFile() throws {
        let file = "one\ntwo\nlet width = 1\nfour\n"
        XCTAssertEqual(AgentEditCard.line(of: "let width = 1", in: file), 3)
        XCTAssertNil(AgentEditCard.line(of: "o", in: file), "found twice: nowhere for sure")
        let root = FileManager.default.temporaryDirectory
        let diff = AgentEditCard.diffText(.init(path: "a.swift", oldText: "let width = 2", newText: "let width = 1"), startingAt: 3, root: root)
        XCTAssertTrue(diff.hasPrefix("@@ -3 +3 @@"), diff)
        XCTAssertFalse(diff.contains("No newline"), diff)
        let hunks = UnifiedDiff.parseHunks(diff)
        XCTAssertEqual(hunks.flatMap(\.lines).filter { $0.kind == .added }.first?.newNumber, 3)
    }

    func testShiftingKeepsCountsAndText() {
        XCTAssertEqual(AgentEditCard.shifted("@@ -1,2 +1,3 @@ func x\n a\n-b\n+c\n+d", by: 9), "@@ -10,2 +10,3 @@ func x\n a\n-b\n+c\n+d")
    }

    func testOnlyAFileThatsThereIsALink() {
        let text = ToolLines.attributed(ToolLines.parts(for: [read("A.swift"), read("Gone.swift")]), font: .systemFont(ofSize: 11), exists: { $0 == "A.swift" })
        let a = (text.string as NSString).range(of: "A.swift"), gone = (text.string as NSString).range(of: "Gone.swift")
        XCTAssertNotNil(text.attribute(.link, at: a.location, effectiveRange: nil))
        XCTAssertNil(text.attribute(.link, at: gone.location, effectiveRange: nil))
    }
}
