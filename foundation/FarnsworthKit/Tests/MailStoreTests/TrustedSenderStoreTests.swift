import XCTest
@testable import MailStore

/// The device-local list of senders whose remote images always load (GRE-188 §7.3).
final class TrustedSenderStoreTests: XCTestCase {
    func testTrustListsInAddressOrderAndUntrustRemoves() async throws {
        let s = try MailStore()
        try await s.trustSender(address: "b@x.com")
        try await s.trustSender(address: "a@x.com")
        let listed = try await s.trustedSenders()
        XCTAssertEqual(listed, ["a@x.com", "b@x.com"])

        try await s.untrustSender(address: "a@x.com")
        let afterRemove = try await s.trustedSenders()
        XCTAssertEqual(afterRemove, ["b@x.com"])
    }

    func testTrustingTheSameAddressTwiceKeepsOneRow() async throws {
        let s = try MailStore()
        try await s.trustSender(address: "a@x.com")
        try await s.trustSender(address: "a@x.com")
        let listed = try await s.trustedSenders()
        XCTAssertEqual(listed, ["a@x.com"])
    }

    /// Trust is by exact address, compared without case (§7.1): the reading pane lowercases the From
    /// address, so a mixed-case row would never match. Fails if the store keeps the caller's case.
    func testAddressesAreStoredLowercasedAndTrimmed() async throws {
        let s = try MailStore()
        try await s.trustSender(address: " Alice@Example.COM ")
        let listed = try await s.trustedSenders()
        XCTAssertEqual(listed, ["alice@example.com"])

        try await s.untrustSender(address: "ALICE@example.com")
        let afterRemove = try await s.trustedSenders()
        XCTAssertEqual(afterRemove, [])
    }

    func testAnEmptyAddressIsNeverTrusted() async throws {
        let s = try MailStore()
        try await s.trustSender(address: "  ")
        let listed = try await s.trustedSenders()
        XCTAssertEqual(listed, [])
    }
}
