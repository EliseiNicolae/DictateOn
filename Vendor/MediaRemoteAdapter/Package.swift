// swift-tools-version:5.5
import PackageDescription

// MediaRemoteAdapter from https://github.com/ejbills/mediaremote-adapter at commit 78aae86c03adab11a7b352211cc82381737cf854,
// kept in this repository. Only the library is included: its README and formatter config are left out.
// The original code is BSD 3-Clause (Jonas van den Berg, 2025). The fork removed its LICENSE file in
// d822a6b, the commit before this one, and its owner later merged 40ecb1b0d7094d4ca1aadb402474e023720359fb,
// which puts the BSD 3-Clause license back for the original code and the fork's 2025-2026 changes.
// LICENSE is that file, unchanged.
let package = Package(
    name: "MediaRemoteAdapter",
    platforms: [
        .macOS(.v10_15),
    ],
    products: [
        .library(
            name: "MediaRemoteAdapter",
            type: .dynamic,
            targets: ["MediaRemoteAdapter"]
        ),
    ],
    targets: [
        .target(
            name: "MediaRemoteAdapter",
            dependencies: ["CIMediaRemote"],
            resources: [
                .copy("Resources/run.pl"),
            ]
        ),
        .target(
            name: "CIMediaRemote",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fno-objc-arc"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-framework", "Foundation"]),
                .unsafeFlags(["-framework", "AppKit"]),
            ]
        ),
    ]
)
