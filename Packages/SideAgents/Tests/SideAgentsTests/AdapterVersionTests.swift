import XCTest
@testable import SideAgents

/// An outdated adapter lists the models it knew when it was installed: Claude Code's 0.81.1
/// offered no Fable 5.2, Sonnet 5.5 or Haiku 5.5 while 0.114.0 was out (the owner, 2026-12-02).
final class AdapterVersionTests: XCTestCase {
    func testTheInstalledVersionIsThePackageAboveTheExecutablesRealPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("adapter-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("lib/node_modules/@agentclientprotocol/claude-agent-acp")
        try FileManager.default.createDirectory(at: package.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try #"{"name": "@agentclientprotocol/claude-agent-acp", "version": "0.81.1"}"#.write(to: package.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "".write(to: package.appendingPathComponent("dist/index.js"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let link = root.appendingPathComponent("bin/claude-agent-acp")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../lib/node_modules/@agentclientprotocol/claude-agent-acp/dist/index.js")
        XCTAssertEqual(AdapterVersion.installed(package: "@agentclientprotocol/claude-agent-acp", executable: link), "0.81.1")
        XCTAssertNil(AdapterVersion.installed(package: "@agentclientprotocol/codex-acp", executable: link), "another package's version isn't this one's")
    }

    func testVersionsCompareByNumberNotText() {
        XCTAssertTrue(AdapterVersion.isOlder("0.81.1", than: "0.114.0"))
        XCTAssertFalse(AdapterVersion.isOlder("0.114.0", than: "0.114.0"))
        XCTAssertFalse(AdapterVersion.isOlder("1.0.0", than: "0.999.9"))
        XCTAssertTrue(AdapterVersion.isOlder("2.0.0-beta.1", than: "2.0.0"))
    }

    func testTheLatestVersionIsReadFromTheRegistrysAnswer() {
        XCTAssertEqual(AdapterVersion.latest(fromRegistry: Data(#"{"name": "x", "version": "0.114.0"}"#.utf8)), "0.114.0")
        XCTAssertNil(AdapterVersion.latest(fromRegistry: Data("Not Found".utf8)))
    }

    func testOnlyAgentsInstalledFromNpmHaveAPackage() {
        XCTAssertEqual(AdapterVersion.package(forAgent: "claude-code"), "@agentclientprotocol/claude-agent-acp")
        XCTAssertNil(AdapterVersion.package(forAgent: "opencode"))
    }
}
