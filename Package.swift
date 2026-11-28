// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "tiling-wm",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure layout core — SPEC's abstract machine. No AppKit, no AX; unit-tested.
        .target(name: "TWMCore", path: "Sources/TWMCore"),
        .executableTarget(
            name: "tiling-wm",
            dependencies: ["TWMCore"],
            path: "Sources/tiling-wm"),
        // Native-messaging host Chrome starts for the extension in chrome/.
        .executableTarget(
            name: "twm-chrome-host",
            path: "Sources/twm-chrome-host"),
        // CLT ships no XCTest/Testing — tests are a plain executable (swift run twm-tests).
        .executableTarget(
            name: "twm-tests",
            dependencies: ["TWMCore"],
            path: "Sources/twm-tests"),
    ]
)
