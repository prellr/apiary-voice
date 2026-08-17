// swift-tools-version: 6.0
// apiary-voice — a Talkify-shaped voice companion for Apiary agents.
// Hold a key, speak, release: your words go (as text, transcribed on this
// Mac) to an Apiary agent through the host's governed run endpoint; the
// reply is shown in a HUD and spoken aloud. Voice never crosses the wire.
import PackageDescription

let package = Package(
    name: "apiary-voice",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Silero VAD v5 as CoreML (Neural Engine), for open-mic turn detection.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.12.4"),
    ],
    targets: [
        .executableTarget(
            name: "ApiaryVoice",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/ApiaryVoice",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
            ]
        )
    ]
)
