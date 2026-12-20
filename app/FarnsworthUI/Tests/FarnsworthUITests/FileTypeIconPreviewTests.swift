import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

/// Renders both attachment surfaces with a spread of file types, light and dark, for the founder to
/// judge the icons (GRE-516). A render, not an assertion.
///
///     FARNSWORTH_PREVIEW=1 FARNSWORTH_PREVIEW_OUT=<dir> swift test --package-path app/FarnsworthUI \
///         --filter FileTypeIconPreview
@MainActor
final class FileTypeIconPreviewTests: XCTestCase {
    private let files: [(String, String)] = [
        ("Invoice-PDYAGXQ5-0002.pdf", "application/pdf"),
        ("Q3 numbers.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
        ("site-export.zip", "application/zip"),
        ("photo.jpg", "image/jpeg"),
        ("notes.key", "application/octet-stream"),
        ("mystery.zzqq", "application/octet-stream"),
    ]

    func testWriteTheAttachmentRenders() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW"] == "1",
                          "set FARNSWORTH_PREVIEW=1 to write the renders")
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW_OUT"]
                      ?? NSTemporaryDirectory())
        let compose = files.map { ComposeAttachment(filename: $0.0, mimeType: $0.1, data: Data(count: 64_000)) }
        let reading = files.enumerated().map { i, f in
            ReadingAttachment(id: "a\(i)", messageID: "m", filename: f.0, mimeType: f.1, size: 64_000)
        }
        for (name, palette, appearance) in [("light", Palette.light, NSAppearance.Name.aqua),
                                            ("dark", Palette.dark, NSAppearance.Name.darkAqua)] {
            let view = VStack(alignment: .leading, spacing: 16) {
                Text("Compose").font(.headline)
                ComposeAttachmentStrip(attachments: compose, canRemove: true, remove: { _ in })
                Text("Reading pane").font(.headline)
                AttachmentList(attachments: reading, accountId: "primary", onModalChange: { _ in })
            }
            .padding(16)
            .frame(width: 560)
            .environment(\.palette, palette)
            .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(x: 0, y: 0, width: 560, height: host.fittingSize.height)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let out = dir.appendingPathComponent("attachment-icons-\(name).png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out)
            print("wrote \(out.path)")
        }
    }
}
