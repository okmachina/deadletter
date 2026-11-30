// swift-tools-version: 6.0

import PackageDescription

// A JMAP client for flaremail (or any JMAP server), over Foundation's
// URLSession and nothing else, so it builds for iOS, macOS, Linux and, under
// Skip Fuse, Android. Its tests live in the server package
// (Tests/JMAPTests/ClientTests.swift), which runs it against the real JMAP
// server code in process.
let package = Package(
    name: "FlareMailKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "FlareMailKit", targets: ["FlareMailKit"]),
    ],
    targets: [
        .target(name: "FlareMailKit"),
    ],
    swiftLanguageModes: [.v6]
)
