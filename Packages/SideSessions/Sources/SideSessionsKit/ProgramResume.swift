#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#else
import Glibc
#endif
import Foundation

// The Program Resume Protocol (OSC 7577, revision 0.5, superlogical.com/rex/docs/build/program-resume):
// a program tells its terminal how to start it again after a restart. The keeper is the terminal
// here: it gives each session a secret token (`OSC7577_TOKEN`), finds the reports in the output,
// checks them, and keeps the records in the session's record; after a restart Side runs the chosen
// one in the new shell (the owner, 2026-12-03: run, not offered, since only a program holding the
// token can report; docs/adr/0002-program-resume-runs-reported-commands.md).

/// What a program reported: the command that brings it back.
public struct ProgramResumeRecord: Codable, Sendable, Equatable {
    /// The program the command brings back (the report's `pid`).
    public var owner: Int32
    /// When the owner started, as the kernel has it, so a reused PID isn't taken for it.
    public var ownerStart: UInt64
    /// How far below the session's first process the owner is: 0 for the shell. A report from an
    /// ancestor wins over a descendant's (the spec's choice).
    public var depth: Int
    /// The report's time, seconds since 1970.
    public var time: Int
    /// The program first, a bare name (looked up on PATH when resumed) or an absolute path.
    public var argv: [String]
    /// Where to run it: the report's `cwd`, else the owner's directory when it reported.
    public var directory: String?
    /// The directory came from the report: if it's gone, the program isn't resumed.
    public var directoryReported: Bool

    public init(owner: Int32, ownerStart: UInt64, depth: Int, time: Int, argv: [String], directory: String?, directoryReported: Bool) {
        self.owner = owner
        self.ownerStart = ownerStart
        self.depth = depth
        self.time = time
        self.argv = argv
        self.directory = directory
        self.directoryReported = directoryReported
    }

    /// Of a session's records, the one to resume: the outermost program's, the latest of those.
    public static func chosen(_ records: [ProgramResumeRecord]) -> ProgramResumeRecord? {
        records.min { ($0.depth, -$0.time) < ($1.depth, -$1.time) }
    }
}

/// What `--resume` reads (`SessionPaths.resume`): written by Side, read once and deleted.
public struct ProgramResumeLaunch: Codable, Sendable, Equatable {
    public var argv: [String]
    public var directory: String?
    public var directoryRequired: Bool

    public init(_ record: ProgramResumeRecord) {
        argv = record.argv
        directory = record.directory
        directoryRequired = record.directoryReported
    }
}

public enum ProgramResume {
    public static let tokenVariable = "OSC7577_TOKEN"
    /// Reports further from the keeper's clock than this are ignored (the spec's SHOULD).
    public static let window = 60

    /// 32 characters of `[A-Za-z0-9_-]`, 192 bits, from the system's secure generator.
    public static func newToken() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        var generator = SystemRandomNumberGenerator()
        return String((0..<32).map { _ in alphabet[Int(generator.next(upperBound: UInt(alphabet.count)))] })
    }

    public enum Report: Equatable {
        /// No effect: the mac or the time is wrong, or it isn't a report at all.
        case ignored
        /// Signed and on time, but refused: the owner's records go (its command has changed).
        case rejected(owner: Int32?)
        case resume(owner: Int32, time: Int, argv: [String], cwd: String?)
        case clear(owner: Int32, time: Int)
    }

    static let known: Set<String> = ["pid", "time", "mac", "argv", "cwd", "clear", "need"]

    /// One report's body (between `OSC 7577 ;` and ST), checked as the spec says: mac and time
    /// first, then everything else strictly. `lastAccepted`: the time of the owner's last
    /// accepted report, if any.
    public static func evaluate(_ body: [UInt8], token: String, now: Int, lastAccepted: (Int32) -> Int?) -> Report {
        // `…:mac=` and 64 lowercase hex digits, last.
        let macLength = 64, suffix = Array(":mac=".utf8)
        guard body.count > suffix.count + macLength else { return .ignored }
        let signedEnd = body.count - macLength - suffix.count
        guard Array(body[signedEnd..<(signedEnd + suffix.count)]) == suffix else { return .ignored }
        let mac = body[(signedEnd + suffix.count)...]
        guard mac.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else { return .ignored }
        let signed = Array(body[..<signedEnd])
        guard SHA256.hex(signed + Array(":".utf8) + Array(token.utf8)) == String(decoding: mac, as: UTF8.self) else { return .ignored }

        // Pairs, strictly: anything off is a rejection, once the time is known to be good.
        var pairs: [String: String] = [:]
        var malformed = false
        for pair in String(decoding: signed, as: UTF8.self).split(separator: ":", omittingEmptySubsequences: false) {
            guard let equals = pair.firstIndex(of: "=") else { malformed = true; continue }
            let key = String(pair[..<equals]), value = String(pair[pair.index(after: equals)...])
            guard !key.isEmpty, key.utf8.allSatisfy({ (0x61...0x7a).contains($0) }),
                  value.utf8.allSatisfy(isValueByte), pairs[key] == nil, key != "mac" else { malformed = true; continue }
            pairs[key] = value
        }
        guard let timeText = pairs["time"], isNumber(timeText), let time = Int(timeText), abs(now - time) <= window else { return .ignored }
        guard let pidText = pairs["pid"], isNumber(pidText), let owner = Int32(pidText) else { return .rejected(owner: nil) }
        if let last = lastAccepted(owner), time < last { return .ignored }
        guard !malformed else { return .rejected(owner: owner) }

        if let need = pairs["need"] {
            let names = need.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard names.allSatisfy({ known.contains($0) }) else { return .rejected(owner: owner) }
        }
        switch (pairs["argv"], pairs["clear"]) {
        case (nil, "1"?):
            return .clear(owner: owner, time: time)
        case (let argvText?, nil):
            var argv: [String] = []
            for element in argvText.split(separator: ",", omittingEmptySubsequences: false) {
                guard let text = decoded(element) else { return .rejected(owner: owner) }
                argv.append(text)
            }
            guard let program = argv.first, !program.isEmpty, !program.hasPrefix("-"),
                  program.hasPrefix("/") || !program.contains("/") else { return .rejected(owner: owner) }
            var cwd: String?
            if let cwdText = pairs["cwd"] {
                guard let path = decoded(Substring(cwdText)), path.hasPrefix("/") else { return .rejected(owner: owner) }
                cwd = path
            }
            return .resume(owner: owner, time: time, argv: argv, cwd: cwd)
        default:
            return .rejected(owner: owner)
        }
    }

    /// `[A-Za-z0-9_.,+/=-]`
    static func isValueByte(_ byte: UInt8) -> Bool {
        (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte) || (0x30...0x39).contains(byte) || Array("_.,+/=-".utf8).contains(byte)
    }

    /// `[1-9][0-9]*`
    static func isNumber(_ text: String) -> Bool {
        guard let first = text.utf8.first, (0x31...0x39).contains(first) else { return false }
        return text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// Standard base64 of UTF-8, padding optional but right when there; no control characters.
    static func decoded(_ element: Substring) -> String? {
        var text = String(element)
        if text.contains("=") {
            guard text.count % 4 == 0 else { return nil }
        } else {
            text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        }
        guard let data = Data(base64Encoded: text), let string = String(data: data, encoding: .utf8) else { return nil }
        guard !string.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7f...0x9f).contains($0.value) }) else { return nil }
        return string
    }
}

/// Finds OSC 7577 reports in a terminal's output, across reads. Cheap on everything else: between
/// reports it only looks for ESC.
public struct ProgramResumeScanner {
    /// ESC ] 7 5 7 7 ;
    static let introducer: [UInt8] = [0x1b, 0x5d, 0x37, 0x35, 0x37, 0x37, 0x3b]
    /// Longer reports are ignored (the spec's minimum is 2048 bytes in all).
    public static let limit = 8192

    private var matched = 0
    private var body: [UInt8]?
    private var escaped = false

    public init() {}

    /// Calls `found` with each whole report's body.
    public mutating func scan(_ bytes: UnsafeRawBufferPointer, found: ([UInt8]) -> Void) {
        guard let base = bytes.baseAddress else { return }
        var index = 0
        while index < bytes.count {
            if body == nil, matched == 0 {
                guard let hit = memchr(base + index, 0x1b, bytes.count - index) else { return }
                index = UnsafeRawPointer(hit) - base
            }
            let byte = bytes[index]
            index += 1
            if body != nil {
                if escaped {
                    escaped = false
                    if byte == 0x5c { found(body!); body = nil; continue }
                    // Not ST: the report was cut short, and this ESC may begin another.
                    body = nil
                    matched = 1
                    index -= 1
                    continue
                }
                switch byte {
                case 0x07: found(body!); body = nil
                case 0x1b: escaped = true
                case 0x20..<0x7f where body!.count < Self.limit: body!.append(byte)
                default: body = nil // a control character, or too long: not a report
                }
                continue
            }
            if byte == Self.introducer[matched] {
                matched += 1
                if matched == Self.introducer.count { matched = 0; body = [] }
            } else {
                matched = byte == 0x1b ? 1 : 0
            }
        }
    }
}

/// SHA-256 (FIPS 180-4), for the reports' mac: neither the static Linux keeper nor
/// SideSessionsKit has CryptoKit.
public enum SHA256 {
    static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public static func hex(_ message: [UInt8]) -> String {
        digest(message).map { String(format: "%02x", $0) }.joined()
    }

    public static func digest(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var padded = message + [0x80]
        while padded.count % 64 != 56 { padded.append(0) }
        let bits = UInt64(message.count) &* 8
        for shift in stride(from: 56, through: 0, by: -8) { padded.append(UInt8(truncatingIfNeeded: bits >> UInt64(shift))) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for block in stride(from: 0, to: padded.count, by: 64) {
            for t in 0..<16 {
                let i = block + t * 4
                w[t] = UInt32(padded[i]) << 24 | UInt32(padded[i + 1]) << 16 | UInt32(padded[i + 2]) << 8 | UInt32(padded[i + 3])
            }
            for t in 16..<64 {
                let s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >> 3)
                let s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >> 10)
                w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for t in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let choice = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ choice &+ k[t] &+ w[t]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ majority
                (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d; h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }
        return h.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - $0 * 8)) } }
    }
}
