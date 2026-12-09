// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Levels",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Levels",
            path: "Sources/Levels",
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("CoreAudio"), .linkedFramework("AudioToolbox"), .linkedFramework("IOKit")]
        )
    ],
    swiftLanguageModes: [.v5]
)
