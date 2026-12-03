// swift-tools-version: 6.0
import Foundation
import PackageDescription

/// Side Sessions: terminals that outlive Side (docs/SIDE_RFC_SESSION_RESTORE.md). Each terminal is
/// owned by a keeper process, `SideSessionKeeper`, that holds its PTY and a headless libghostty-vt
/// terminal; `SideSessionsKit` is what Side and the keeper share: the wire format, the records and
/// the run directory, and the client side of a connection.
#if os(Linux)
/// A remote host's keeper (docs/adr/0001-remote-terminals-run-sides-keeper.md): the keeper and what
/// it shares with Side, nothing Side draws with. libghostty-vt comes from
/// scripts/build-ghostty-vt-linux.sh, as a static library under GhosttyVtLinux/ (git-ignored).
let linuxVt = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("GhosttyVtLinux").path
let package = Package(
    name: "SideSessions",
    products: [
        .library(name: "SideSessionsKit", targets: ["SideSessionsKit"]),
        .executable(name: "SideSessionKeeper", targets: ["SideSessionKeeper"]),
    ],
    targets: [
        .target(name: "SideSessionsKit", path: "Sources/SideSessionsKit"),
        .target(name: "CKeeperSpawn", path: "Sources/CKeeperSpawn", linkerSettings: [.linkedLibrary("util")]),
        .executableTarget(name: "SideSessionKeeper", dependencies: ["SideSessionsKit", "CKeeperSpawn", "GhosttyVt"],
                          path: "Sources/SideSessionKeeper",
                          swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Xcc", "-I\(linuxVt)/include"])],
                          linkerSettings: [.unsafeFlags(["-L\(linuxVt)/lib"])]),
        .systemLibrary(name: "GhosttyVt", path: "GhosttyVtLinux"),
    ],
    swiftLanguageModes: [.v6]
)
#else
let package = Package(
    name: "SideSessions",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SideSessionsKit", targets: ["SideSessionsKit"]),
        .library(name: "SideTerminal", targets: ["SideTerminal"]),
        .executable(name: "SideSessionKeeper", targets: ["SideSessionKeeper"]),
    ],
    targets: [
        .target(name: "SideSessionsKit", path: "Sources/SideSessionsKit"),
        // forkpty and exec in C: the child of a fork may only call async-signal-safe functions,
        // and a controlling terminal on macOS needs TIOCSCTTY, which posix_spawn can't do.
        .target(name: "CKeeperSpawn", path: "Sources/CKeeperSpawn"),
        .executableTarget(name: "SideSessionKeeper", dependencies: ["SideSessionsKit", "CKeeperSpawn", "GhosttyVt"],
                          path: "Sources/SideSessionKeeper",
                          // One thread, one kqueue loop: there is no concurrency to check.
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // The terminal emulator Side's Terminal draws (docs/SIDE_RFC_TERMINAL_ENGINE.md): libghostty-vt
        // wrapped, shared with the keeper later. Knows nothing about drawing.
        .target(name: "SideTerminal", dependencies: ["SideSessionsKit", "GhosttyVt", "CKeeperSpawn"], path: "Sources/SideTerminal"),
        // Built by scripts/build-ghostty-vt.sh from the pinned Ghostty commit; git-ignored.
        .binaryTarget(name: "GhosttyVt", path: "GhosttyVt.xcframework"),
        .testTarget(name: "SideTerminalTests", dependencies: ["SideTerminal", "SideSessionsKit"], path: "Tests/SideTerminalTests"),
        .testTarget(name: "SideSessionsTests", dependencies: ["SideSessionsKit", "SideSessionKeeper", "GhosttyVt"], path: "Tests/SideSessionsTests"),
    ],
    swiftLanguageModes: [.v6]
)
#endif
