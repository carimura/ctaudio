// swift-tools-version: 6.0
// M0 probes: throwaway code that answers the go/no-go questions in ../PLAN.md.
import PackageDescription

let package = Package(
    name: "probes",
    platforms: [.macOS("27.0")],
    targets: [
        // Build with `-c release`: this C code makes the sound, and unoptimized it may not keep up.
        .target(name: "CTSF"),
        .target(name: "ProbeKit", dependencies: ["CTSF"]),
        .executableTarget(name: "render", dependencies: ["ProbeKit"]),
        .executableTarget(name: "playprobe", dependencies: ["ProbeKit"]),
    ],
    swiftLanguageModes: [.v5]
)
