import XCTest
import WebKit
@testable import FarnsworthUI

/// How the base style sizes an email's images, measured in a real web view with the production
/// configuration and document (GRE-541). `img{max-width:100%}` alone made an image "compressible" in
/// table layout, so a Shopify order email's 60×60 product photo was squeezed to a 19 pt sliver.
@MainActor
final class EmailImageSizingTests: XCTestCase {
    private final class Done: NSObject, WKNavigationDelegate {
        var c: CheckedContinuation<Void, Never>?
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { c?.resume(); c = nil }
    }
    private final class Sink: NSObject, WKScriptMessageHandler {
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {}
    }
    private static let pixel = "data:image/gif;base64,R0lGODlhAQABAAAAACw="

    /// Each id's rendered "width x height", and the document's sideways overflow, at a pane `width` wide.
    private func measure(_ html: String, ids: [String], width: CGFloat = 600) async throws -> [String: String] {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 800),
                            configuration: EmailWebView.makeConfiguration(handler: Sink()))
        let done = Done()
        web.navigationDelegate = done
        await withCheckedContinuation { c in
            done.c = c
            web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: html, imagePolicy: .embeddedOnly), baseURL: nil)
        }
        let js = "JSON.stringify(Object.assign({overflow: String(document.documentElement.scrollWidth - innerWidth)},"
            + "Object.fromEntries(\(ids).map(i => { const r = document.getElementById(i).getBoundingClientRect();"
            + " return [i, Math.round(r.width) + 'x' + Math.round(r.height)] }))))"
        let result = try await web.evaluateJavaScript(js, in: nil, contentWorld: .world(name: EmailWebView.worldName))
        let json = try XCTUnwrap(result as? String)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
    }

    /// A Shopify order summary's row: the photo beside a long description.
    func testAShopifyProductPhotoKeepsItsSizeBesideALongDescription() async throws {
        let html = """
        <table style="width:560px;border-collapse:collapse;margin:0 auto"><tr><td><table style="width:100%"><tr><td>
        <table><tr><td><img id=photo src="\(Self.pixel)" align="left" width="60" height="60"
          style="margin-right:15px;border-radius:8px;border:1px solid #e5e5e5"/></td>
        <td style="width:100%"><span style="font-size:16px;font-weight:600">Sample Product // Large - Blue (pack of 6) /
          Second option / "a custom message" printed on it × 1</span></td></tr></table></td><td>$10.00</td></tr></table>
        </td></tr></table>
        """
        let m = try await measure(html, ids: ["photo"])
        XCTAssertEqual(m["photo"], "60x60", "declared 60×60 (border inside): not squeezed, not distorted")
    }

    /// An image with no declared size still fits its container: two unsized images side by side in a
    /// narrow table must not grow to their pixel size and push the email sideways (seen in a real newsletter).
    func testAnUnsizedImageStillFitsItsColumn() async throws {
        let wide = "data:image/svg+xml;utf8," + "<svg xmlns='http://www.w3.org/2000/svg' width='900' height='300'/>"
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let html = "<table style='width:100%'><tr><td style='width:50%'><img id=a src=\"\(wide)\"></td>"
            + "<td style='width:50%'><img id=b src=\"\(wide)\"></td></tr></table>"
        let m = try await measure(html, ids: ["a", "b"])
        XCTAssertEqual(m["overflow"], "0", "unsized images keep fitting their container")
    }

    /// A declared image wider than the pane is capped at the pane, and does not push it sideways.
    func testADeclaredImageWiderThanThePaneIsCapped() async throws {
        let m = try await measure("<img id=big src=\"\(Self.pixel)\" width=\"1200\" height=\"600\">", ids: ["big"])
        XCTAssertEqual(m["big"].flatMap { Int($0.split(separator: "x")[0]) }, 600)
        XCTAssertEqual(m["overflow"], "0")
    }
}
