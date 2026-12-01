// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Hands",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Hands",
            path: "Sources/Hands",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
            ]
        )
    ]
)
