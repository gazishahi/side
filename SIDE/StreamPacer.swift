import Foundation

/// Paced reveal for a streamed reply (SIDE_RFC_AGENT_STAGE_POLISH.md, step 2, Zed's rule). What
/// the agent has said is the truth; what's on screen is a prefix of it that catches up a share of
/// the gap each frame, so text arriving in network-sized lumps reads as an even flow. A steady
/// stream is shown about `horizon` behind; a burst drains with that time constant.
///
/// Offsets are UTF-8 bytes, which a native string counts and indexes in constant time; the
/// shown prefix always ends on a character boundary.
struct StreamPacer {
    /// Each frame reveals `pending × frame / horizon` (at least a character): the screen runs
    /// about this far behind a steady stream, whatever its speed. 100 ms, the owner's pick over
    /// 200 ms after trying both (StreamProbe, steady stream: first glyph p50 56 ms against 110 ms).
    static let horizon: TimeInterval = 0.1

    /// Everything received so far.
    private(set) var received = ""
    /// How much of it is on screen.
    private(set) var shown = 0

    init(showing text: String = "") {
        received = text
        shown = text.utf8.count
    }

    var isCaughtUp: Bool { shown >= received.utf8.count }

    /// What's on screen.
    var visible: String {
        isCaughtUp ? received : String(decoding: received.utf8.prefix(shown), as: UTF8.self)
    }

    /// The agent's text so far. It normally only grows; if it was rewritten shorter, the screen
    /// keeps no more of it than there is.
    mutating func receive(_ text: String) {
        received = text
        shown = Self.boundary(in: text, atOrBefore: min(shown, text.utf8.count))
    }

    /// One frame of `elapsed` seconds. True if more is shown.
    @discardableResult
    mutating func advance(by elapsed: TimeInterval) -> Bool {
        let total = received.utf8.count
        guard shown < total else { return false }
        let pending = total - shown
        let step = max(1, Int((Double(pending) * elapsed / Self.horizon).rounded(.up)))
        shown = Self.boundary(in: received, atOrAfter: min(total, shown + step))
        return true
    }

    /// Everything at once: something structural (a tool call, the turn's end) follows the text.
    mutating func revealAll() { shown = received.utf8.count }

    /// The nearest character boundary at or after a byte offset.
    private static func boundary(in text: String, atOrAfter offset: Int) -> Int {
        let utf8 = text.utf8
        var index = utf8.index(utf8.startIndex, offsetBy: offset)
        while index < utf8.endIndex, index.samePosition(in: text) == nil { index = utf8.index(after: index) }
        return utf8.distance(from: utf8.startIndex, to: index)
    }

    /// The nearest character boundary at or before a byte offset.
    private static func boundary(in text: String, atOrBefore offset: Int) -> Int {
        let utf8 = text.utf8
        var index = utf8.index(utf8.startIndex, offsetBy: offset)
        while index > utf8.startIndex, index.samePosition(in: text) == nil { index = utf8.index(before: index) }
        return utf8.distance(from: utf8.startIndex, to: index)
    }
}
