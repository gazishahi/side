import XCTest
@testable import Side

/// SIDE_RFC_AGENT_STAGE_POLISH.md, step 2: a streamed reply revealed at an even pace, formatted
/// as it arrives, and settled without re-flowing.
@MainActor
final class StreamingRevealTests: XCTestCase {
    // MARK: Measuring

    /// The probe's arithmetic: a chunk's first glyph and its last, on the display; a frame late.
    func testTheProbeTimesAChunkToTheDisplayAndCountsALateFrame() {
        let probe = StreamProbe(isOn: true)
        let refresh = 1.0 / 60
        probe.arrived(bytes: 10, at: 0)
        probe.frame(time: 0.010, target: 0.010 + refresh, interval: refresh, shown: 4, work: 0.001, continued: false)
        probe.frame(time: 0.010 + refresh, target: 0.010 + 2 * refresh, interval: refresh, shown: 10, work: 0.002, continued: true)
        // The next frame came three refreshes later: two were dropped, counted as one late frame.
        probe.frame(time: 0.010 + 4 * refresh, target: 0.010 + 5 * refresh, interval: refresh, shown: 10, work: 0.001, continued: true)
        // After the loop stopped and started again: not a drop.
        probe.frame(time: 1.0, target: 1.0 + refresh, interval: refresh, shown: 10, work: 0.001, continued: false)
        let report = probe.report()
        XCTAssertEqual(report.chunks, 1)
        XCTAssertEqual(report.firstGlyph.p50, (0.010 + refresh) * 1000, accuracy: 0.01)
        XCTAssertEqual(report.allShown.p50, (0.010 + 2 * refresh) * 1000, accuracy: 0.01)
        XCTAssertEqual(report.dropped, 1)
        XCTAssertEqual(report.frames, 4)
        XCTAssertFalse(StreamProbe(isOn: false).isOn)
    }

    // MARK: Finished blocks

    func testBlocksFinishAtABlankLine() {
        let text = "First paragraph.\n\nSecond, still arriv"
        XCTAssertEqual(MarkdownRenderer.finishedBlocksEnd(in: text), "First paragraph.\n\n".utf8.count)
        XCTAssertEqual(MarkdownRenderer.finishedBlocksEnd(in: "No blank line yet\n"), 0)
    }

    func testABlankLineInsideAnOpenFenceFinishesNothing() {
        let text = "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n"
        XCTAssertEqual(MarkdownRenderer.finishedBlocksEnd(in: text), "Intro.\n\n".utf8.count)
        let closed = text + "```\nAfter"
        XCTAssertEqual(MarkdownRenderer.finishedBlocksEnd(in: closed), (text + "```\n").utf8.count, "a closing fence finishes its block")
    }

    func testSearchingOnFromAFinishedEndFindsTheSame() {
        let text = "One.\n\nTwo.\n\n```\ncode\n```\nThree"
        let first = MarkdownRenderer.finishedBlocksEnd(in: "One.\n\nTw")
        XCTAssertEqual(MarkdownRenderer.finishedBlocksEnd(in: text, from: first), MarkdownRenderer.finishedBlocksEnd(in: text))
    }

    // MARK: Pace

    /// A burst shows over several frames, not at once, and is all shown within about a second.
    func testABurstIsRevealedOverFramesAndCatchesUp() {
        var pacer = StreamPacer()
        pacer.receive(String(repeating: "word ", count: 400))  // 2,000 bytes at once
        pacer.advance(by: 1.0 / 60)
        // A frame's share of the gap (frame ÷ horizon), not the lump.
        XCTAssertEqual(Double(pacer.shown), 2000 * (1.0 / 60) / StreamPacer.horizon, accuracy: 2, "the first frame shows a share, not the lump")
        XCTAssertLessThan(pacer.shown, 1000)
        XCTAssertGreaterThan(pacer.shown, 0)
        var frames = 1
        while !pacer.isCaughtUp, frames < 600 { pacer.advance(by: 1.0 / 60); frames += 1 }
        XCTAssertLessThanOrEqual(frames, 90, "caught up within 1.5 s")
    }

    /// A steady stream is shown about `horizon` behind, however fast it comes.
    func testASteadyStreamLagsAboutTheHorizon() {
        for bytesPerSecond in [300.0, 3_000.0] {
            var pacer = StreamPacer()
            var text = ""
            let frame = 1.0 / 60
            for tick in 0..<180 {  // 3 s, a chunk every 3 frames
                if tick % 3 == 0 { text += String(repeating: "a", count: Int(bytesPerSecond * frame * 3)); pacer.receive(text) }
                pacer.advance(by: frame)
            }
            let lag = Double(text.utf8.count - pacer.shown) / bytesPerSecond
            XCTAssertEqual(lag, StreamPacer.horizon, accuracy: 0.08, "\(bytesPerSecond) B/s")
        }
    }

    /// What's shown always ends on a whole character: no half of an emoji or accent.
    func testTheShownTextEndsOnACharacter() {
        let text = String(repeating: "👋🏽 café 🇯🇵 ", count: 40)
        var pacer = StreamPacer()
        pacer.receive(text)
        while !pacer.isCaughtUp {
            pacer.advance(by: 1.0 / 120)
            XCTAssertTrue(text.hasPrefix(pacer.visible))
            XCTAssertEqual(pacer.visible.utf8.count, pacer.shown)
        }
    }

    // MARK: Drawn as it arrives

    private let reply = """
    Here's what changed:

    - **TrackPill** measures its title once
    - `ChromeHost` no longer asks twice

    ## Why

    The pill measured twice, see `TrackPill.swift`.

    ```swift
    let width = title.size()

    return width
    ```
    That's all.
    """

    /// Streamed in small pieces, the bubble ends up drawing exactly what the settled message
    /// draws: the end of the stream re-flows nothing.
    func testAStreamedReplyEndsAsTheSettledOneDraws() {
        let streamed = TextBlockView(style: .received, body: "", maxBubbleWidth: 620)
        var text = ""
        for character in reply {
            text.append(character)
            streamed.setBody(text, streaming: true)
        }
        // Fades over: the colors are the blocks' own.
        let after = Date().addingTimeInterval(TextBlockView.blockFade + 0.05)
        while Date() < after { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        streamed.stepFade()
        XCTAssertFalse(streamed.isFading)
        let settled = TextBlockView(style: .received, body: reply, maxBubbleWidth: 620)
        let drawn = streamed.renderedBody, final = settled.renderedBody
        XCTAssertEqual(drawn.string.trimmingCharacters(in: .whitespacesAndNewlines), final.string)
        for location in stride(from: 0, to: final.length, by: 1) {
            let a = drawn.attributes(at: location, effectiveRange: nil), b = final.attributes(at: location, effectiveRange: nil)
            XCTAssertEqual(a[.font] as? NSFont, b[.font] as? NSFont, "font at \(location)")
            XCTAssertEqual((a[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacing, (b[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacing, "spacing at \(location)")
            XCTAssertEqual(a[MarkdownRenderer.codeBlockKey] as? Bool, b[MarkdownRenderer.codeBlockKey] as? Bool, "code block at \(location)")
            XCTAssertEqual(a[.foregroundColor] as? NSColor, b[.foregroundColor] as? NSColor, "color at \(location)")
        }
        XCTAssertEqual(streamed.bodySize.height, settled.bodySize.height, accuracy: 1)
    }

    /// The bubble only grows while a reply streams. A line's opening markup drew as text and then
    /// vanished when it became a list item, heading or fence: the bubble shrank and grew back,
    /// which read as shaking.
    func testTheBubbleNeverShrinksWhileStreaming() {
        let bubble = TextBlockView(style: .received, body: "", maxBubbleWidth: 620)
        var text = "", tallest: CGFloat = 0
        for character in reply + "\n\n1. One\n2. Two\n\n> Quoted\n\n---\n\nEnd." {
            text.append(character)
            bubble.setBody(text, streaming: true)
            XCTAssertGreaterThanOrEqual(bubble.bodySize.height, tallest, "shrank at \(text.suffix(20).debugDescription)")
            tallest = max(tallest, bubble.bodySize.height)
        }
    }

    /// Mid-stream the reply is already formatted: no raw `**` or fence on screen, and an open
    /// fence is a code block from its first line.
    func testMarkdownIsFormattedWhileItArrives() {
        let bubble = TextBlockView(style: .received, body: "", maxBubbleWidth: 620)
        bubble.setBody("Done:\n\n- **TrackPill** measures once\n\n```swift\nlet width = 1\n", streaming: true)
        let drawn = bubble.renderedBody
        XCTAssertFalse(drawn.string.contains("**"))
        XCTAssertFalse(drawn.string.contains("```"))
        let code = (drawn.string as NSString).range(of: "let width")
        XCTAssertEqual(drawn.attribute(MarkdownRenderer.codeBlockKey, at: code.location, effectiveRange: nil) as? Bool, true)
    }

    // MARK: Rich blocks while streaming

    private let richReply = """
    Timings:

    ```csv
    surface,before,after
    Pill,12,3
    ```

    Between the blocks.

    | File | Lines |
    |---|---:|
    | TrackPill.swift | 40 |

    ```svg
    <svg xmlns="http://www.w3.org/2000/svg" width="120" height="40"><circle cx="20" cy="20" r="16" fill="teal"/></svg>
    ```

    One paragraph after.

    And another.
    """

    private func streamingMessage(_ text: String) -> RichMessageView {
        RichMessageView(streaming: text, image: { _ in nil },
                        bubble: { TextBlockView(style: .received, body: $0, maxBubbleWidth: 620) },
                        bubbleIn: { $0 as? TextBlockView }, maxWidth: 620)
    }

    private func shape(_ message: RichMessageView) -> [String] {
        message.arrangedSubviews.filter { !$0.isHidden }.map { view in
            if let card = view as? RichBlockView { return "\(card.block.kind)" }
            return (view as? TextBlockView)?.plainText ?? "?"
        }
    }

    /// Each block is drawn once it's finished, while the rest is still arriving; the message ends
    /// as the finished message is drawn, without being built again.
    func testABlockIsDrawnAsSoonAsItIsFinished() {
        XCTAssertFalse(RichMessageView.streamedTextHoldsBlock("Timings:\n\n```csv\na,b\n1,2\n", image: { _ in nil }), "an open fence is text")
        let message = streamingMessage("")
        var text = "", blocksSeen: [Int] = []
        for character in richReply {
            text.append(character)
            message.stream(text)
            blocksSeen.append(message.blockViews.count)
            if text.hasSuffix("Pill,12,3\n") { XCTAssertEqual(message.blockViews.count, 0, "the table is still arriving") }
            if text.hasSuffix("Pill,12,3\n```\n") { XCTAssertEqual(message.blockViews.count, 1, "its fence closed: drawn") }
            if text.hasSuffix("| 40 |\n") { XCTAssertEqual(message.blockViews.count, 1, "a Markdown table ends at a blank line") }
            if text.hasSuffix("| 40 |\n\n") { XCTAssertEqual(message.blockViews.count, 2) }
        }
        XCTAssertEqual(blocksSeen, blocksSeen.sorted(), "a block, once drawn, stays")
        let blocks = message.blockViews
        message.finishStreaming(richReply)
        XCTAssertFalse(message.isStreaming)
        XCTAssertEqual(message.blockViews, blocks, "the blocks drawn while streaming are kept, not drawn again")
        let settled = RichMessageView(segments: RichBlocks.segments(richReply), bubble: { TextBlockView(style: .received, body: $0, maxBubbleWidth: 620) }, maxWidth: 620)
        XCTAssertEqual(shape(message), shape(settled))
        XCTAssertEqual(shape(message), ["Timings:", "table", "Between the blocks.", "table", "svg", "One paragraph after.\n\nAnd another."])
    }

    /// A Markdown table's rows wait for the table to end, instead of showing as pipes; in a code
    /// block they're code, and show.
    func testATableArrivingIsHeldUntilItEnds() {
        XCTAssertEqual(TextBlockView.withoutPendingMarkup("Intro.\n\n| a | b |\n|---|---|\n| 1 |"), "Intro.\n\n")
        XCTAssertEqual(TextBlockView.withoutPendingMarkup("Intro.\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter"), "Intro.\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter")
        XCTAssertEqual(TextBlockView.withoutPendingMarkup("```\n| in code |\n"), "```\n| in code |\n")
    }

    /// A reply that ends on a block, with no blank line after it, draws it at the end.
    func testABlockAtTheVeryEndIsDrawnWhenTheTurnEnds() {
        let text = "Here:\n\n| a | b |\n|---|---|\n| 1 | 2 |"
        let message = streamingMessage(text)
        XCTAssertEqual(message.blockViews.count, 0)
        message.finishStreaming(text)
        XCTAssertEqual(shape(message), ["Here:", "table"])
    }

    /// A block fades in once. Its fade done, the text still arriving in it (and its finishing)
    /// doesn't start another: that replayed every 0.3 s and read as a flicker.
    func testABlockFadesInOnceNotAgainAsItGrows() {
        let bubble = TextBlockView(style: .received, body: "", maxBubbleWidth: 620)
        bubble.setBody("The first words", streaming: true)
        guard bubble.isFading else { return }  // Reduce Motion: no fades at all.
        let after = Date().addingTimeInterval(TextBlockView.blockFade + 0.05)
        while Date() < after { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        bubble.stepFade()
        XCTAssertFalse(bubble.isFading)
        bubble.setBody("The first words, and more of them", streaming: true)
        XCTAssertFalse(bubble.isFading, "still arriving: not faded again")
        bubble.setBody("The first words, and more of them.\n\n", streaming: true)
        XCTAssertFalse(bubble.isFading, "finished: not faded again")
        bubble.setBody("The first words, and more of them.\n\nA new block", streaming: true)
        XCTAssertTrue(bubble.isFading, "a new block fades in")
    }

    /// A block that's finished isn't drawn again: the open block alone changes.
    func testFinishedBlocksAreLeftAlone() {
        let bubble = TextBlockView(style: .received, body: "", maxBubbleWidth: 620)
        bubble.setBody("First block.\n\nSecond", streaming: true)
        let storage = bubble.renderedBody
        let firstEnd = (storage.string as NSString).range(of: "Second").location
        bubble.setBody("First block.\n\nSecond block, longer now", streaming: true)
        let after = bubble.renderedBody
        XCTAssertEqual(after.attributedSubstring(from: NSRange(location: 0, length: firstEnd)).string,
                       storage.attributedSubstring(from: NSRange(location: 0, length: firstEnd)).string)
        XCTAssertTrue(after.string.hasSuffix("Second block, longer now\n"))
    }
}
