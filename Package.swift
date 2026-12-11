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
                .linkedFramework("Carbon"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Network"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Security"),
                .linkedLibrary("sqlite3")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
