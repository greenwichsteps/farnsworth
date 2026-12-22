import XCTest
import GRDB
import CryptoKit
import GmailAPI
@testable import MailStore
@testable import GmailSync

final class KeychainQueueLedgerTests: XCTestCase {
    final class FakeKeychain: ProbingSecretStore, @unchecked Sendable {
        var items: [String: String] = [:]
        var forced: KeychainStore.Probe?
        func probe(_ account: String) -> KeychainStore.Probe { forced ?? (items[account] == nil ? .absent : .present) }
        func get(_ account: String) -> String? { forced == nil ? items[account] : nil }
        func set(_ value: String, account: String) -> Bool { items[account] = value; return true }
        func delete(_ account: String) { items[account] = nil }
        func listAccounts(withPrefix prefix: String) -> [String]? {
            forced == nil ? items.keys.filter { $0.hasPrefix(prefix) } : nil
        }
    }

    func testTheLedgerRoundTrips() {
        let k = FakeKeychain()
        let ledger = KeychainQueueLedger(store: k)
        XCTAssertEqual(ledger.load(), .absent)
        let rows = ["a": QueueLedgerRow(accountId: "acct"), "b": QueueLedgerRow(accountId: "acct", messageId: "m1")]
        XCTAssertTrue(ledger.save(rows, generation: 1))
        XCTAssertEqual(ledger.load(), .rows(rows, generation: 1))
        XCTAssertTrue(ledger.save([:], generation: 2))
        XCTAssertEqual(ledger.load(), .rows([:], generation: 2))
    }

    /// The generation (design 2026-12-21, section 3) lives in the same item as the rows, so one
    /// read gives both; a value written before it existed reads as generation 0.
    func testTheGenerationIsKeptInTheSameItem() {
        let k = FakeKeychain()
        let ledger = KeychainQueueLedger(store: k)
        XCTAssertTrue(ledger.save(["a": QueueLedgerRow(accountId: "acct")], generation: 41))
        XCTAssertEqual(k.items.count, 1)
        XCTAssertEqual(ledger.load(), .rows(["a": QueueLedgerRow(accountId: "acct")], generation: 41))
        k.items[KeychainQueueLedger.account] = "a\tacct\t"
        XCTAssertEqual(ledger.load(), .rows(["a": QueueLedgerRow(accountId: "acct")], generation: 0))
    }

    /// The whole path an install takes: the first launch makes the key (no row is signed yet) and
    /// queues a send; the next reads the key and the ledger and still sends it.
    func testAnInstallKeepsItsQueueAcrossLaunches() async throws {
        let k = FakeKeychain()
        let q = try DatabaseQueue()
        let (first, firstOutcome) = QueueProtection.fromKeychain(store: k)
        XCTAssertEqual(firstOutcome, .absent)
        let s = try MailStore(q, queue: first)
        XCTAssertEqual(s.queueProtectionMode, .protected)
        XCTAssertNotNil(k.items[QueueSigningKey.account], "no key was made for an empty queue")
        try await s.insertOutbox(OutboxEntry(id: "o1", draftId: "d1", threadId: nil, toSummary: "a", subject: "s",
                                             status: "queued", attempts: 0, lastError: nil, createdAt: Date()))
        let (second, secondOutcome) = QueueProtection.fromKeychain(store: k)
        guard case .read = secondOutcome else { return XCTFail("expected the same key") }
        let o = try await MailStore(q, queue: second).outboxEntries()
        XCTAssertEqual(o.map(\.id), ["o1"])
    }

    /// Design section 4 (builder check 3): with no key in the keychain but signed rows in the store,
    /// the key was lost, not never made. None is made; queued sends wait as "Needs your OK", queued
    /// changes wait, and the user is told once.
    func testAMissingKeyWithSignedRowsMakesNoneAndLeavesTheQueueWaiting() async throws {
        let k = FakeKeychain()
        let q = try DatabaseQueue()
        let (first, _) = QueueProtection.fromKeychain(store: k)
        let s = try MailStore(q, queue: first)
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.insertOutbox(OutboxEntry(id: "o1", draftId: "d1", threadId: nil, toSummary: "a", subject: "s",
                                             status: "queued", attempts: 0, lastError: nil, createdAt: Date()))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        k.items[QueueSigningKey.account] = nil                       // the key is gone
        let (lost, outcome) = QueueProtection.fromKeychain(store: k)
        XCTAssertEqual(outcome, .absent)
        let blind = try MailStore(q, queue: lost)
        XCTAssertNil(k.items[QueueSigningKey.account], "a key was made while signed rows exist")
        XCTAssertEqual(blind.queueProtectionMode, .keyUnreadable)
        let sendable = try await blind.outboxEntries()
        XCTAssertTrue(sendable.isEmpty)
        let listed = try await blind.outboxListing()
        XCTAssertEqual(listed.first?.needsYourOK, true)
        let changes = try await blind.pendingMutations()
        XCTAssertTrue(changes.isEmpty)
        let left = try await q.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutation") }
        XCTAssertEqual(left, 1, "a change was removed because the key was missing")
        XCTAssertEqual(blind.takeQueueNotices(), [.protectionUnreadable])
    }

    func testWithoutTheGroupTheProtectionIsForThisProcessOnly() {
        let k = FakeKeychain(); k.forced = .other
        let (p, outcome) = QueueProtection.fromKeychain(store: k)
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertEqual(p.mode, .temporary)
        XCTAssertTrue(k.items.isEmpty)
    }

    /// M5: a build with no entitlement for the group runs its queue unprotected; a corrupt key gives a
    /// stand-in key that says so.
    func testNoEntitlementIsUnprotectedAndACorruptKeyIsSaidSo() {
        let k = FakeKeychain(); k.forced = .missingEntitlement
        XCTAssertEqual(QueueProtection.fromKeychain(store: k).0.mode, .unprotected)
        let c = FakeKeychain(); c.items[QueueSigningKey.account] = "not a key"
        let (p, outcome) = QueueProtection.fromKeychain(store: c)
        XCTAssertEqual(outcome, .corrupt)
        XCTAssertEqual(p.mode, .keyUnreadable)
        XCTAssertEqual(c.items[QueueSigningKey.account], "not a key")
    }

    /// Reserved ids (taken before their rows exist) survive the keychain's encoding.
    /// Security review of the merge (2026-12-21): a message id comes from the mail store, which a
    /// program can write. One holding a newline and tabs must stay one row on reload, never add a
    /// live id (which would let a saved copy of a used, signed row pass again), a generation line,
    /// or a reserved row.
    func testFieldsFromTheStoreCannotForgeLedgerLines() {
        let k = FakeKeychain()
        let ledger = KeychainQueueLedger(store: k)
        let hostile = "m1\nREPLAYED-ID\tprimary\t\n#generation\t99"
        let rows = ["a": QueueLedgerRow(accountId: "acct", messageId: hostile),
                    "b": QueueLedgerRow(accountId: "x\ty\n#generation\t7", messageId: "@123"),
                    "c\td": QueueLedgerRow(accountId: "acct", messageId: "%41")]
        XCTAssertTrue(ledger.save(rows, generation: 3))
        XCTAssertEqual(ledger.load(), .rows(rows, generation: 3))
    }

    /// A ledger written before field encoding (plain UUIDs, account ids, hex message ids) reads
    /// back unchanged.
    func testALedgerWrittenBeforeEncodingStillReads() {
        let k = FakeKeychain()
        k.items[KeychainQueueLedger.account] =
            "#generation\t5\n6F1C-AB\tprimary\t18f2a\nC0FFEE\t\t@1797920000\nD00D\tC5C0A30C-78B9\t"
        XCTAssertEqual(KeychainQueueLedger(store: k).load(), .rows([
            "6F1C-AB": QueueLedgerRow(accountId: "primary", messageId: "18f2a"),
            "C0FFEE": .reserved(at: Date(timeIntervalSince1970: 1797920000)),
            "D00D": QueueLedgerRow(accountId: "C5C0A30C-78B9"),
        ], generation: 5))
    }

    func testReservedRowsRoundTrip() {
        let k = FakeKeychain()
        let ledger = KeychainQueueLedger(store: k)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = ["r": QueueLedgerRow.reserved(at: at), "a": QueueLedgerRow(accountId: "acct", messageId: "m")]
        XCTAssertTrue(ledger.save(rows, generation: 3))
        XCTAssertEqual(ledger.load(), .rows(rows, generation: 3))
    }
}
