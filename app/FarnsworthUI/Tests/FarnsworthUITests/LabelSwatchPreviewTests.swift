import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

/// Renders the label-colour treatment to PNG so a human can judge it (GRE-407).
///
/// GRE-407 was held in the backlog as design-gated: contrast on both themes, and dot versus filled
/// chip. Those are the founder's calls, and they cannot make them from a diff. This writes the whole
/// of Gmail's label palette, as Gmail stores it and as we would draw it, on both of our sidebar
/// grounds.
///
/// Gated on `FARNSWORTH_PREVIEW=1`, the way `LargeMailboxPerfTests` is gated, because it writes files
/// and nothing here asserts anything about the product:
///
///     FARNSWORTH_PREVIEW=1 swift test --package-path app/FarnsworthUI --filter LabelSwatchPreview
@MainActor
final class LabelSwatchPreviewTests: XCTestCase {
    /// Gmail's label palette as its API returns it, with the names it shows in its own picker for the
    /// ones that have them.
    private static let palette: [(String, String)] = [
        ("#000000", "Black"), ("#434343", "Dark grey"), ("#666666", "Grey"), ("#999999", "Light grey"),
        ("#cccccc", "Pale grey"), ("#efefef", "Near white"), ("#ffffff", "White"),
        ("#fb4c2f", "Red"), ("#ffad47", "Orange"), ("#fad165", "Yellow"), ("#16a766", "Green"),
        ("#43d692", "Mint"), ("#4a86e8", "Blue"), ("#a479e2", "Lilac"), ("#f691b3", "Pink"),
        ("#8e63ce", "Mercury (yours)"), ("#3d4592", "Indigo"), ("#285bac", "Denim"),
        ("#0d3472", "Navy"), ("#076239", "Forest"), ("#83334c", "Wine"),
    ]

    func testWriteTheSwatchSheets() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW"] == "1",
                          "set FARNSWORTH_PREVIEW=1 to write the sheets")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("farnsworth-labels")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [false, true] {
            let url = out.appendingPathComponent("label-swatches-\(dark ? "dark" : "light").png")
            try write(sheet(dark: dark), to: url, dark: dark)
            print("PREVIEW \(url.path)")
        }
    }

    /// One row per colour: the label as we would draw it, beside the raw Gmail hex for comparison, so
    /// the difference the contrast rule makes is visible rather than described.
    private func sheet(dark: Bool) -> some View {
        let ground = LabelColor.sidebarGround(dark: dark)
        return VStack(alignment: .leading, spacing: 10) {
            Text(dark ? "Dark sidebar (#323232)" : "Light sidebar (#F5F5F5)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(dark ? .white : .black)
            Text("outline (as built)   ·   dot   ·   Gmail-style chip (raw colour as FILL)   ·   raw, untreated")
                .font(.system(size: 11))
                .foregroundStyle(dark ? Color.white.opacity(0.6) : Color.black.opacity(0.55))
            ForEach(Self.palette, id: \.0) { hex, name in
                HStack(spacing: 12) {
                    let treated = LabelColor.swatch(for: hex, on: ground)
                    self.row(name: name, colour: treated, dark: dark, glyph: "tag")
                        .frame(width: 180, alignment: .leading)
                    self.row(name: name, colour: treated, dark: dark, glyph: "circle.fill")
                        .frame(width: 180, alignment: .leading)
                    self.chip(name: name, hex: hex)
                        .frame(width: 180, alignment: .leading)
                    self.row(name: name, colour: LabelColor.parse(hex), dark: dark, glyph: "tag.fill")
                        .frame(width: 180, alignment: .leading)
                    Text(hex)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(dark ? Color.white.opacity(0.5) : Color.black.opacity(0.45))
                }
            }
        }
        .padding(20)
        .background(ground.color)
    }

    private func row(name: String, colour: DSColor?, dark: Bool, glyph: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: glyph)
                .foregroundStyle(colour?.color ?? Color.gray)
                .frame(width: 16)
            Text(name)
                .font(.system(size: 13))
                .foregroundStyle(dark ? Color.white.opacity(0.92) : Color.black.opacity(0.9))
        }
    }

    /// Gmail's own treatment: the RAW colour as a fill, with black or white on top. No lifting is
    /// needed because what has to be legible is the text, not the colour.
    private func chip(name: String, hex: String) -> some View {
        let fill = LabelColor.parse(hex) ?? DSColor(r: 0.5, g: 0.5, b: 0.5, a: 1)
        return Text(name)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(LabelColor.onChip(fill).color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(fill.color))
    }

    private func write<V: View>(_ view: V, to url: URL, dark: Bool) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }
}
