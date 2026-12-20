import XCTest
@testable import FarnsworthUI
import MailStore

/// Matched messages to conversations, for search with threading on (GRE-448 §8.1).
final class SearchCollapseTests: XCTestCase {
    let a = "a"

    private func ref(_ id: String, _ account: String? = nil) -> MessageRef {
        MessageRef(accountId: account ?? a, id: id)
    }

    func testOneConversationPerThreadInFirstAppearanceOrder() {
        // Fails if repeats are kept (t1 twice) or the order is re-sorted here instead of by the store.
        let threadOf: [MessageRef: String] = [ref("m1"): "t1", ref("m2"): "t1", ref("m3"): "t2", ref("m4"): "t3"]

        let threads = SearchCollapse.threadRefs(messages: ["m3", "m1", "m2", "m4"].map { ref($0) }, threadOf: threadOf)

        XCTAssertEqual(threads, ["t2", "t1", "t3"].map { ref($0) })
    }

    func testAMessageWithNoKnownThreadIsSkipped() {
        // Fails if an unmapped id crashes or yields an empty thread id.
        let threads = SearchCollapse.threadRefs(messages: [ref("not-ingested"), ref("m1")], threadOf: [ref("m1"): "t1"])

        XCTAssertEqual(threads, [ref("t1")])
    }

    /// GRE-205: a colliding message id must resolve through its OWN account's entry in `threadOf`,
    /// never the other account's. A bare-id dictionary could not even represent this fixture -- both
    /// accounts' "M" would collapse into one key -- which is exactly the defect the pair key closes.
    func testACollidingMessageIdResolvesThroughItsOwnAccount() {
        let threadOf: [MessageRef: String] = [ref("M", "a"): "T-a", ref("M", "b"): "T-b"]

        let threads = SearchCollapse.threadRefs(messages: [ref("M", "b")], threadOf: threadOf)

        XCTAssertEqual(threads, [ref("T-b", "b")])
    }
}
