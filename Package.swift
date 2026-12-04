// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StageBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "StageBar", targets: ["StageBar"])
    ],
    targets: [
        .executableTarget(
            name: "StageBar",
            path: "Sources/StageBar",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
