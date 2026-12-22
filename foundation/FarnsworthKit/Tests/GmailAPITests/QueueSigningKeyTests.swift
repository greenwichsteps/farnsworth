import XCTest
@testable import GmailAPI

/// The key that signs queued sends and changes (security review 2026-12-18 #7.4). It must be made
/// once and then only ever read: a new key would refuse every row already queued.
final class QueueSigningKeyTests: XCTestCase {
    final class FakeStore: ProbingSecretStore, @unchecked Sendable {
        var items: [String: String] = [:]
        var forced: KeychainStore.Probe?
        var refusesWrites = false
        private(set) var writes = 0
        func probe(_ account: String) -> KeychainStore.Probe {
            forced ?? (items[account] == nil ? .absent : .present)
        }
        func get(_ account: String) -> String? { forced == nil ? items[account] : nil }
        var onSet: ((String) -> Void)?
        func set(_ value: String, account: String) -> Bool {
            onSet?(account)
            writes += 1
            guard !refusesWrites else { return false }
            items[account] = value; return true
        }
        func delete(_ account: String) { items[account] = nil }
        func listAccounts(withPrefix prefix: String) -> [String]? { items.keys.filter { $0.hasPrefix(prefix) } }
    }

    private let bytes = Data(repeating: 7, count: 32)

    func testAKeyIsMadeInTheSharedGroupOnlyWhenAsked() {
        let shared = FakeStore()
        XCTAssertEqual(QueueSigningKey.load(shared: shared), .absent)
        XCTAssertEqual(shared.writes, 0, "reading made a key")
        XCTAssertEqual(QueueSigningKey.create(shared: shared, random: { self.bytes }), bytes)
        XCTAssertEqual(shared.items[QueueSigningKey.account], bytes.base64EncodedString())
    }

    func testALaterLaunchReadsTheSameKey() {
        let shared = FakeStore()
        shared.items[QueueSigningKey.account] = bytes.base64EncodedString()
        XCTAssertEqual(QueueSigningKey.load(shared: shared), .read(bytes))
        XCTAssertEqual(shared.writes, 0)
    }

    /// `create` never writes over an item that exists, or one it cannot see.
    func testCreateNeverOverwritesAKey() {
        let shared = FakeStore()
        shared.items[QueueSigningKey.account] = bytes.base64EncodedString()
        XCTAssertNil(QueueSigningKey.create(shared: shared, random: { Data(count: 32) }))
        shared.forced = .locked
        XCTAssertNil(QueueSigningKey.create(shared: shared, random: { Data(count: 32) }))
        XCTAssertEqual(shared.writes, 0)
    }

    /// A locked keychain is not an empty one: writing a new key there would overwrite the real one.
    func testALockedKeychainIsNeverOverwritten() {
        let shared = FakeStore()
        shared.items[QueueSigningKey.account] = bytes.base64EncodedString()
        shared.forced = .locked
        XCTAssertEqual(QueueSigningKey.load(shared: shared), .unavailable)
        XCTAssertEqual(shared.writes, 0)
    }

    /// Review of signed-queue, hole 2: a build without the shared group (an outside, ad-hoc build)
    /// gets NO durable key. The login keychain is not consulted: any program of the user can plant
    /// an item there whose value it knows, and forge MACs with it.
    func testWithoutTheSharedGroupThereIsNoDurableKey() {
        let shared = FakeStore()
        shared.forced = .other
        XCTAssertEqual(QueueSigningKey.load(shared: shared), .unavailable)
        XCTAssertNil(QueueSigningKey.create(shared: shared, random: { self.bytes }))
        XCTAssertEqual(shared.writes, 0, "an unreadable shared item must not be written over")
    }

    func testAKeyThatCannotBeKeptIsNotReturned() {
        let shared = FakeStore()
        shared.refusesWrites = true
        XCTAssertNil(QueueSigningKey.create(shared: shared, random: { self.bytes }))
    }

    /// Fix round 2026-12-20 (M5): a stored key that is not a key is reported as such, so the app can
    /// say so, and it is never replaced (a new key would refuse every row already queued).
    func testAMalformedStoredKeyIsReportedAndKept() {
        let shared = FakeStore()
        shared.items[QueueSigningKey.account] = "not a key"
        XCTAssertEqual(QueueSigningKey.load(shared: shared), .corrupt)
        XCTAssertNil(QueueSigningKey.create(shared: shared, random: { self.bytes }))
        XCTAssertEqual(shared.items[QueueSigningKey.account], "not a key")
    }

    /// M5: a build without the keychain group (errSecMissingEntitlement) is told apart from a keychain
    /// that failed this once, so the app can run its queue unprotected rather than refuse it forever.
    func testAMissingEntitlementIsReportedAsSuch() {
        let shared = FakeStore()
        shared.forced = .missingEntitlement
        XCTAssertEqual(QueueSigningKey.load(shared: shared), .noEntitlement)
        XCTAssertEqual(shared.writes, 0)
        XCTAssertEqual(KeychainStore.Probe.classify(errSecMissingEntitlement), .missingEntitlement)
    }
}
