import XCTest
import SideAgents
@testable import Side

/// SIDE_RFC_AGENT_STAGE_POLISH.md, step 5: the queue.
final class MessageQueueTests: XCTestCase {
    func testOnePerFinishedTurnInOrder() {
        var queue = MessageQueue()
        queue.add("first")
        queue.add("second")
        XCTAssertNil(queue.next(afterTurnEndedIn: .streaming), "only a turn's end sends")
        XCTAssertEqual(queue.next(afterTurnEndedIn: .finishedTurn)?.text, "first")
        XCTAssertEqual(queue.next(afterTurnEndedIn: .finishedTurn)?.text, "second")
        XCTAssertNil(queue.next(afterTurnEndedIn: .finishedTurn))
    }

    func testAStopOrAnErrorPausesUntilResumed() {
        var queue = MessageQueue()
        queue.add("first")
        queue.add("second")
        XCTAssertNil(queue.next(afterTurnEndedIn: .idle), "a Stop sends nothing")
        XCTAssertTrue(queue.isPaused)
        XCTAssertNil(queue.next(afterTurnEndedIn: .finishedTurn), "still paused")
        XCTAssertEqual(queue.resume()?.text, "first")
        XCTAssertFalse(queue.isPaused)
        XCTAssertNil(queue.next(afterTurnEndedIn: .blocked(.stalled)))
        XCTAssertTrue(queue.isPaused, "an error pauses too")
        queue.unpause()
        XCTAssertEqual(queue.next(afterTurnEndedIn: .finishedTurn)?.text, "second")
    }

    func testAStopWithNothingQueuedDoesntPause() {
        var queue = MessageQueue()
        XCTAssertNil(queue.next(afterTurnEndedIn: .idle))
        XCTAssertFalse(queue.isPaused)
    }

    func testTakingOneOutLeavesTheRestInOrder() {
        var queue = MessageQueue()
        queue.add("a"); queue.add("b"); queue.add("c")
        XCTAssertEqual(queue.take(queue.items[1].id)?.text, "b")
        XCTAssertEqual(queue.items.map(\.text), ["a", "c"])
        _ = queue.next(afterTurnEndedIn: .idle)
        queue.take(queue.items[0].id)
        queue.take(queue.items[0].id)
        XCTAssertFalse(queue.isPaused, "emptied, it isn't paused any more")
    }

    @MainActor func testTheStripShowsThePauseAndAtMostThree() {
        var queue = MessageQueue()
        for text in ["one", "two\nlines", "three", "four"] { queue.add(text) }
        _ = queue.next(afterTurnEndedIn: .idle)
        let strip = MessageQueueStrip()
        strip.show(queue)
        XCTAssertEqual(strip.linesForTesting, ["Paused after the turn stopped", "one", "two lines", "three", "+1 more"])
        strip.show(MessageQueue())
        XCTAssertTrue(strip.isHidden)
    }
}
