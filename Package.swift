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
        .library(
            name: "SkyDriveUI",
            targets: ["SkyDriveUI"]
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
        // GigaAM-v4 speech recognition: a thin C layer over the ONNX Runtime C API, loaded at run time (dlopen).
        .target(
            name: "COnnxRuntime",
            path: "Sources/COnnxRuntime",
            exclude: ["LICENSE-onnxruntime"]
        ),
        .target(
            name: "SkyDriveCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                "COnnxRuntime",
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
        .target(
            name: "SkyDriveUI",
            dependencies: ["SkyDriveCore"],
            path: "Sources/SkyDriveUI",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .executableTarget(
            name: "SkyDriveApp",
            dependencies: ["SkyDriveCore", "SkyDriveUI"],
            path: "Sources/SkyDriveApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
            ]
        ),
        .executableTarget(
            name: "SkyDriveBench",
            dependencies: ["SkyDriveCore", "SkyDriveUI"],
            path: "Sources/SkyDriveBench"
        ),
        .testTarget(
            name: "SkyDriveCoreTests",
            dependencies: ["SkyDriveCore", "SkyDriveUI"],
            path: "Tests/SkyDriveCoreTests"
        ),
    ]
)
