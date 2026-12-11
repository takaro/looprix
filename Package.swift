// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Looprix",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Looprix",
            path: "Sources/Looprix",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
