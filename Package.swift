// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AIBoard",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "AIBoardCore", targets: ["AIBoardCore"]),
        .executable(name: "AIBoardApp", targets: ["AIBoardApp"]),
        .executable(name: "ai-board", targets: ["AIBoardCLI"])
    ],
    dependencies: [],
    targets: [
        .target(
            name: "AIBoardCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("CryptoKit"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "AIBoardApp",
            dependencies: ["AIBoardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .executableTarget(
            name: "AIBoardCLI",
            dependencies: ["AIBoardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "AIBoardCoreTests",
            dependencies: ["AIBoardCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
