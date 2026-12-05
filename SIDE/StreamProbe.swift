import Foundation
import QuartzCore

/// A recorder for how a streamed reply reaches the screen (SIDE_RFC_AGENT_STAGE_POLISH.md, step
/// 2's "not measured"). On only with SIDE_STREAM_PROBE=1 (or under UI testing): off, its calls
/// cost a branch.
///
/// - Arrival: a chunk's text reaching the main thread (the harness's `.updated`), with the
///   reply's length then (UTF-8 bytes). The pipe and the hop to the main thread before it aren't
///   in it.
/// - Frame: each reveal frame, with what's shown, when it's due on the display (the display
///   link's `targetTimestamp`), and how long the frame's work took.
///
/// From them: how long a chunk waits for its first characters to be on screen, and for all of
/// them (that one includes the pacing, ~200 ms by design); and frames dropped while streaming.
@MainActor
final class StreamProbe {
    static let shared = StreamProbe()

    let isOn: Bool
    private(set) var arrivals: [(time: CFTimeInterval, bytes: Int)] = []
    /// `continued`: the frame before it was this loop's too. The loop stops once a reply is all
    /// shown and starts again with the next chunk; the gap between isn't a dropped frame.
    private(set) var frames: [(time: CFTimeInterval, target: CFTimeInterval, interval: CFTimeInterval, shown: Int, work: CFTimeInterval, continued: Bool)] = []

    init(isOn: Bool = ProcessInfo.processInfo.environment["SIDE_STREAM_PROBE"] == "1"
                       || UserDefaults.standard.bool(forKey: "SideUITesting")) {
        self.isOn = isOn
    }

    /// The streaming bubble each frame, in the window: its top (from the window's top) and
    /// height, and the transcript's scroll position.
    private(set) var bubble: [(time: CFTimeInterval, top: CGFloat, height: CGFloat, scroll: CGFloat)] = []

    func reset() {
        arrivals = []
        frames = []
        bubble = []
    }

    func bubble(time: CFTimeInterval, top: CGFloat, height: CGFloat, scroll: CGFloat) {
        guard isOn else { return }
        bubble.append((time, top, height, scroll))
    }

    /// How the bubble moved, frame to frame: moves down (its top lower on screen) and up, and
    /// shrinks, each with the largest; and up-then-down reversals within a fifth of a second
    /// (what reads as jumping).
    var motion: String {
        var down = 0, up = 0, shrink = 0, reversals = 0
        var maxDown: CGFloat = 0, maxUp: CGFloat = 0, maxShrink: CGFloat = 0
        var lastMove: (time: CFTimeInterval, sign: Int)?
        for (a, b) in zip(bubble, bubble.dropFirst()) {
            let dy = b.top - a.top
            if dy > 0.5 { down += 1; maxDown = max(maxDown, dy) }
            if dy < -0.5 { up += 1; maxUp = max(maxUp, -dy) }
            if b.height < a.height - 0.5 { shrink += 1; maxShrink = max(maxShrink, a.height - b.height) }
            let sign = dy > 0.5 ? 1 : dy < -0.5 ? -1 : 0
            if sign != 0 {
                if let last = lastMove, last.sign == -sign, b.time - last.time < 0.2 { reversals += 1 }
                lastMove = (b.time, sign)
            }
        }
        return "bubble frames \(bubble.count): down \(down) (max \(Int(maxDown)) pt), up \(up) (max \(Int(maxUp)) pt), shrank \(shrink) (max \(Int(maxShrink)) pt), reversals \(reversals)"
    }

    func arrived(bytes: Int, at time: CFTimeInterval = CACurrentMediaTime()) {
        guard isOn else { return }
        // A re-sent update with nothing new isn't an arrival.
        if let last = arrivals.last, last.bytes >= bytes { return }
        arrivals.append((time, bytes))
    }

    func frame(time: CFTimeInterval, target: CFTimeInterval, interval: CFTimeInterval, shown: Int, work: CFTimeInterval, continued: Bool) {
        guard isOn else { return }
        frames.append((time, target, interval, shown, work, continued))
    }

    struct Report: Equatable {
        var chunks = 0
        /// Arrival to the first frame showing any of it, on the display: p50, p95, max (ms).
        var firstGlyph: (p50: Double, p95: Double, max: Double) = (0, 0, 0)
        /// Arrival to the frame showing all of it (pacing included).
        var allShown: (p50: Double, p95: Double, max: Double) = (0, 0, 0)
        /// First glyph for chunks that arrived with everything before them on screen: the
        /// pipeline alone, no text ahead of them in the reveal.
        var fromCaughtUp: (count: Int, p50: Double, p95: Double, max: Double) = (0, 0, 0, 0)
        var frames = 0
        /// Frames whose gap to the one before was over 1.5 refreshes.
        var dropped = 0
        /// The frame's own work (ms): p50, p95, max.
        var work: (p50: Double, p95: Double, max: Double) = (0, 0, 0)

        static func == (a: Report, b: Report) -> Bool { a.chunks == b.chunks && a.frames == b.frames && a.dropped == b.dropped }
    }

    func report() -> Report {
        var report = Report()
        var first: [Double] = [], all: [Double] = [], caughtUp: [Double] = []
        var previousBytes = 0
        for arrival in arrivals {
            defer { previousBytes = arrival.bytes }
            // The frames that ran after it arrived.
            let after = frames.filter { $0.time >= arrival.time }
            guard let progress = after.first(where: { $0.shown > previousBytes }),
                  let complete = after.first(where: { $0.shown >= arrival.bytes }) else { continue }
            first.append((progress.target - arrival.time) * 1000)
            let shownThen = frames.last(where: { $0.time < arrival.time })?.shown ?? 0
            if shownThen >= previousBytes { caughtUp.append((progress.target - arrival.time) * 1000) }
            all.append((complete.target - arrival.time) * 1000)
        }
        report.chunks = first.count
        report.firstGlyph = Self.spread(first)
        report.allShown = Self.spread(all)
        let spread = Self.spread(caughtUp)
        report.fromCaughtUp = (caughtUp.count, spread.p50, spread.p95, spread.max)
        report.frames = frames.count
        for index in frames.indices.dropFirst() where frames[index].continued && frames[index].interval > 0 {
            if frames[index].time - frames[index - 1].time > frames[index].interval * 1.5 { report.dropped += 1 }
        }
        report.work = Self.spread(frames.map { $0.work * 1000 })
        return report
    }

    static func spread(_ values: [Double]) -> (p50: Double, p95: Double, max: Double) {
        guard !values.isEmpty else { return (0, 0, 0) }
        let sorted = values.sorted()
        func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))] }
        return (at(0.5), at(0.95), sorted.last!)
    }

    var summary: String {
        let r = report()
        func ms(_ s: (p50: Double, p95: Double, max: Double)) -> String { String(format: "p50 %.1f  p95 %.1f  max %.1f ms", s.p50, s.p95, s.max) }
        return """
        chunks \(r.chunks)
        first glyph on screen  \(ms(r.firstGlyph))
        all of it on screen    \(ms(r.allShown))
        from caught up (\(r.fromCaughtUp.count))     \(ms((r.fromCaughtUp.p50, r.fromCaughtUp.p95, r.fromCaughtUp.max)))
        frames \(r.frames), dropped \(r.dropped)
        frame work             \(ms(r.work))
        \(motion)
        """
    }
}
