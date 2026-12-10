// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Vohyce",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Vohyce",
            path: "Sources/Vohyce",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
