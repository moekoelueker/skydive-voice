// swift-tools-version: 6.2
// The voice worker that Skydive Voice embeds at Contents/Helpers/SkydiveVoiceWorker.
// The menu bar app itself is compiled by build.sh with swiftc; it shares only
// Sources/VoiceProtocol with this package.
import PackageDescription

let package = Package(
    name: "SkydiveVoiceWorker",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "SkydiveVoiceWorker", targets: ["SkydiveVoiceWorker"]),
    ],
    dependencies: [
        // FluidAudio 0.15.6 (tag v0.15.6), pinned to its commit so a moved tag cannot
        // change what ships. build.sh checks Package.resolved against this revision.
        .package(url: "https://github.com/FluidInference/FluidAudio.git",
                 revision: "4dbf4f9f9a5ff3a53ade848d7ba4e3df13db859b"),
    ],
    targets: [
        .target(
            name: "VoiceProtocol",
            path: "Sources/VoiceProtocol",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "SkydiveVoiceWorker",
            dependencies: [
                "VoiceProtocol",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/SkydiveVoiceWorker",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
