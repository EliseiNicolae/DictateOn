// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "RogerThat",
    platforms: [
        .macOS("15.0"),
    ],
    dependencies: [
        .package(path: "Vendor/FluidAudio"),
        .package(path: "Vendor/DynamicNotchKit"),
        .package(path: "Vendor/ZeppelinEmbed"),
    ],
    targets: [
        .target(
            name: "CoreAudioCaptureSupport",
            path: "Sources/CoreAudioCaptureSupport",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
            ]
        ),
        .executableTarget(
            name: "RogerThat",
            dependencies: [
                "CoreAudioCaptureSupport",
                "FluidAudio",
                "DynamicNotchKit",
                .product(name: "ZeppelinEmbed", package: "ZeppelinEmbed"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
