// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VirtDroid",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "VirtDroid", targets: ["VirtDroid"]),
    ],
    targets: [
        .target(
            name: "CDBusDisplay",
            path: "Sources/CDBusDisplay",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags([
                    "-I/opt/homebrew/include",
                    "-I/opt/homebrew/include/glib-2.0",
                    "-I/opt/homebrew/lib/glib-2.0/include",
                    "-I/opt/homebrew/opt/gettext/include",
                ])
            ],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib"]),
                .linkedLibrary("gio-2.0"),
                .linkedLibrary("gobject-2.0"),
                .linkedLibrary("glib-2.0"),
                .linkedLibrary("intl"),
            ]
        ),
        .executableTarget(
            name: "VirtDroid",
            dependencies: ["CDBusDisplay"],
            path: "Sources/VirtDroid"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
