import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-578 review I1: a reopened mailbox window must get the SAME store, or the Spotlight change log
/// (triggers on the first store's writer) stops seeing its writes.
@MainActor
final class MailStoreRegistryTests: XCTestCase {
    private static func key() -> QueueProtection { .ephemeral() }

    func testTheSameFileGivesTheSameStoreAndTrackingSeesItsWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-registry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mail.sqlite")
        let first = try MailStoreRegistry.store(at: url, queue: Self.key)
        try await first.startTrackingIndexChanges()
        // The second window's build.
        // The key is read once, with the store: a second window does not reach the keychain.
        let second = try MailStoreRegistry.store(at: dir.appendingPathComponent("./mail.sqlite"),
                                                 queue: { XCTFail("asked for the key again"); return Self.key() })
        XCTAssertTrue(first === second)
        try await second.upsertThreads([Thread(id: "t")])
        try await second.upsertMessages([Message(id: "m", threadId: "t", internalDate: Date())])
        let pending = try await first.pendingIndexChanges(limit: 10)
        XCTAssertEqual(pending.map(\.ref), [MessageRef(accountId: Account.migratedID, id: "m")])
    }

    func testAnotherFileGetsItsOwnStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-registry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try MailStoreRegistry.store(at: dir.appendingPathComponent("a.sqlite"), queue: Self.key)
        let b = try MailStoreRegistry.store(at: dir.appendingPathComponent("b.sqlite"), queue: Self.key)
        XCTAssertFalse(a === b)
    }
}
