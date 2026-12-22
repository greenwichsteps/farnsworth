import XCTest
import MailStore
@testable import FarnsworthUI

/// Settings > Accounts and the first sign-in with the user's own Google client
/// (`app/own-client-design.md`).
@MainActor
final class OwnClientSettingsTests: XCTestCase {
    struct WrongMailbox: Error, LocalizedError { var errorDescription: String? { "That is a different mailbox." } }

    /// Records what it was asked; an account is "on its own client" once added or switched with one.
    actor Accounts: AccountManaging {
        private let store: MailStore
        private(set) var addedWith: [GoogleClientCredentials?] = []
        private(set) var switches: [(id: String, client: GoogleClientCredentials?)] = []
        private var own: Set<String>
        private let refuseSwitch: Bool
        init(store: MailStore, own: Set<String> = [], refuseSwitch: Bool = false) {
            self.store = store; self.own = own; self.refuseSwitch = refuseSwitch
        }
        func addAccount(services: Set<GoogleService>) async throws -> String {
            try await addAccount(services: services, client: nil)
        }
        func addAccount(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws -> String {
            addedWith.append(client)
            let id = "added-\(addedWith.count)"
            try await store.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: 99))
            if client != nil { own.insert(id) }
            return id
        }
        func usesOwnClient(id: String) async -> Bool { own.contains(id) }
        func switchClient(id: String, to client: GoogleClientCredentials?) async throws {
            switches.append((id, client))
            if refuseSwitch { throw WrongMailbox() }
            if client != nil { own.insert(id) } else { own.remove(id) }
        }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws {}
    }

    private let client = GoogleClientCredentials(id: "own.apps.googleusercontent.com", secret: "s")

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "second", email: "second@example.com", sortIndex: 1))
        return s
    }

    func testTheAccountsOnTheirOwnClientAreKnownOnLoad() async throws {
        let s = try await store()
        let m = AccountsSettingsModel(store: s, accounts: Accounts(store: s, own: ["second"]))
        await m.load()
        XCTAssertEqual(m.ownClientIDs, ["second"])
    }

    func testAddingWithTheUsersOwnClientPassesItThrough() async throws {
        let s = try await store()
        let fake = Accounts(store: s)
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()
        await m.add(services: [], client: client)
        let asked = await fake.addedWith
        XCTAssertEqual(asked, [client])
        XCTAssertTrue(m.ownClientIDs.contains("added-1"), "the new row shows its client at once")
    }

    func testMovingAnAccountToItsOwnClientAndBack() async throws {
        let s = try await store()
        let fake = Accounts(store: s)
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()
        await m.switchClient(id: "second", to: client)
        XCTAssertEqual(m.ownClientIDs, ["second"])
        XCTAssertNil(m.switchingClient)
        await m.switchClient(id: "second", to: nil)
        XCTAssertEqual(m.ownClientIDs, [])
    }

    /// The sign-in opened another mailbox: nothing changes, and the pane says why.
    func testARefusedMoveChangesNothingAndSaysWhy() async throws {
        let s = try await store()
        let m = AccountsSettingsModel(store: s, accounts: Accounts(store: s, refuseSwitch: true))
        await m.load()
        await m.switchClient(id: "second", to: client)
        XCTAssertEqual(m.ownClientIDs, [])
        XCTAssertEqual(m.errorMessage, "That is a different mailbox.")
        XCTAssertNil(m.switchingClient)
    }

    /// Waits on Google until canceled, as a closed tab does (5 s here, so a regression fails), then takes a moment to let go.
    actor Waiting: AccountManaging {
        private(set) var log: [String] = []
        func switchClient(id: String, to client: GoogleClientCredentials?) async throws {
            log.append("start")
            defer { log.append("end") }
            do { try await Task.sleep(for: .seconds(5)) } catch {
                await Task { try? await Task.sleep(for: .milliseconds(50)) }.value
                throw error
            }
        }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws {}
    }

    private func waitFor(_ predicate: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    /// Review 2026-12-18, accounts #4: the wait is 15 minutes, and Google's tab may be closed.
    func testAMoveWaitingOnGoogleCanBeCanceled() async throws {
        let s = try await store()
        let fake = Waiting()
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()
        var told = 0
        m.onAccountsChanged = { _ in told += 1 }
        let move = Task { await m.switchClient(id: "second", to: client) }
        let waiting = await waitFor { await fake.log == ["start"] }
        XCTAssertTrue(waiting)
        XCTAssertEqual(m.switchingClient, "second")

        m.cancelSwitchClient()
        XCTAssertNil(m.switchingClient, "the spinner must go at once")

        // Pressed again straight away: it waits for the first to let go, so the two never overlap.
        let again = Task { await m.switchClient(id: "second", to: nil) }
        let restarted = await waitFor { await fake.log == ["start", "end", "start"] }
        XCTAssertTrue(restarted)
        await move.value
        XCTAssertEqual(m.switchingClient, "second", "the canceled move cleared the newer one's spinner")
        XCTAssertEqual(told, 1, "the app re-registers the account for notifications when told")
        XCTAssertNil(m.errorMessage, "a cancel is not an error")
        XCTAssertEqual(m.ownClientIDs, [])
        m.cancelSwitchClient()
        await again.value
    }

    // MARK: the first sign-in

    final class Auth: Authenticating, @unchecked Sendable {
        private let lock = NSLock()
        private var _clients: [GoogleClientCredentials?] = []
        var clients: [GoogleClientCredentials?] { lock.withLock { _clients } }
        func signInInteractively(services: Set<GoogleService>) async throws {
            try await signInInteractively(services: services, client: nil)
        }
        func signInInteractively(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws {
            lock.withLock { _clients.append(client) }
            throw CancellationError()   // the rest of a sign-in is not this test's business
        }
        func hasSilentCredentials(accountID: String) async -> Bool { false }
    }

    func testTheFirstSignInPassesTheUsersOwnClient() async throws {
        let auth = Auth()
        let session = SessionModel(store: try MailStore(), auth: auth, sync: NoSync(), flush: NoFlush())
        await session.signIn(services: [], client: client)
        XCTAssertEqual(auth.clients, [client])
    }
}
