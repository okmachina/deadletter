// swift-tools-version: 6.3

import PackageDescription

let package = Package(
    name: "FlareMail",
    platforms: [.macOS(.v15)],
    products: [
        // The worker: `swift package worker-build --product FlareMailWasm`.
        .executable(name: "FlareMailWasm", targets: ["FlareMailWasm"]),
        .library(name: "MailCore", targets: ["MailCore"]),
        .library(name: "JMAP", targets: ["JMAP"]),
    ],
    dependencies: [
        // Temporarily the branch of sevki/WorkerKit#24 (a fix to the email
        // bindings this package uses); back to main once it merges.
        .package(url: "https://github.com/sevki/WorkerKit.git", branch: "fix-email-rpc-calls"),
        .package(url: "https://github.com/swiftwasm/JavaScriptKit.git", from: "0.59.0"),
        .package(url: "https://github.com/elementary-swift/elementary.git", from: "0.9.0"),
        // The apps' JMAP client, tested here against the server.
        .package(path: "Clients/FlareMailKit"),
    ],
    targets: [
        // RFC 5322 / MIME parsing and composition, without Foundation.
        .target(name: "MailCore"),
        // A JMAP (RFC 8620/8621) server over an abstract SQLite database and
        // blob store, so it runs in a Durable Object and in native tests alike.
        .target(name: "JMAP", dependencies: ["MailCore"]),
        // The Cloudflare Worker: HTTP routing, Durable Objects, email events.
        .target(
            name: "FlareMail",
            dependencies: [
                "MailCore",
                "JMAP",
                .product(name: "WorkerKit", package: "WorkerKit"),
                .product(name: "JavaScriptKit", package: "JavaScriptKit"),
                .product(name: "Elementary", package: "elementary"),
            ]
        ),
        // A worker only runs as wasm, so the host build leaves it out.
        .executableTarget(
            name: "FlareMailWasm",
            dependencies: [.target(name: "FlareMail", condition: .when(platforms: [.wasi]))]
        ),
        // SQLite for native tests of the JMAP server.
        .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite"])]),
        .testTarget(name: "MailCoreTests", dependencies: ["MailCore"]),
        // Also tests FlareMailKit against the real server, in process.
        .testTarget(
            name: "JMAPTests",
            dependencies: ["JMAP", "MailCore", "CSQLite", .product(name: "FlareMailKit", package: "FlareMailKit")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
