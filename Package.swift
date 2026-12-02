// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Kinder",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Kinder", path: "Sources/Kinder")
    ],
    swiftLanguageModes: [.v5]
)
