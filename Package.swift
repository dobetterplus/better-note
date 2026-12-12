// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Notetaker",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Notetaker",
            path: "Sources/Notetaker",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
