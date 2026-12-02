import Foundation

/// Which version of an agent's npm package is installed, and whether a newer one is out. An
/// adapter lists the models it knew when it was installed, so an old one hides new models: Claude
/// Code's 0.81.1 offered no Fable 5.2, Sonnet 5.5 or Haiku 5.5 (the owner, 2026-12-02). Side says
/// so and gives the command; it never installs anything itself.
public enum AdapterVersion {
    /// The npm package of each built-in agent that's installed from npm.
    public static func package(forAgent id: String) -> String? {
        ["claude-code": "@agentclientprotocol/claude-agent-acp", "codex": "@agentclientprotocol/codex-acp",
         "gemini": "@google/gemini-cli", "pi": "pi-acp"][id]
    }

    /// The command that updates it.
    public static func updateCommand(package: String) -> String { "npm install -g \(package)@latest" }

    /// The version in `package`'s package.json, found by walking up from the executable's real
    /// path (npm links `bin/<name>` to a file inside the package).
    public static func installed(package: String, executable: URL) -> String? {
        var directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<6 {
            let manifest = directory.appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: manifest),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["name"] as? String == package {
                return json["version"] as? String
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    /// `https://registry.npmjs.org/<package>/latest`'s version.
    public static func latest(fromRegistry data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? String
    }

    public static func registryURL(package: String) -> URL? {
        URL(string: "https://registry.npmjs.org/\(package.replacingOccurrences(of: "/", with: "%2F"))/latest")
    }

    /// By number, part by part; a pre-release is older than its release.
    public static func isOlder(_ installed: String, than latest: String) -> Bool {
        func parts(_ version: String) -> (numbers: [Int], pre: Bool) {
            let main = version.split(separator: "-", maxSplits: 1)
            return (main[0].split(separator: ".").map { Int($0) ?? 0 }, main.count > 1)
        }
        let a = parts(installed), b = parts(latest)
        for index in 0..<max(a.numbers.count, b.numbers.count) {
            let x = index < a.numbers.count ? a.numbers[index] : 0, y = index < b.numbers.count ? b.numbers[index] : 0
            if x != y { return x < y }
        }
        return a.pre && !b.pre
    }
}
