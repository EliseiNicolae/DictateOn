// swift-tools-version: 6.0
import PackageDescription

// DynamicNotchKit from https://github.com/altic-dev/DynamicNotchKit at commit 50dc8565469cc80bbbe3c0d5dd902585a2d67986,
// kept in this repository. Only the library is included: its documentation catalog and tests are left out.
let package = Package(
    name: "DynamicNotchKit",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "DynamicNotchKit",
            targets: ["DynamicNotchKit"]
        ),
    ],
    targets: [
        .target(
            name: "DynamicNotchKit",
            path: "Sources"
        ),
    ]
)
