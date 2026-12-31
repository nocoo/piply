// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Piply",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PiplyCore",
            targets: ["PiplyCore"]
        ),
        .executable(
            name: "PiplyApp",
            targets: ["PiplyApp"]
        ),
        .executable(
            name: "piply",
            targets: ["PiplyCLI"]
        )
    ],
    targets: [
        .target(
            name: "PiplySpawnBridge",
            path: "Sources/PiplySpawnBridge",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PiplyCore",
            dependencies: ["PiplySpawnBridge"],
            path: "Sources/PiplyCore",
            resources: [
                .copy("Resources/Plugins")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "PiplyApp",
            dependencies: ["PiplyCore"],
            path: "Sources/PiplyApp",
            exclude: ["Resources/Info.plist", "Resources/PiplyApp.entitlements"],
            resources: [.copy("Resources/Logo.png")],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "PiplyCLI",
            dependencies: ["PiplyCore"],
            path: "Sources/PiplyCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "PiplyCoreTests",
            dependencies: ["PiplyCore"],
            path: "Tests/PiplyCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "PiplyIntegrationTests",
            dependencies: ["PiplyCore"],
            path: "Tests/PiplyIntegrationTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "PiplyE2ETests",
            dependencies: ["PiplyCore"],
            path: "Tests/PiplyE2ETests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
