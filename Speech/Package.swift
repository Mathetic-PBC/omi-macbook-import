// swift-tools-version: 6.1
import PackageDescription

// The Mac app's speech code, apart from the rest so that the phone app
// never builds it:
//   OpusAudio   Ogg Opus to PCM with AudioToolbox. No third-party code.
//   OmiSpeech   words, who spoke when, and a voiceprint per speaker.
//               FluidAudio is inside; nothing of it shows in the API.
let package = Package(
    name: "OmiSpeech",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OpusAudio", targets: ["OpusAudio"]),
        .library(name: "OmiSpeech", targets: ["OmiSpeech"]),
    ],
    dependencies: [
        // An exact version: voiceprints made by one diarizer model mean
        // nothing to another. The "Diarizer" trait alone leaves out
        // FluidAudio's text-to-speech code and its prebuilt binary.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: ["Diarizer"]),
    ],
    targets: [
        .target(name: "OpusAudio"),
        .target(name: "OmiSpeech", dependencies: ["OpusAudio", .product(name: "FluidAudio", package: "FluidAudio")]),
        // Measures the pipeline on recordings; not part of the app.
        .executableTarget(name: "speech-probe", dependencies: ["OmiSpeech"]),
        .testTarget(name: "OpusAudioTests", dependencies: ["OpusAudio"], resources: [.copy("Fixtures")]),
        .testTarget(name: "OmiSpeechTests", dependencies: ["OmiSpeech"]),
    ]
)
