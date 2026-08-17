// swift-tools-version: 6.0
// apiary-voice — a Talkify-shaped voice companion for Apiary agents.
// Hold a key, speak, release: your words go (as text, transcribed on this
// Mac) to an Apiary agent through the host's governed run endpoint; the
// reply is shown in a HUD and spoken aloud. Voice never crosses the wire.
import PackageDescription

let package = Package(
    name: "apiary-voice",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "ApiaryVoice",
            path: "Sources/ApiaryVoice",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
            ]
        )
    ]
)
