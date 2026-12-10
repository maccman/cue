// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Cue",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "CueCore", targets: ["CueCore"]),
        .executable(name: "Cue", targets: ["CueApp"])
    ],
    targets: [
        .binaryTarget(
            name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"
        ),
        .target(
            name: "CueCore",
            dependencies: ["CTranscribe"],
            path: "Sources/CueCore",
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreMediaIO"),
                .linkedFramework("EventKit"),
                .linkedFramework("Speech"),
                .linkedFramework("AppKit"),
                .linkedFramework("FoundationModels")
            ]
        ),
        .executableTarget(
            name: "CueApp",
            dependencies: ["CueCore"],
            path: "Sources/CueApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Charts"),
                .linkedFramework("Speech"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "CueCoreTests",
            dependencies: ["CueCore"],
            path: "Tests/CueCoreTests"
        )
    ]
)
