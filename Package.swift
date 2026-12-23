// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScreenRecorder",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ScreenRecorder", path: "Sources"),
        .testTarget(name: "ScreenRecorderTests", dependencies: ["ScreenRecorder"], path: "Tests")
    ]
)
