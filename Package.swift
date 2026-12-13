// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "macvol",
    // Process Tap API (AudioHardwareCreateProcessTap) 기준. CLAUDE.md 2절 참고.
    platforms: [.macOS("14.4")],
    targets: [
        .target(name: "MacVolCore"),
        .executableTarget(
            name: "MacVolApp",
            dependencies: ["MacVolCore"]
        ),
        // full Xcode가 없어 `swift test`를 쓸 수 없다. 자체 검증 CLI로 대체 (CLAUDE.md 3.1).
        .executableTarget(
            name: "MacVolCheck",
            dependencies: ["MacVolCore"]
        ),
    ]
)
