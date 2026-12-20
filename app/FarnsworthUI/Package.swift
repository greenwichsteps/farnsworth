// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FarnsworthUI",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FarnsworthUI", targets: ["FarnsworthUI"]),
        .library(name: "DemoData", targets: ["DemoData"]),
        .library(name: "FarnsworthScripting", targets: ["FarnsworthScripting"]),
    ],
    dependencies: [
        .package(path: "../../foundation/FarnsworthKit"),
    ],
    targets: [
        // GRE-655: the scripting wire format and CLI parsing. No dependencies, shared with the CLI tool.
        .target(name: "FarnsworthScripting"),
        .target(name: "FarnsworthUI", dependencies: [
            .product(name: "MailStore", package: "FarnsworthKit"),
            "FarnsworthScripting",
        ], resources: [
            // GRE-422. The wordmark is OUTLINED PATHS (never live text), rasterised here because a
            // SwiftUI `Image` cannot render an SVG and the GT America desktop face is not in this repo.
            // Two fixed-theme PNGs rather than the theme-aware `wordmark.svg`, whose dark-mode switch is
            // a CSS media query that does not survive rasterisation — `OnboardingView` switches instead.
            .process("Resources"),
        ]),
        .target(name: "DemoData", dependencies: [
            .product(name: "MailStore", package: "FarnsworthKit"),
        ]),
        // `Fixtures` holds files a test reads by path (a real crash report, 2026-11-11), not resources.
        // `Compose` for the tests only (GRE-293): the size estimate is checked against what `MIMEBuilder`
        // really writes. The app target itself stays `MailStore`-only.
        .testTarget(name: "FarnsworthUITests", dependencies: [
            "FarnsworthUI", "DemoData", "FarnsworthScripting", .product(name: "Compose", package: "FarnsworthKit"),
        ], exclude: ["Fixtures"]),
    ]
)
