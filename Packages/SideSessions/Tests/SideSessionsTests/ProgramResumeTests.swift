import Foundation
@testable import SideSessionsKit
import XCTest

/// OSC 7577's rules (revision 0.5), as the keeper checks a report.
final class ProgramResumeTests: XCTestCase {
    private let token = "dummy-token-replace-me"
    private let now = 1_795_543_200

    private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    /// A report's body, signed with `token`.
    private func signed(_ body: String, token: String? = nil) -> [UInt8] {
        Array("\(body):mac=\(SHA256.hex(Array("\(body):\(token ?? self.token)".utf8)))".utf8)
    }

    private func evaluate(_ body: [UInt8], last: Int? = nil) -> ProgramResume.Report {
        ProgramResume.evaluate(body, token: token, now: now, lastAccepted: { _ in last })
    }

    func testSHA256() {
        XCTAssertEqual(SHA256.hex([]), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Array("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Two blocks.
        XCTAssertEqual(SHA256.hex(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(SHA256.hex(Array(repeating: 0x61, count: 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testASignedReportIsAcceptedAsReported() {
        let body = "pid=74877:time=\(now):argv=\(b64("nvim")),\(b64("-S")),\(b64("/home/user/.local/state/nvim/s.vim")):cwd=\(b64("/home/user/src"))"
        XCTAssertEqual(evaluate(signed(body)), .resume(owner: 74877, time: now, argv: ["nvim", "-S", "/home/user/.local/state/nvim/s.vim"], cwd: "/home/user/src"))
        XCTAssertEqual(evaluate(signed("pid=74877:time=\(now):clear=1")), .clear(owner: 74877, time: now))
        // Padding optional; empty arguments allowed after the first; unknown keys ignored.
        XCTAssertEqual(evaluate(signed("pid=1:time=\(now):argv=bGVzcw,:extra=x")), .resume(owner: 1, time: now, argv: ["less", ""], cwd: nil))
        XCTAssertEqual(evaluate(signed("pid=1:time=\(now):need=argv,cwd:argv=\(b64("top"))")), .resume(owner: 1, time: now, argv: ["top"], cwd: nil))
    }

    func testWhatFailsTheMacOrTheTimeIsIgnored() {
        let body = "pid=7:time=\(now):argv=\(b64("vim"))"
        XCTAssertEqual(evaluate(signed(body, token: "another-token-entirely")), .ignored, "wrong token")
        XCTAssertEqual(evaluate(Array(body.utf8)), .ignored, "no mac")
        let mac = SHA256.hex(Array("\(body):\(token)".utf8))
        XCTAssertEqual(evaluate(Array("pid=7:mac=\(mac):time=\(now):argv=\(b64("vim"))".utf8)), .ignored, "mac not last")
        XCTAssertEqual(evaluate(Array("\(body):mac=\(mac.uppercased())".utf8)), .ignored, "mac in capitals")
        XCTAssertEqual(evaluate(signed("pid=7:time=\(now - 61):argv=\(b64("vim"))")), .ignored, "stale")
        XCTAssertEqual(evaluate(signed("pid=7:time=\(now + 61):argv=\(b64("vim"))")), .ignored, "from the future")
        XCTAssertEqual(evaluate(signed("pid=7:argv=\(b64("vim"))")), .ignored, "no time")
        XCTAssertEqual(evaluate(signed("pid=7:time=99999999999999999999999:argv=\(b64("vim"))")), .ignored, "time too large")
        XCTAssertEqual(evaluate(signed(body), last: now + 1), .ignored, "earlier than the owner's last")
        XCTAssertEqual(evaluate(Array("?".utf8)), .ignored)
    }

    func testASignedReportThatBreaksARuleIsRejected() {
        let rejected = ProgramResume.Report.rejected(owner: 7)
        let cases = [
            "pid=7:time=\(now):argv=\(b64("./run.sh"))",                       // relative program
            "pid=7:time=\(now):argv=\(b64("-c"))",                             // an option first
            "pid=7:time=\(now):argv=",                                         // no program
            "pid=7:time=\(now):argv=\(b64("vim")):clear=1",                    // both
            "pid=7:time=\(now)",                                               // neither
            "pid=7:time=\(now):clear=2",
            "pid=7:time=\(now):argv=\(b64("vim")):cwd=\(b64("project"))",      // relative cwd
            "pid=7:time=\(now):need=argv,env:argv=\(b64("vim"))",              // a key it doesn't know
            "pid=7:time=\(now):argv=\(b64("vim")):argv=\(b64("vi"))",          // repeated
            "pid=7:time=\(now):argv=\(b64("vim"))!",                           // a value outside its set
            "pid=7:time=\(now):argv=\(b64("vim")):Bad=1",                      // a key outside [a-z]
            "pid=7:time=\(now):argv=Zg=",                                      // wrong padding
            "pid=7:time=\(now):argv=\(b64("vim")),\(b64("a\nb"))",             // a control character
            "pid=7:time=\(now):argv=\(b64("vim")),\(b64("a\u{9b}b"))",         // a C1 control
            "pid=7:time=\(now):argv=\(b64("vim")):nonsense",
        ]
        for body in cases { XCTAssertEqual(evaluate(signed(body)), rejected, body) }
        XCTAssertEqual(evaluate(signed("time=\(now):argv=\(b64("vim"))")), .rejected(owner: nil), "no pid")
    }

    func testTheOutermostProgramsRecordIsChosen() {
        func record(_ owner: Int32, depth: Int, time: Int) -> ProgramResumeRecord {
            ProgramResumeRecord(owner: owner, ownerStart: 1, depth: depth, time: time, argv: ["p\(owner)"], directory: nil, directoryReported: false)
        }
        XCTAssertNil(ProgramResumeRecord.chosen([]))
        XCTAssertEqual(ProgramResumeRecord.chosen([record(3, depth: 2, time: 9), record(2, depth: 1, time: 1), record(4, depth: 1, time: 5)])?.owner, 4)
    }

    func testReportsAreFoundAcrossReadsAndAmongOtherOutput() {
        let report = "\u{1b}]7577;pid=1:time=2:mac=ab\u{07}"
        let stream = Array("hello \u{1b}[1mbold\u{1b}[0m \u{1b}]7501;state=working\u{07}\(report) \u{1b}]7577;a=b\u{1b}\\ \u{1b}\u{1b}]7577;cut\u{1b}x \u{1b}]7577;x\ny\u{07}".utf8)
        let expected = ["pid=1:time=2:mac=ab", "a=b"]
        for split in 0...stream.count {
            var scanner = ProgramResumeScanner()
            var found: [String] = []
            for part in [stream[..<split], stream[split...]] {
                Array(part).withUnsafeBytes { scanner.scan($0) { found.append(String(decoding: $0, as: UTF8.self)) } }
            }
            XCTAssertEqual(found, expected, "split at \(split)")
        }
        var scanner = ProgramResumeScanner()
        var found = 0
        let long = Array("\u{1b}]7577;\(String(repeating: "a", count: ProgramResumeScanner.limit + 1))\u{07}".utf8)
        long.withUnsafeBytes { scanner.scan($0) { _ in found += 1 } }
        XCTAssertEqual(found, 0, "too long to be a report")
    }
}
