import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

/// Renders the chip treatment against the raw Gmail fill, on both list grounds, so the next person to
/// question it can look rather than argue (2026-09-23 report: "the contrast of the black text on purple
/// is not great", which was correct — Mercury measured 4.83:1, the lowest in the whole palette).
///
///     FARNSWORTH_PREVIEW=1 swift test --package-path app/FarnsworthUI --filter ChipContrastPreview
@MainActor
final class ChipContrastPreviewTests: XCTestCase {
    private static let palette: [(String, String)] = [
        ("#fb4c2f", "Red"), ("#ffad47", "Orange"), ("#fad165", "Yellow"), ("#16a766", "Green"),
        ("#43d692", "Mint"), ("#4a86e8", "Blue"), ("#a479e2", "Lilac"), ("#f691b3", "Pink"),
        ("#8e63ce", "Mercury"), ("#3d4592", "Indigo"), ("#285bac", "Denim"), ("#0d3472", "Navy"),
        ("#076239", "Forest"), ("#83334c", "Wine"), ("#666666", "Grey"), ("#cccccc", "Pale grey"),
    ]

    /// Candidate B: white text, with the FILL darkened only as far as white needs to clear 4.5:1.
    /// Chip text is small, so 4.5 is the right bar for it (the 3:1 rule is for graphics).
    static func darkenedForWhite(_ fill: DSColor) -> DSColor {
        let white = DSColor(r: 1, g: 1, b: 1, a: 1)
        var out = fill
        var steps = 0
        while LabelColor.contrast(white, out) < 4.5 && steps < 40 {
            out = DSColor(r: out.r * 0.94, g: out.g * 0.94, b: out.b * 0.94, a: out.a)
            steps += 1
        }
        return out
    }

    /// Candidate D: Gmail's OWN look. The fill is the label's colour mixed toward the surface until
    /// dark text sits comfortably on it, and the text is the colour itself darkened until it clears
    /// 4.5:1. A pale tint with ink of the same hue, which is what Gmail's web chips actually are.
    static func pastel(_ fill: DSColor) -> (fill: DSColor, text: DSColor) {
        var bg = fill
        let black = DSColor(r: 0, g: 0, b: 0, a: 1)
        var steps = 0
        while LabelColor.contrast(black, bg) < 12 && steps < 40 {
            bg = DSColor(r: bg.r + (1 - bg.r) * 0.12, g: bg.g + (1 - bg.g) * 0.12,
                         b: bg.b + (1 - bg.b) * 0.12, a: bg.a)
            steps += 1
        }
        var ink = fill
        steps = 0
        while LabelColor.contrast(ink, bg) < 4.5 && steps < 40 {
            ink = DSColor(r: ink.r * 0.88, g: ink.g * 0.88, b: ink.b * 0.88, a: ink.a)
            steps += 1
        }
        return (bg, ink)
    }

    func testWriteTheChipSheets() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW"] == "1",
                          "set FARNSWORTH_PREVIEW=1 to write the sheet")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("farnsworth-labels")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let url = out.appendingPathComponent("chip-contrast.png")
        try write(sheet(), to: url)
        print("PREVIEW \(url.path)")
    }

    private func sheet() -> some View {
        HStack(alignment: .top, spacing: 28) {
            column(dark: false)
            column(dark: true)
        }
        .padding(20)
        .background(Color(white: 0.5))
    }

    private func column(dark: Bool) -> some View {
        let ground = LabelColor.listGround(dark: dark)
        return VStack(alignment: .leading, spacing: 8) {
            Text(dark ? "Dark list (#282828): raw fill  |  as shipped" : "Light list (#FFFFFF): raw fill  |  as shipped")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(dark ? .white : .black)
            ForEach(Self.palette, id: \.0) { hex, name in
                let raw = LabelColor.parse(hex)!
                let d = LabelColor.chip(raw, on: ground)
                HStack(spacing: 12) {
                    self.chip(name, fill: raw, text: LabelColor.onChip(raw))
                        .frame(width: 110, alignment: .leading)
                    self.chip(name, fill: d.fill, text: d.text)
                        .frame(width: 110, alignment: .leading)
                    Text(String(format: "%.2f", LabelColor.contrast(d.text, d.fill)))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(dark ? .white.opacity(0.5) : .black.opacity(0.45))
                }
            }
        }
        .padding(14)
        .background(ground.color)
    }

    private func chip(_ name: String, fill: DSColor, text: DSColor) -> some View {
        Text(name)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(text.color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(fill.color))
    }

    private func write<V: View>(_ view: V, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
