import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class OutboxModelTests: XCTestCase {
    final class FakeOutboxing: Outboxing, @unchecked Sendable {
        var stored: [OutboxUIEntry]; var retried: String?; var cancelled: String?
        /// Every `accounts` set `entries(accounts:)` was called with, in order (GRE-205 fix wave I1) --
        /// what proves the scope is actually threaded through rather than dropped at this seam.
        var requestedAccounts: [Set<String>] = []
        init(_ e: [OutboxUIEntry]) { stored = e }
        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?, attachments: [ComposeAttachment], inReplyTo: String?, references: [String], threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String { "" }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String, sendAfter: Date?, accountId: String) async throws -> String { "" }
        func flush() async -> [AccountSyncFailure] { [] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
        func undo(id: String) async -> Bool { false }
        func retry(id: String) async { retried = id }
        func cancel(id: String) async { cancelled = id; stored.removeAll { $0.id == id } }
        var cancelRefused: OutboxTakeBack?
        func cancelOutcome(id: String) async -> OutboxTakeBack {
            if let cancelRefused { cancelled = id; return cancelRefused }
            await cancel(id: id); return .done
        }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] {
            requestedAccounts.append(accounts)
            return stored
        }
    }
    func testLoadPopulatesEntries() async {
        let ob = FakeOutboxing([OutboxUIEntry(id: "1", to: "a@b", subject: "Hi", status: "failed", error: "x")])
        let m = OutboxModel(outbox: ob); await m.load(accounts: [Account.migratedID])
        XCTAssertEqual(m.entries.count, 1); XCTAssertEqual(m.entries.first?.status, "failed")
    }
    func testRetryAndCancelCallThrough() async {
        let ob = FakeOutboxing([OutboxUIEntry(id: "1", to: "a@b", subject: "Hi", status: "failed", error: nil)])
        let m = OutboxModel(outbox: ob); await m.load(accounts: [Account.migratedID])
        await m.retry(id: "1", accounts: [Account.migratedID]); XCTAssertEqual(ob.retried, "1")
        await m.cancel(id: "1", accounts: [Account.migratedID])
        XCTAssertEqual(ob.cancelled, "1"); XCTAssertTrue(m.entries.isEmpty)
    }

    /// Review 3-compose-send #8: Cancel deletes the message permanently, so it is never offered on a
    /// row being sent, and the model refuses it there too.
    func testCancelIsNotOfferedOrRunOnARowBeingSent() async {
        let sending = OutboxUIEntry(id: "1", to: "a@b", subject: "Hi", status: "sending", error: nil)
        XCTAssertFalse(OutboxModel.canCancel(sending))
        XCTAssertTrue(OutboxModel.canCancel(OutboxUIEntry(id: "2", to: "a@b", subject: "Hi", status: "failed", error: nil)))
        let ob = FakeOutboxing([sending])
        let m = OutboxModel(outbox: ob); await m.load(accounts: [Account.migratedID])
        await m.cancel(id: "1", accounts: [Account.migratedID])
        XCTAssertNil(ob.cancelled)
    }

    /// The confirmation says what Cancel does: deleted for good, not moved to Trash.
    /// Final review I2: a Cancel refused because another copy is open says so; the row stays listed.
    func testARefusedCancelSaysWhyAndTheRowStays() async {
        let ob = FakeOutboxing([OutboxUIEntry(id: "a", to: "x", subject: "s", status: "failed", error: "e")])
        ob.cancelRefused = .refused(anotherCopy: true)
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        await m.cancel(id: "a", accounts: [Account.migratedID])
        XCTAssertEqual(m.notice, OutboxModel.cancelRefusedAnotherCopy)
        XCTAssertEqual(m.entries.map(\.id), ["a"])
    }

    func testACancelThatLostTheRaceSaysSo() async {
        let ob = FakeOutboxing([OutboxUIEntry(id: "a", to: "x", subject: "s", status: "failed", error: "e")])
        ob.cancelRefused = .tooLate
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        await m.cancel(id: "a", accounts: [Account.migratedID])
        XCTAssertEqual(m.notice, OutboxModel.cancelTooLate)
    }

    func testACancelThatWorkedClearsAnEarlierNotice() async {
        let ob = FakeOutboxing([OutboxUIEntry(id: "a", to: "x", subject: "s", status: "failed", error: "e"),
                                OutboxUIEntry(id: "b", to: "x", subject: "s", status: "failed", error: "e")])
        ob.cancelRefused = .refused(anotherCopy: false)
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        await m.cancel(id: "a", accounts: [Account.migratedID])
        ob.cancelRefused = nil
        await m.cancel(id: "b", accounts: [Account.migratedID])
        XCTAssertNil(m.notice)
    }

    func testTheCancelConfirmationSaysItIsPermanent() {
        XCTAssertTrue(OutboxModel.cancelConfirmationMessage.contains("permanently"))
        XCTAssertTrue(OutboxModel.cancelConfirmationMessage.contains("not moved to Trash"))
    }

    /// GRE-205 fix wave I1. `entries(accounts:)` used to be unscoped while the sidebar's Outbox badge
    /// (`MailStore.outboxCount(accounts:)`) was already scoped, so a failed send outside the current
    /// scope kept the badge at zero -- the Outbox row never drew, and its Retry/Cancel were unreachable
    /// from any scope. This pins that the scope the CALLER passes is exactly what reaches the seam,
    /// never widened to "every account" underneath it.
    func testLoadAndReloadsAfterRetryAndCancelUseTheScopeTheyAreGiven() async {
        let ob = FakeOutboxing([OutboxUIEntry(id: "1", to: "a@b", subject: "Hi", status: "failed", error: nil)])
        let m = OutboxModel(outbox: ob)

        await m.load(accounts: ["second"])
        await m.retry(id: "1", accounts: ["second"])
        await m.cancel(id: "1", accounts: ["second"])

        XCTAssertEqual(ob.requestedAccounts, [["second"], ["second"], ["second"]],
                       "every read after load, retry and cancel must use the scope it was given, " +
                       "not widen back to every account")
    }
}
