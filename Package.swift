// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SkyDrive",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "SkyDriveCore",
            targets: ["SkyDriveCore"]
        ),
        .executable(
            name: "SkyDriveApp",
            targets: ["SkyDriveApp"]
        ),
        .executable(
            name: "SkyDriveBench",
            targets: ["SkyDriveBench"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7"),
    ],
    targets: [
        .target(
            name: "SkyDriveCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/SkyDriveCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
            ]
        ),
        .executableTarget(
            name: "SkyDriveApp",
            dependencies: ["SkyDriveCore"],
            path: "Sources/SkyDriveApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
            ]
        ),
        .executableTarget(
            name: "SkyDriveBench",
            dependencies: ["SkyDriveCore"],
            path: "Sources/SkyDriveBench"
        ),
        .testTarget(
            name: "SkyDriveCoreTests",
            dependencies: ["SkyDriveCore"],
            path: "Tests/SkyDriveCoreTests"
        ),
    ]
)
