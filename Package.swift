// swift-tools-version: 6.0
// Model, patch library, audio engine and MIDI input for CTSounds. The app in App/ is a thin SwiftUI layer on top.
import PackageDescription

let package = Package(
    name: "CTSounds",
    platforms: [.macOS("27.0")],
    products: [.library(name: "CTSoundsKit", targets: ["CTSoundsKit"])],
    targets: [
        // TinySoundFont plus our audio-thread code. Build with `-c release`: unoptimized, it may not keep up.
        .target(name: "CTSF"),
        .target(name: "CTSoundsKit", dependencies: ["CTSF"]),
        .testTarget(name: "CTSoundsKitTests", dependencies: ["CTSoundsKit", "CTSF"]),
    ],
    swiftLanguageModes: [.v5]
)
