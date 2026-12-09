// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "MeetRecorder",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "MeetRecorder", targets: ["MeetRecorder"])
    ],
    targets: [
        .executableTarget(
            name: "MeetRecorder",
            path: "Sources/MeetRecorder",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "MeetRecorderTests",
            dependencies: ["MeetRecorder"],
            path: "Tests/MeetRecorderTests"
        )
    ]
)
