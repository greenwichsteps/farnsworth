import XCTest
import Foundation
import WebKit
@testable import FarnsworthUI

final class EmailContentRuleListTests: XCTestCase {
    func testBlocksEveryRemoteSubresourceTypeAndParses() throws {
        let obj = try JSONSerialization.jsonObject(with: Data(EmailContentRuleList.json.utf8))
        let rules = try XCTUnwrap(obj as? [[String: Any]])
        XCTAssertEqual(rules.count, 2, "the subresource block, then frames")
        let rule = try XCTUnwrap(rules.first)
        let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
        XCTAssertEqual(trigger["url-filter"] as? String, ".*")
        let types = Set(try XCTUnwrap(trigger["resource-type"] as? [String]))
        for t in ["image", "style-sheet", "script", "font", "media", "raw", "svg-document", "popup", "ping"] {
            XCTAssertTrue(types.contains(t), "must block \(t)")
        }
        XCTAssertFalse(types.contains("document"), "must NOT block document (the message body)")
        XCTAssertEqual((rule["action"] as? [String: Any])?["type"] as? String, "block")
    }

    /// GRE-188 §6.2. Exactly the block-all set minus `image`, so any further exception fails here too.
    func testTheExceptImagesListStillBlocksEverythingButImages() throws {
        let rule = try XCTUnwrap(exceptImagesRules().first)
        let trigger = try XCTUnwrap(rule["trigger"] as? [String: Any])
        XCTAssertEqual(trigger["url-filter"] as? String, ".*")
        XCTAssertEqual(Set(try XCTUnwrap(trigger["resource-type"] as? [String])),
                       ["style-sheet", "script", "font", "media", "raw", "svg-document", "popup", "ping"])
        XCTAssertEqual((rule["action"] as? [String: Any])?["type"] as? String, "block")
    }

    /// GRE-467 item 2 (founder decision, 2026-09-23). The two remote guards are only independent if
    /// BOTH carry the cleartext rule: the CSP dropping `http:` while this list still permitted an
    /// `image` load over it would leave one guard doing the work alone, which is the property this
    /// whole file exists to keep.
    func testCleartextImagesStayBlockedEvenWhenImagesAreAllowed() throws {
        let cleartext = try exceptImagesRules().filter { rule in
            let trigger = rule["trigger"] as? [String: Any]
            return (trigger?["url-filter"] as? String) == "^http://"
                && (trigger?["resource-type"] as? [String])?.contains("image") == true
                && ((rule["action"] as? [String: Any])?["type"] as? String) == "block"
        }
        XCTAssertEqual(cleartext.count, 1,
                       "nothing blocks cleartext images: \(EmailContentRuleList.exceptImagesJSON)")
    }

    func testEachPolicyHasItsOwnListAndIdentifier() {
        XCTAssertEqual(EmailContentRuleList.json(for: .embeddedOnly), EmailContentRuleList.json)
        XCTAssertEqual(EmailContentRuleList.identifier(for: .embeddedOnly), "farnsworth-block-remote-2")
        XCTAssertEqual(EmailContentRuleList.json(for: .remoteAllowed), EmailContentRuleList.exceptImagesJSON)
        // Bumped with the rules themselves: `WKContentRuleListStore` caches a COMPILED list under its
        // identifier, so editing the rules while keeping the name can leave a build enforcing the
        // previous list with nothing on screen to say so.
        XCTAssertEqual(EmailContentRuleList.identifier(for: .remoteAllowed),
                       "farnsworth-block-remote-except-https-images-2")
    }

    /// Security review H1: either guard alone is enough, so the list blocks what the CSP's `default-src
    /// 'none'` blocks for frames: a document loaded INTO a child frame (never the message itself, which is
    /// the top frame) in BOTH lists.
    func testBothListsBlockDocumentsInFramesButNotTheMessage() throws {
        for json in [EmailContentRuleList.json, EmailContentRuleList.exceptImagesJSON] {
            let rules = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
            let frames = rules.filter { rule in
                let t = rule["trigger"] as? [String: Any]
                return (t?["resource-type"] as? [String]) == ["document"]
                    && (t?["load-context"] as? [String]) == ["child-frame"]
                    && (t?["url-filter"] as? String) == ".*"
                    && ((rule["action"] as? [String: Any])?["type"] as? String) == "block"
            }
            XCTAssertEqual(frames.count, 1, json)
            let topFrame = rules.filter { rule in
                let t = rule["trigger"] as? [String: Any]
                return (t?["resource-type"] as? [String])?.contains("document") == true
                    && (t?["load-context"] as? [String]) != ["child-frame"]
            }
            XCTAssertEqual(topFrame.count, 0, "the message body must load: \(json)")
        }
    }

    /// A list WebKit refuses to compile is dropped silently in `EmailWebView` (the CSP keeps working), so
    /// a rule WebKit does not know would leave one guard instead of two with nothing on screen to say so.
    @MainActor
    func testBothListsCompile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: dir))
        for policy in [ImagePolicy.embeddedOnly, .remoteAllowed] {
            let list = try await store.compileContentRuleList(forIdentifier: EmailContentRuleList.identifier(for: policy),
                                                              encodedContentRuleList: EmailContentRuleList.json(for: policy))
            XCTAssertNotNil(list, "\(policy)")
        }
    }

    /// A body loaded the app's way (no base URL) with each list attached renders. Measured 2026-12-08: such
    /// a load is `about:blank`, which the content blocker never sees, so even a rule blocking EVERY document
    /// leaves this green (mutation-tested). It guards the load path; the rule's shape is guarded by
    /// `testBothListsBlockDocumentsInFramesButNotTheMessage`.
    @MainActor
    func testAMessageStillLoadsUnderEachList() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: dir))
        for policy in [ImagePolicy.embeddedOnly, .remoteAllowed] {
            let compiled = try await store.compileContentRuleList(
                forIdentifier: EmailContentRuleList.identifier(for: policy),
                encodedContentRuleList: EmailContentRuleList.json(for: policy))
            let list = try XCTUnwrap(compiled)
            let configuration = WKWebViewConfiguration()
            configuration.userContentController.add(list)
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: "<p id=m>Hello from the message</p>", imagePolicy: policy),
                               baseURL: EmailWebView.baseURL)
            var text: String?
            for _ in 0..<250 where text == nil {
                try await Task.sleep(for: .milliseconds(20))
                text = try? await web.evaluateJavaScript("document.getElementById('m') && document.getElementById('m').textContent",
                                                         in: nil, contentWorld: .defaultClient) as? String
            }
            XCTAssertEqual(text, "Hello from the message", "\(policy)")
        }
    }

    private func exceptImagesRules() throws -> [[String: Any]] {
        let obj = try JSONSerialization.jsonObject(with: Data(EmailContentRuleList.exceptImagesJSON.utf8))
        let rules = try XCTUnwrap(obj as? [[String: Any]])
        XCTAssertEqual(rules.count, 3, "the everything-but-images block, the cleartext-image block, then frames")
        return rules
    }
}
