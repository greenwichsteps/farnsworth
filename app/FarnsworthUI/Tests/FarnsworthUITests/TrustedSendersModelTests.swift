import XCTest
@testable import FarnsworthUI
import MailStore

/// Settings > General > Trusted senders (GRE-188 §7.4).
@MainActor
final class TrustedSendersModelTests: XCTestCase {
    func testLoadListsTheStoresTrustedSenders() async throws {
        let s = try MailStore()
        try await s.trustSender(address: "b@x.com")
        try await s.trustSender(address: "a@x.com")
        let model = TrustedSendersModel()

        await model.load(from: s)

        XCTAssertEqual(model.senders, ["a@x.com", "b@x.com"])
    }

    /// Fails if Remove only hides the row: the next message from that sender must ask again.
    func testRemoveUntrustsTheSenderAndRefreshesTheList() async throws {
        let s = try MailStore()
        try await s.trustSender(address: "a@x.com")
        try await s.trustSender(address: "b@x.com")
        let model = TrustedSendersModel()
        await model.load(from: s)

        await model.remove("a@x.com", from: s)

        XCTAssertEqual(model.senders, ["b@x.com"])
        let stored = try await s.trustedSenders()
        XCTAssertEqual(stored, ["b@x.com"])
    }

    /// The Settings window can open before the mailbox window has opened the store.
    ///
    /// Loaded from a real store FIRST, so the empty result is the nil store's answer and not the list's
    /// initial value: asserting on a fresh model could never fail.
    func testWithoutAStoreTheListIsEmpty() async throws {
        let s = try MailStore()
        try await s.trustSender(address: "a@x.com")
        let model = TrustedSendersModel()
        await model.load(from: s)
        XCTAssertEqual(model.senders, ["a@x.com"])

        await model.load(from: nil)

        XCTAssertEqual(model.senders, [])
    }
}
