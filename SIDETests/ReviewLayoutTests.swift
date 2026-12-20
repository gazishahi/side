import AlloyAppKit
import SideAgents
import XCTest
@testable import Side

/// The diff view's layout (SIDE_RFC_FIND_REVIEW_TRACKS.md, R1): its folding and the file
/// headers that stay on top.
@MainActor
final class ReviewLayoutTests: XCTestCase {
    // MARK: The diff, driven by the list

    private let diff = (0..<6).map { i in
        "diff --git a/f\(i).swift b/f\(i).swift\n--- a/f\(i).swift\n+++ b/f\(i).swift\n@@ -1,30 +1,30 @@\n" +
            (0..<30).map { " let line\($0) = \(i)" }.joined(separator: "\n")
    }.joined(separator: "\n")

    private func makeDiffView() -> (NSWindow, DiffDocumentView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = DiffDocumentView()
        view.diffLayout = .unified
        window.contentView = NSView()
        window.contentView!.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: window.contentView!.topAnchor), view.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor), view.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
        ])
        window.orderFront(nil)
        return (window, view)
    }

    private func settle(_ window: NSWindow) {
        window.layoutIfNeeded()
        let deadline = Date().addingTimeInterval(0.1)
        while Date() < deadline { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
    }

    func testScrollingToAFileAndTheHeaderThatStaysOnTop() throws {
        let (window, view) = makeDiffView()
        defer { window.close() }
        var tops: [Int] = []
        view.onTopFileChange = { tops.append($0) }
        view.render(diffText: diff)
        settle(window)
        view.scrollToFile(3)
        settle(window)
        XCTAssertEqual(tops.last, 3)
        XCTAssertEqual(view.headerFramesForTesting[3]?.minY ?? -1, 0, accuracy: 0.5, "the file's header at the top")

        // Halfway into file 3: its header stays pinned at the top.
        let editor = try XCTUnwrap(view.editors.first)
        editor.scrollY += editor.documentLayout.lineHeight * 12
        settle(window)
        XCTAssertEqual(view.headerFramesForTesting[3]?.minY ?? -1, 0, accuracy: 0.5)
        XCTAssertEqual(tops.last, 3)
    }

    func testViewedFilesStartFoldedAndFoldingFromOutsideKeepsThePlace() throws {
        let (window, view) = makeDiffView()
        defer { window.close() }
        view.render(diffText: diff) { _ in [1] }
        settle(window)
        XCTAssertTrue(view.isFolded(1))
        let rows = view.rowCount
        view.setFolded(1, false)
        XCTAssertEqual(view.rowCount, rows + 32, "a hunk row, 30 lines and the gap after them back")
        view.scrollToFile(2)
        settle(window)
        view.setFolded(2, true)
        settle(window)
        XCTAssertEqual(view.headerFramesForTesting[2]?.minY ?? -1, 0, accuracy: 0.5, "folding the top file keeps its header where it was")
        var folds: [(Int, Bool)] = []
        view.onFoldChange = { folds.append(($0, $1)) }
        view.toggleFoldForTesting(0)
        XCTAssertEqual(folds.first?.0, 0)
        XCTAssertEqual(folds.first?.1, true)
    }
}
