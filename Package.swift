// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JumpBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "JumpBarCore",
            targets: ["JumpBarCore"]
        ),
        .executable(
            name: "JumpBar",
            targets: ["JumpBarApp"]
        )
    ],
    targets: [
        .target(
            name: "JumpBarCore",
            dependencies: [],
            path: "Sources/JumpBarCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "JumpBarApp",
            dependencies: ["JumpBarCore"],
            path: "Sources/JumpBarApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "JumpBarCoreTests",
            dependencies: ["JumpBarCore"],
            path: "Tests/JumpBarCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "JumpBarAppTests",
            dependencies: ["JumpBarApp", "JumpBarCore"],
            path: "Tests/JumpBarAppTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
