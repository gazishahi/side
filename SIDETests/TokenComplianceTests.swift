import XCTest
@testable import Side
@testable import SideAgents

/// Direction 02 §2 acceptance, enforced at test time rather than by a checklist nobody reruns.
final class TokenComplianceTests: XCTestCase {
    private var tokenFile: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("SIDE/DesignSystem.swift")
    }

    private var sourceFiles: [URL] {
        SourceTree.swiftFiles.filter { $0.lastPathComponent != "DesignSystem.swift" }
    }

    private func offenders(matching pattern: String, excludingLinesContaining exclusion: String? = nil) throws -> [String] {
        let regex = try NSRegularExpression(pattern: pattern)
        var found: [String] = []
        for file in sourceFiles {
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                if let exclusion, line.contains(exclusion) { continue }
                if regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    found.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        return found
    }

    func testTheTokenFileIsTheOnlyHomeForLiteralsBordersAndMotion() throws {
        // Direction 02 §2: colour, radius, and type sizes come from the token file; §2.1 gives
        // hierarchy from tone, so hairlines separate rows and never enclose them (the Working
        // ring on DS.StatusDot is the one border, and it lives in the token file); a raw
        // `context.duration = 0.2` is an animation Reduce Motion cannot turn off, so every
        // duration goes through the motion helper and Reduce Motion is consulted in exactly one
        // place; and the per-stage palettes are gone.
        let rules: [(rule: String, pattern: String, exclusion: String?)] = [
            ("no colour literals outside the token file", #"NSColor\(white:"#, nil),
            ("no radius literals outside the token file", #"cornerRadius = [0-9]"#, nil),
            ("no font sizes outside the token file", #"ofSize:"#, "pointSize"),
            ("Reduce Motion is consulted only in the token file", "accessibilityDisplayShouldReduceMotion", nil),
            ("every animation duration goes through the motion helper", #"context\.duration = 0\."#, nil),
            ("the old single curve and its durations are gone (Direction 03 step 4)", #"Motion\.duration\(|Motion\.curve\b"#, nil),
            ("every timing function goes through the motion helper", #"timingFunction = CAMediaTimingFunction\("#, "easeInEaseOut"),
            ("nothing is enclosed by a border (borderWidth)", #"borderWidth = 1"#, nil),
            ("nothing is enclosed by a border (bindLayerBorder)", #"bindLayerBorder\("#, nil),
            ("the per-stage palettes are gone", "TracksPalette|ReviewPalette", nil),
        ]
        for rule in rules {
            XCTAssertEqual(try offenders(matching: rule.pattern, excludingLinesContaining: rule.exclusion), [], rule.rule)
        }

        let tokens = try String(contentsOf: tokenFile, encoding: .utf8)
        XCTAssertEqual(
            tokens.components(separatedBy: "accessibilityDisplayShouldReduceMotion").count - 1, 1,
            "Reduce Motion is consulted in exactly one place in the token file"
        )
    }

    /// Direction 03 §2.2: an `animator()` change outside an animation group runs at AppKit's
    /// implicit 0.25 s, on no curve, past Reduce Motion. Every one sits inside
    /// `DS.Motion.animate`, `DS.Motion.fade` or a `runAnimationGroup` whose timing comes from
    /// `DS.Motion`, within the few lines above it.
    func testEveryAnimatorChangeRunsInsideAMotionGroup() throws {
        var bare: [String] = []
        for file in sourceFiles {
            var lastGroup = Int.min / 2
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                if line.contains("runAnimationGroup") || line.contains("Motion.animate(") || line.contains("Motion.fade") { lastGroup = index }
                if line.contains(".animator()"), index - lastGroup > 12 { bare.append("\(file.lastPathComponent):\(index + 1)") }
            }
        }
        XCTAssertEqual(bare, [])
    }

    func testTheSpringsOvershootALittleAndFadesNever() {
        // Direction 03 §2.2: fluid and a little springy, as the owner asked (2026-10-30).
        for spring in [DS.Motion.snappy, DS.Motion.smooth] {
            XCTAssertLessThan(spring.damping, 0.85, "below 0.85 a spring visibly settles")
            XCTAssertGreaterThan(spring.damping, 0.7, "but never wobbles")
            var points = [Float](repeating: 0, count: 2)
            spring.curve.getControlPoint(at: 1, values: &points)
            XCTAssertGreaterThan(points[1], 1, "the curve overshoots, as the spring does")
        }
        XCTAssertGreaterThan(DS.Motion.smooth.response, DS.Motion.snappy.response)
        let settle = DS.Motion.spring(DS.Motion.snappy, keyPath: "position.x", velocity: 800, distance: 200)
        XCTAssertEqual(settle.initialVelocity, 4, accuracy: 0.001, "a flick's speed carries into the settle")
    }

    @MainActor
    func testEveryStatusDotIsOneSizeAndQuietIsAStillRing() {
        for state: DS.StatusState in [.needsYou, .working, .verified, .failed, .idle] {
            XCTAssertEqual(DS.StatusDot(state: state).fittingSize, NSSize(width: 6, height: 6))
        }
        let quiet = DS.StatusDot(state: .idle)
        XCTAssertEqual(quiet.layer?.borderWidth, 1.5)
        XCTAssertNil(quiet.layer?.backgroundColor, "a ring, not a grey fill")
        XCTAssertNil(quiet.layer?.animation(forKey: "breathe"), "still: only Working moves")
        quiet.state = .failed
        XCTAssertEqual(quiet.layer?.borderWidth, 0)
        DS.LayerBindings.reapplyAll()
        quiet.state = .idle
        DS.LayerBindings.reapplyAll()
        XCTAssertNil(quiet.layer?.backgroundColor, "the fill's binding went with it")
        XCTAssertEqual(DS.StatusState.verified.name, "Ready for review")
    }

    /// Direction 03 §3: a dot means an agent's or a process's state, in one word and one look.
    /// New output is a mark with no status colour; a status label's word is caption-sized; no tab,
    /// row or explorer entry draws a status colour of its own.
    @MainActor
    func testStatusSpeaksOneVocabulary() throws {
        XCTAssertEqual(DS.StatusState.unread.color, .secondaryLabelColor, "new output is a mark, not a state")
        let label = DS.StatusLabel(state: .needsYou)
        XCTAssertEqual(label.label.font?.pointSize, DS.Text.caption().pointSize)
        XCTAssertEqual(label.label.stringValue, "Needs you")
        for state: DS.StatusState in [.needsYou, .working, .verified, .failed, .idle] {
            XCTAssertFalse(state.name.isEmpty)
        }
        // Status colours are the status dot's alone.
        let drawers = ["TabStrip.swift", "FileExplorer.swift"]
        for file in sourceFiles where drawers.contains(file.lastPathComponent) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for token in ["statusWorking", "statusNeedsYou", "statusVerified", "statusFailed"] {
                XCTAssertFalse(text.contains("DS.Color.\(token)"), "\(file.lastPathComponent) draws \(token) itself")
            }
        }
    }

    func testStatusStateMapsActivityWithoutLosingFailure() {
        XCTAssertEqual(DS.StatusState(.failed), .failed)
        XCTAssertEqual(DS.StatusState(.needsYou), .needsYou)
        XCTAssertEqual(DS.StatusState(.working), .working)
        XCTAssertEqual(DS.StatusState(.none), .idle)
    }

    @MainActor
    func testTheStatusDotIsAnAccessibleImageNamedForItsState() {
        let dot = DS.StatusDot(state: .needsYou)
        XCTAssertTrue(dot.isAccessibilityElement())
        XCTAssertEqual(dot.accessibilityRole(), .image)
        XCTAssertEqual(dot.accessibilityLabel(), "Needs you")
        dot.state = .working
        XCTAssertEqual(dot.accessibilityLabel(), "Working")
        // Working is an open arc that turns, not a fill and not a breathing ring.
        let arc = dot.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first
        XCTAssertNotNil(arc, "working is an arc")
        XCTAssertLessThan(arc?.strokeEnd ?? 1, 1, "an open arc, not a whole ring")
        XCTAssertNil(dot.layer?.animation(forKey: "breathe"))
        dot.state = .verified
        // Finishing plays the arc out first (Resolve, 2026-12-01), then it's the dot.
        let deadline = Date().addingTimeInterval(3)
        while dot.phaseForTesting != "dot", Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertNil(dot.layer?.sublayers?.first { $0 is CAShapeLayer }, "a finished dot is filled, with no arc left over")
    }

    /// 2026-12-01, the owner: the working spinner was a 6 pt smudge. Working is now an arc that
    /// turns and breathes, a little larger than the dots and centred where the dot sits (so rows
    /// don't move); finishing plays it out: the ring closes, a check draws, then the finished dot.
    /// Under Reduce Motion it holds still and simply changes.
    @MainActor
    func testWorkingResolvesIntoACheckWhenItFinishes() {
        let saved = DS.StatusDot.reducesMotion
        defer { DS.StatusDot.reducesMotion = saved }
        DS.StatusDot.reducesMotion = { false }
        let dot = DS.StatusDot(state: .working)
        XCTAssertEqual(dot.fittingSize, NSSize(width: 6, height: 6), "its place in a row stays the dot's")
        XCTAssertEqual(dot.phaseForTesting, "spinning")
        XCTAssertGreaterThan(dot.spinnerSizeForTesting, 6, "larger than a dot, to read as an arc")
        dot.state = .verified
        XCTAssertEqual(dot.phaseForTesting, "resolving")
        let deadline = Date().addingTimeInterval(3)
        while dot.phaseForTesting != "dot", Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(dot.phaseForTesting, "dot", "then the finished dot")

        DS.StatusDot.reducesMotion = { true }
        let still = DS.StatusDot(state: .working)
        XCTAssertEqual(still.phaseForTesting, "still")
        still.state = .verified
        XCTAssertEqual(still.phaseForTesting, "dot", "no play-out under Reduce Motion")
        let failing = DS.StatusDot(state: .working)
        DS.StatusDot.reducesMotion = { false }
        failing.state = .failed
        XCTAssertEqual(failing.phaseForTesting, "dot", "only finishing resolves into a check")
    }
}

