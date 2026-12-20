import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-518 item 5: the From picker asks every OTHER account for its send-as addresses at compose open.
/// It asked one after another, so each account added a full round trip to the time before the window
/// was ready. Three accounts, because with two there is only one other account and nothing to overlap.
@MainActor
final class SendAsFetchTests: XCTestCase {
    /// Records how many `addresses` calls are in flight at once. Each holds briefly, so calls that are
    /// genuinely concurrent overlap and sequential ones never do.
    actor OverlapSendAs: SendAsListing {
        private(set) var peakInFlight = 0
        private var inFlight = 0
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            inFlight += 1
            peakInFlight = max(peakInFlight, inFlight)
            try await Task.sleep(for: .milliseconds(50))
            inFlight -= 1
            return [SendAsIdentity(email: "\(accountId)@x.com", isPrimary: true)]
        }
    }

    private func threeAccountStore() async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in [Account.migratedID, "b", "c"].enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: i))
        }
        return s
    }

    func testTheOtherAccountsAreAskedAtOnceAndListedInSidebarOrder() async throws {
        let sendAs = OverlapSendAs()
        let m = await ComposeModel(intent: .new(to: "", accountId: Account.migratedID), store: try await threeAccountStore(),
                                   composing: ComposeModelTests.FakeComposing(), sendAs: sendAs)

        let peak = await sendAs.peakInFlight
        XCTAssertEqual(peak, 2, "b and c were asked one after the other")
        XCTAssertEqual(m.identityGroups.map(\.accountId), [Account.migratedID, "b", "c"],
                       "concurrency must not reorder the picker: the sending account, then sidebar order")
        XCTAssertEqual(m.identityGroups.map { $0.identities.map(\.email) }, [["\(Account.migratedID)@x.com"], ["b@x.com"], ["c@x.com"]])
    }
}
