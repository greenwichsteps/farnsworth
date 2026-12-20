// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FarnsworthKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MailStore", targets: ["MailStore"]),
        .library(name: "Compose", targets: ["Compose"]),
        .library(name: "GmailAPI", targets: ["GmailAPI"]),
        .library(name: "GmailSync", targets: ["GmailSync"]),
    ],
    dependencies: [
        // Exact, as Sparkle is in app/project.yml: the app project keeps no Package.resolved, so a range let the app
        // build on a newer GRDB than the tests ran on.
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
    ],
    targets: [
        .target(name: "MailStore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "MailStoreTests", dependencies: ["MailStore"]),
        .target(name: "GmailAPI", resources: [
            // GRE-422 part 4. The loopback pages inline the real wordmark, and a loopback socket
            // cannot serve assets, so the SVG has to travel INSIDE the binary. `.copy` (not
            // `.process`) keeps it byte-identical to the vendored source, which is what makes the
            // drift test in LoopbackPageTests meaningful.
            .copy("Resources/wordmark.svg"),
        ]),
        .testTarget(name: "GmailAPITests", dependencies: ["GmailAPI"]),
        .target(name: "Compose"),
        .testTarget(name: "ComposeTests", dependencies: ["Compose"]),
        .target(name: "GmailSync", dependencies: ["GmailAPI", "MailStore", "Compose"]),
        // GRDB directly, so a test can open the store on its own `DatabaseQueue` and inject a real
        // SQLite failure (a trigger) into an ingest: FR-I1's atomicity test.
        .testTarget(name: "GmailSyncTests", dependencies: ["GmailSync", .product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "FarnsworthSyncLive", dependencies: ["GmailSync", "GmailAPI", "MailStore", "Compose"]),
    ]
)
