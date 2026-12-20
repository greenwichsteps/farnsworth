import XCTest
import AppKit
@testable import FarnsworthUI

final class RichTextHTMLTests: XCTestCase {
    private func attr(_ s: String, _ attrs: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        NSAttributedString(string: s, attributes: attrs)
    }
    private func bold(_ size: CGFloat = 13) -> NSFont {
        NSFontManager.shared.convert(.systemFont(ofSize: size), toHaveTrait: .boldFontMask)
    }
    private func italic(_ size: CGFloat = 13) -> NSFont {
        NSFontManager.shared.convert(.systemFont(ofSize: size), toHaveTrait: .italicFontMask)
    }

    func testPlainParagraphsBecomeDivs() {
        XCTAssertEqual(RichTextHTML.html(from: attr("hello\nworld")), "<div>hello</div><div>world</div>")
    }
    func testEmptyLineBecomesBreakDiv() {
        XCTAssertEqual(RichTextHTML.html(from: attr("a\n\nb")), "<div>a</div><div><br></div><div>b</div>")
    }
    func testBoldRun() {
        XCTAssertEqual(RichTextHTML.html(from: attr("hi", [.font: bold()])), "<div><b>hi</b></div>")
    }
    func testItalicRun() {
        XCTAssertEqual(RichTextHTML.html(from: attr("hi", [.font: italic()])), "<div><i>hi</i></div>")
    }
    func testUnderlineRun() {
        XCTAssertEqual(RichTextHTML.html(from: attr("hi", [.underlineStyle: NSUnderlineStyle.single.rawValue])),
                       "<div><u>hi</u></div>")
    }
    func testLinkRun() {
        let html = RichTextHTML.html(from: attr("site", [.link: URL(string: "https://x.com")!]))
        XCTAssertEqual(html, "<div><a href=\"https://x.com\">site</a></div>")
    }
    func testJavascriptLinkDropsHref() {
        let html = RichTextHTML.html(from: attr("click", [.link: "javascript:alert(1)"]))
        XCTAssertEqual(html, "<div>click</div>")
    }
    func testMailtoLinkAllowed() {
        let html = RichTextHTML.html(from: attr("mail me", [.link: URL(string: "mailto:a@b.com")!]))
        XCTAssertEqual(html, "<div><a href=\"mailto:a@b.com\">mail me</a></div>")
    }
    func testEscapesHTMLSpecials() {
        XCTAssertEqual(RichTextHTML.html(from: attr("a<b>&c")), "<div>a&lt;b&gt;&amp;c</div>")
    }
    func testMixedRunsInAParagraph() {
        let s = NSMutableAttributedString(string: "normal ")
        s.append(attr("bold", [.font: bold()]))
        XCTAssertEqual(RichTextHTML.html(from: s), "<div>normal <b>bold</b></div>")
    }
    func testPlainTextIsTheString() {
        XCTAssertEqual(RichTextHTML.plainText(from: attr("a\nb")), "a\nb")
    }

    private func listItem(_ text: String, ordered: Bool = false, number: Int = 1,
                          _ textAttrs: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        let kind = ordered ? "ol" : "ul"
        let marker = ordered ? "\(number).\t" : "•\t"
        let m = NSMutableAttributedString()
        m.append(NSAttributedString(string: marker, attributes: [.fwListMarker: true, .fwListKind: kind]))
        m.append(NSAttributedString(string: text, attributes: textAttrs.merging([.fwListKind: kind]) { a, _ in a }))
        return m
    }
    private func join(_ parts: [NSAttributedString]) -> NSAttributedString {
        let m = NSMutableAttributedString()
        for (i, p) in parts.enumerated() { if i > 0 { m.append(attr("\n")) }; m.append(p) }
        return m
    }

    func testSingleBulletItem() {
        XCTAssertEqual(RichTextHTML.html(from: listItem("milk")), "<ul><li>milk</li></ul>")
    }
    func testTwoBulletsGroupIntoOneList() {
        XCTAssertEqual(RichTextHTML.html(from: join([listItem("milk"), listItem("eggs")])),
                       "<ul><li>milk</li><li>eggs</li></ul>")
    }
    func testNumberedList() {
        XCTAssertEqual(RichTextHTML.html(from: join([listItem("one", ordered: true, number: 1),
                                                     listItem("two", ordered: true, number: 2)])),
                       "<ol><li>one</li><li>two</li></ol>")
    }
    func testListClosesBeforeNormalParagraph() {
        XCTAssertEqual(RichTextHTML.html(from: join([listItem("milk"), attr("done")])),
                       "<ul><li>milk</li></ul><div>done</div>")
    }
    func testParagraphBeforeList() {
        XCTAssertEqual(RichTextHTML.html(from: join([attr("shopping:"), listItem("milk")])),
                       "<div>shopping:</div><ul><li>milk</li></ul>")
    }
    func testBoldRunInsideListItem() {
        XCTAssertEqual(RichTextHTML.html(from: listItem("hi", ordered: false, number: 1, [.font: bold()])),
                       "<ul><li><b>hi</b></li></ul>")
    }
    func testEmptyBulletItem() {
        XCTAssertEqual(RichTextHTML.html(from: listItem("")), "<ul><li></li></ul>")
    }
    func testBulletThenOrderedAreSeparateLists() {
        XCTAssertEqual(RichTextHTML.html(from: join([listItem("a"), listItem("b", ordered: true, number: 1)])),
                       "<ul><li>a</li></ul><ol><li>b</li></ol>")
    }
}
