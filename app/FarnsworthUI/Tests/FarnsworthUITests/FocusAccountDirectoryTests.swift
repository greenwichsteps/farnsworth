import XCTest
@testable import FarnsworthUI
import MailStore

/// The account list the Focus filter offers in System Settings (GRE-635). The intent reads only this,
/// never the database.
@MainActor
final class FocusAccountDirectoryTests: XCTestCase {
    private let personal = Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0)
    private let work = Account(id: "second", email: "work@example.com", sortIndex: 1, nickname: "Work")

    func testARoundTripKeepsEachAccountsIdAndTitle() {
        let directory = FocusAccountDirectory.transient()
        directory.save([personal, work])
        XCTAssertEqual(directory.load(), [
            .init(id: Account.migratedID, title: "personal@example.com"),
            .init(id: "second", title: "Work"),
        ])
    }

    func testNothingSavedIsAnEmptyList() {
        XCTAssertEqual(FocusAccountDirectory.transient().load(), [])
    }

    func testTheOrderIsTheOrderSaved() {
        let directory = FocusAccountDirectory.transient()
        directory.save([work, personal])
        XCTAssertEqual(directory.load().map(\.id), ["second", Account.migratedID])
    }

    func testARemovedAccountDropsOut() {
        let directory = FocusAccountDirectory.transient()
        directory.save([personal, work])
        directory.save([personal])
        XCTAssertEqual(directory.load().map(\.id), [Account.migratedID])
        XCTAssertEqual(directory.entries(for: ["second", Account.migratedID]).map(\.id), [Account.migratedID])
    }

    func testEntriesKeepTheOrderAsked() {
        let directory = FocusAccountDirectory.transient()
        directory.save([personal, work])
        XCTAssertEqual(directory.entries(for: ["second", Account.migratedID]).map(\.id), ["second", Account.migratedID])
    }

    func testReloadingAccountsWritesTheDirectoryInSidebarOrder() async throws {
        let store = try MailStore()
        try await store.upsertAccount(work)
        try await store.upsertAccount(personal)
        let directory = FocusAccountDirectory.transient()
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient(),
                                   focusPauseDefaults: .transient(), focusAccountDirectory: directory)
        await c.reloadAccounts()
        XCTAssertEqual(directory.load().map(\.id), [Account.migratedID, "second"])
    }
}
