// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Looprix",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "LooprixObjC", path: "Sources/LooprixObjC"),
        .executableTarget(
            name: "Looprix",
            dependencies: ["LooprixObjC"],
            path: "Sources/Looprix",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
