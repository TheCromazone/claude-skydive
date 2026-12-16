// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ClaudeSkydive",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "ClaudeSkydive", targets: ["ClaudeSkydive"]),
        .executable(name: "skydive-mcp", targets: ["skydive-mcp"]),
    ],
    targets: [
        // Pure logic: no AppKit, no screen, no input. Everything here is unit tested.
        .target(name: "SkydiveCore"),
        // The Mac itself: capture, input, accessibility, overlay, speech, local server.
        .target(name: "SkydiveMac", dependencies: ["SkydiveCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "ClaudeSkydive", dependencies: ["SkydiveCore", "SkydiveMac"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // Stdio relay that lets Claude Desktop and Claude Code use the running app over MCP.
        .executableTarget(name: "skydive-mcp"),
        // A harmless window with buttons and fields, used to test the real engine end to end.
        .executableTarget(name: "SkydivePlayground", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "SkydiveCoreTests", dependencies: ["SkydiveCore"]),
        .testTarget(name: "SkydiveMacTests", dependencies: ["SkydiveMac", "skydive-mcp", "SkydivePlayground"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
