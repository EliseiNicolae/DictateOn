// swift-tools-version: 5.10
import PackageDescription

// ZeppelinEmbed from https://github.com/zepdb/zeppelin-embed at version 0.4.1 (commit 69b488e3a697ae22ebe2115c69ce2989b505dfe2),
// kept in this repository. Only the Swift library is included (upstream bindings/swift/Sources/ZeppelinEmbed):
// the Rust sources, other language bindings, tests and examples are left out.
// ZeppelinEmbed.xcframework is the v0.4.1 release asset ZeppelinEmbed.xcframework.zip, unzipped
// (SHA-256 7add003de4dbac72f10fb1ef8ffb3f14712b8c0dd9287b610c00c19f822b336a), so the build downloads nothing.
// The binary is GPL-3.0, so its complete source is kept next to it: zeppelin-embed-0.4.1-source.tar.gz is the
// whole repository at tag v0.4.1 (git archive of the same commit); scripts/xcframework/build.sh builds the xcframework.
let package = Package(
    name: "ZeppelinEmbed",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "ZeppelinEmbed",
            targets: ["ZeppelinEmbed"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "CZeppelinEmbed",
            path: "ZeppelinEmbed.xcframework"
        ),
        .target(
            name: "ZeppelinEmbed",
            dependencies: ["CZeppelinEmbed"],
            path: "Sources/ZeppelinEmbed"
        ),
    ]
)
