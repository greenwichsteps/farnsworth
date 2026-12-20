import XCTest
import GRDB
import MailStore
@testable import FarnsworthUI

@MainActor
final class AccountServicesSettingsTests: XCTestCase {
    struct Refused: LocalizedError {
        var errorDescription: String? { "signed in as a different mailbox" }
    }

    actor Connects: AccountManaging {
        private(set) var connected: [(String, Set<GoogleService>)] = []
        var failure: Error?
        func setFailure(_ e: Error) { failure = e }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {
            if let failure { throw failure }
            connected.append((id, services))
        }
    }

    /// A `connect` that waits until released, standing in for the Google page left open.
    actor SlowConnects: AccountManaging {
        private(set) var calls: [(String, Set<GoogleService>)] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        /// Once released, later calls return at once, so a broken guard cannot hang a test.
        private var released = false
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {
            calls.append((id, services))
            if released { return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func releaseAll() { released = true; waiting.forEach { $0.resume() }; waiting = [] }
        var callCount: Int { calls.count }
    }

    /// A `connect` that suspends until cancelled (the Google page closed, the loopback wait resolving
    /// on cancellation, GRE-270). `writing` is done just before it returns, as the real one writes the
    /// grant; `thenFail` is thrown after that.
    actor Suspending: AccountManaging {
        private(set) var calls = 0
        var writing: (@Sendable () async throws -> Void)?
        var thenFail: Error?
        var holdUntilCancelled = true
        var ignoreCancel = false
        func configure(writing: (@Sendable () async throws -> Void)?, thenFail: Error?, hold: Bool,
                       ignoreCancel: Bool = false) {
            self.writing = writing; self.thenFail = thenFail; holdUntilCancelled = hold
            self.ignoreCancel = ignoreCancel
        }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {
            calls += 1
            if holdUntilCancelled {
                if ignoreCancel { try? await Task.sleep(for: .seconds(60)) }   // adopted anyway
                else { try await Task.sleep(for: .seconds(60)) }
            }
            try await writing?()
            if let thenFail { throw thenFail }
        }
    }

    /// Records, each time `connecting["a"]` empties, whether account a's row then says Calendar is on.
    @MainActor final class ConnectingWatcher {
        let model: AccountsSettingsModel
        private(set) var snapshots: [Bool] = []
        init(_ model: AccountsSettingsModel) { self.model = model }
        func watch() {
            withObservationTracking { _ = model.connecting } onChange: { [self] in
                Task { @MainActor in
                    if model.connecting["a"] == nil {
                        snapshots.append(model.rows.first { $0.id == "a" }!.services.contains(.calendar))
                    }
                    watch()
                }
            }
        }
    }

    private func waitFor(seconds: Double = 2, _ predicate: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while await !predicate() && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "b", email: "b@example.com", sortIndex: 1))
        return s
    }

    func testTurningOnConnectsThatAccountOnly() async throws {
        let s = try await store(); let accounts = Connects()
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.calendar, on: true, id: "b")
        let connected = await accounts.connected
        XCTAssertEqual(connected.map(\.0), ["b"]); XCTAssertEqual(connected.map(\.1), [[.calendar]])
    }

    func testTurningOffSwitchesOffWithoutGoogleAndAddsNoNote() async throws {
        let s = try await store()
        try await s.setEnabledServices(id: "a", [.contacts])
        try await s.setGrantedScopes(id: "a", AccountServices.requestedScopes([.contacts]))
        let m = AccountsSettingsModel(store: s, accounts: Connects())
        await m.load()
        await m.setService(.contacts, on: false, id: "a")
        let services = try await s.account(id: "a")?.services
        XCTAssertEqual(services, [])
        // Switched off while Google still lists it: no note (founder, 2026-11-04).
        XCTAssertEqual(m.rows.first { $0.id == "a" }!.serviceNotes, [:])
    }

    func testAServiceOnButNotGrantedSaysSo() async throws {
        let s = try await store()
        try await s.setEnabledServices(id: "a", [.calendar])
        try await s.setGrantedScopes(id: "a", AccountServices.gmailScopes)
        let m = AccountsSettingsModel(store: s, accounts: Connects())
        await m.load()
        XCTAssertEqual(m.rows.first { $0.id == "a" }!.serviceNotes[.calendar], "Google did not grant access.")
    }

    func testACancelledConnectChangesNothingAndSaysNothing() async throws {
        let s = try await store(); let accounts = Connects(); await accounts.setFailure(CancellationError())
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.calendar, on: true, id: "a")
        let services = try await s.account(id: "a")?.services
        XCTAssertEqual(services, [])
        XCTAssertFalse(m.rows.first { $0.id == "a" }!.services.contains(.calendar))
        XCTAssertNil(m.errorMessage)
    }

    func testAnyOtherConnectErrorShowsItsDescription() async throws {
        let s = try await store(); let accounts = Connects(); await accounts.setFailure(Refused())
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.calendar, on: true, id: "a")
        XCTAssertEqual(m.errorMessage, "signed in as a different mailbox")
        let services = try await s.account(id: "a")?.services
        XCTAssertEqual(services, [])
    }

    func testARowCarriesItsServicesThroughARefresh() async throws {
        let s = try await store()
        try await s.setEnabledServices(id: "a", [.contacts])
        let m = AccountsSettingsModel(store: s, accounts: Connects())
        await m.load()
        m.refreshStates()
        XCTAssertEqual(m.rows.first { $0.id == "a" }!.services, [.contacts])
    }

    // MARK: GRE-383 final review fixes

    /// A double click, or the switch flipped again while Google's page is open, must not open a second
    /// page; the switch reads on (pending) meanwhile. The other service can still be connected.
    func testASecondConnectForTheSameServiceIsIgnoredWhileOneIsOpen() async throws {
        let s = try await store(); let accounts = SlowConnects()
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        let first = Task { await m.setService(.calendar, on: true, id: "a") }
        await waitFor { await accounts.callCount == 1 }
        XCTAssertEqual(m.connecting["a"], [.calendar], "pending: the pane shows it on and disabled")
        // In a task, so a broken guard fails the count instead of hanging on the fake.
        let repeated = Task { await m.setService(.calendar, on: true, id: "a") }
        await waitFor(seconds: 0.2) { await accounts.callCount > 1 }
        let afterRepeat = await accounts.callCount
        XCTAssertEqual(afterRepeat, 1, "the repeat opened a second Google page")
        let other = Task { await m.setService(.calendar, on: true, id: "b") }
        await waitFor { await accounts.calls.contains { $0.0 == "b" } }
        await accounts.releaseAll()
        await first.value; await repeated.value; await other.value
        XCTAssertNil(m.connecting["a"]); XCTAssertNil(m.connecting["b"])
        let calls = await accounts.calls
        XCTAssertEqual(calls.map(\.0), ["a", "b"])
    }

    /// Minor 7: a service switched off but still granted at Google goes back on without asking Google.
    func testTurningOnAServiceGoogleStillGrantsDoesNotAskGoogle() async throws {
        let s = try await store(); let accounts = Connects()
        try await s.setGrantedScopes(id: "a", AccountServices.requestedScopes([.contacts]))
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.contacts, on: true, id: "a")
        let connected = await accounts.connected
        XCTAssertTrue(connected.isEmpty, "went to Google for a scope it already holds")
        let services = try await s.account(id: "a")?.services
        XCTAssertEqual(services, [.contacts])
        XCTAssertEqual(m.rows.first { $0.id == "a" }!.services, [.contacts])
    }

    /// Minor 8: the Add Account sheet starts with every service on each time, not with the last choice.
    func testTheAddSheetStartsWithEveryServiceOnEachTime() async throws {
        let m = AccountsSettingsModel(store: try await store(), accounts: Connects())
        m.beginAdd()
        XCTAssertEqual(m.addServices, Set(GoogleService.allCases))
        m.addServices = []
        m.beginAdd()
        XCTAssertEqual(m.addServices, Set(GoogleService.allCases), "the last choice carried over")
    }

    /// GRE-381: the Contacts switch reaches the mailbox's photos in both directions, naming the
    /// account and the new state (on refreshes that account at once; off reloads so photos vanish).
    func testTheContactsSwitchReportsEachChange() async throws {
        let s = try await store()
        try await s.setGrantedScopes(id: "a", AccountServices.requestedScopes([.contacts]))
        let m = AccountsSettingsModel(store: s, accounts: Connects())
        var changes: [String] = []
        m.onContactsChanged = { id, on in changes.append("\(id):\(on)") }
        await m.load()
        await m.setService(.contacts, on: true, id: "a")
        await m.setService(.contacts, on: false, id: "a")
        await m.setService(.calendar, on: true, id: "b")
        XCTAssertEqual(changes, ["a:true", "a:false"])
    }

    /// A Contacts switch that did not change anything (Google refused) reports nothing.
    func testARefusedContactsConnectReportsNothing() async throws {
        let s = try await store(); let accounts = Connects()
        await accounts.setFailure(Refused())
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        var changes = 0
        m.onContactsChanged = { _, _ in changes += 1 }
        await m.load()
        await m.setService(.contacts, on: true, id: "a")
        XCTAssertEqual(changes, 0)
    }

    // MARK: GRE-560 Connect follow-ups

    /// Item 1: Cancel stops waiting on Google. The switch reads off again, nothing is written, no
    /// error shows, and the Contacts closure does not fire (nothing changed).
    func testCancellingAConnectClearsItAndChangesNothing() async throws {
        let s = try await store(); let accounts = Suspending()
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        var changes = 0
        m.onContactsChanged = { _, _ in changes += 1 }
        await m.load()
        var finished = false
        let connect = Task { await m.setService(.contacts, on: true, id: "a"); finished = true }
        await waitFor { await accounts.calls == 1 }
        XCTAssertEqual(m.connecting["a"], [.contacts])
        m.cancelConnect(id: "a")
        XCTAssertNil(m.connecting["a"], "Cancel clears the pending state at once")
        await waitFor { finished }
        XCTAssertTrue(finished, "Cancel did not cancel the connect task, so the Google wait never resolved")
        if !finished { return }
        await connect.value
        XCTAssertNil(m.connecting["a"])
        XCTAssertFalse(m.rows.first { $0.id == "a" }!.services.contains(.contacts))
        let services = try await s.account(id: "a")?.services
        XCTAssertEqual(services, [])
        XCTAssertNil(m.errorMessage)
        XCTAssertEqual(changes, 0)
    }

    /// Cancel with nothing in flight is a no-op, and a Connect started after a Cancel is not cleared by
    /// the cancelled one finishing late.
    func testACancelDoesNotClearALaterConnect() async throws {
        let s = try await store(); let accounts = Suspending()
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        m.cancelConnect(id: "a")
        let first = Task { await m.setService(.calendar, on: true, id: "a") }
        await waitFor { await accounts.calls == 1 }
        m.cancelConnect(id: "a")
        let second = Task { await m.setService(.calendar, on: true, id: "a") }
        await waitFor { await accounts.calls == 2 }
        await first.value
        XCTAssertEqual(m.connecting["a"], [.calendar], "the cancelled connect cleared the new one's state")
        m.cancelConnect(id: "a")
        await second.value
        XCTAssertNil(m.connecting["a"])
    }

    /// Item 3: after a successful Connect, no published state shows the service off between the call
    /// returning and the refresh. Every time `connecting` empties, the row must already say on.
    func testNoFlickerBetweenAConnectReturningAndTheRefresh() async throws {
        let s = try await store(); let accounts = Suspending()
        await accounts.configure(writing: { try await s.setService(id: "a", .calendar, enabled: true) },
                                 thenFail: nil, hold: false)
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        let watcher = ConnectingWatcher(m)
        watcher.watch()
        await m.setService(.calendar, on: true, id: "a")
        await waitFor(seconds: 0.2) { false }
        XCTAssertEqual(watcher.snapshots, [true], "the switch read off after Connect returned and before the refresh")
        XCTAssertTrue(m.rows.first { $0.id == "a" }!.services.contains(.calendar))
    }

    /// Item 4: a Connect ended because the account was removed meanwhile says nothing.
    func testAConnectEndedByRemovingTheAccountShowsNoError() async throws {
        struct Removed: LocalizedError { var errorDescription: String? { "This account was removed from Farnsworth." } }
        let s = try await store(); let accounts = Suspending()
        await accounts.configure(writing: { try await s.removeAccount(id: "a") }, thenFail: Removed(), hold: false)
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.calendar, on: true, id: "a")
        XCTAssertNil(m.errorMessage)
        XCTAssertNil(m.connecting["a"])
        XCTAssertNil(m.rows.first { $0.id == "a" })
    }

    /// The suppression is only for a removed account: the same error for one that still exists shows.
    func testTheSameErrorForAnExistingAccountStillShows() async throws {
        let s = try await store(); let accounts = Suspending()
        await accounts.configure(writing: nil, thenFail: Refused(), hold: false)
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.calendar, on: true, id: "a")
        XCTAssertEqual(m.errorMessage, "signed in as a different mailbox")
    }

    /// A cancel that loses the race: the connect had already been adopted (it wrote the grant and the
    /// switch) and returns even though cancelled. The row and the Contacts closure follow the store.
    func testACancelThatLosesToACompletedConnectStillShowsTheStore() async throws {
        let s = try await store(); let accounts = Suspending()
        await accounts.configure(writing: {
            // Detached: the real adoption is synchronous, so cancellation cannot stop it.
            try await Task.detached { try await s.setService(id: "a", .contacts, enabled: true) }.value
        }, thenFail: nil, hold: true, ignoreCancel: true)
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        var changes: [String] = []
        m.onContactsChanged = { id, on in changes.append("\(id):\(on)") }
        await m.load()
        let connect = Task { await m.setService(.contacts, on: true, id: "a") }
        await waitFor { await accounts.calls == 1 }
        m.cancelConnect(id: "a")
        await connect.value
        XCTAssertTrue(m.rows.first { $0.id == "a" }!.services.contains(.contacts), "the row disagrees with the store")
        XCTAssertEqual(changes, ["a:true"])
        XCTAssertNil(m.connecting["a"])
        XCTAssertNil(m.errorMessage)
    }

    /// A store that cannot be read is not "the account was removed": the Connect error still shows.
    func testAFailedStoreReadAfterAFailedConnectKeepsTheError() async throws {
        let q = try DatabaseQueue(); let s = try MailStore(q)
        try await s.upsertAccount(Account(id: "a", email: "a@example.com", sortIndex: 0))
        let accounts = Suspending()
        await accounts.configure(writing: {
            try await q.write { try $0.execute(sql: "PRAGMA foreign_keys = OFF; DROP TABLE account") }
        }, thenFail: Refused(), hold: false)
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        await m.setService(.calendar, on: true, id: "a")
        XCTAssertEqual(m.errorMessage, "signed in as a different mailbox")
    }

    /// Two accounts connecting at once: cancelling one leaves the other's pending state and task alone.
    func testCancellingOneAccountLeavesAnothersConnectIntact() async throws {
        let s = try await store(); let accounts = Suspending()
        let m = AccountsSettingsModel(store: s, accounts: accounts)
        await m.load()
        let a = Task { await m.setService(.calendar, on: true, id: "a") }
        let b = Task { await m.setService(.calendar, on: true, id: "b") }
        await waitFor { await accounts.calls == 2 }
        m.cancelConnect(id: "a")
        await a.value
        XCTAssertNil(m.connecting["a"])
        XCTAssertEqual(m.connecting["b"], [.calendar])
        m.cancelConnect(id: "b")
        await b.value
        XCTAssertNil(m.connecting["b"])
    }
}
