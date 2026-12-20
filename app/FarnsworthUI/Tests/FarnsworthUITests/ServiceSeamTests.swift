import XCTest
import MailStore
@testable import FarnsworthUI

/// The session and the Accounts pane hand the services the user chose to the sign-in seam (GRE-383),
/// rather than the seam deciding for itself what to ask Google for.
@MainActor
final class ServiceSeamTests: XCTestCase {
    actor RecordingAuth: Authenticating {
        private(set) var asked: [Set<GoogleService>] = []
        func signInInteractively(services: Set<GoogleService>) async throws { asked.append(services) }
        func hasSilentCredentials(accountID: String) async -> Bool { false }
    }

    actor RecordingAccounts: AccountManaging {
        private(set) var added: [Set<GoogleService>] = []
        func addAccount(services: Set<GoogleService>) async throws -> String { added.append(services); return "new" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
    }

    func testSessionSignInPassesTheChosenServices() async throws {
        let auth = RecordingAuth()
        let session = SessionModel(store: try MailStore(), auth: auth, sync: NoSync(), flush: NoFlush())
        await session.signIn(services: [.calendar])
        let asked = await auth.asked
        XCTAssertEqual(asked, [[.calendar]])
    }

    func testAddAccountPassesTheChosenServices() async throws {
        let accounts = RecordingAccounts()
        let model = AccountsSettingsModel(store: try MailStore(), accounts: accounts)
        await model.add(services: [.contacts])
        let added = await accounts.added
        XCTAssertEqual(added, [[.contacts]])
    }
}
