// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "vDroid",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "vDroid", targets: ["vDroid"]),
    ],
    targets: [
        .executableTarget(
            name: "vDroid",
            path: "Sources/vDroid"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
