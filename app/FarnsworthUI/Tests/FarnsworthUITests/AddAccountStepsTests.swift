import XCTest
import MailStore
@testable import FarnsworthUI

/// The Add Account sheet in steps, as the welcome screen is (founder, 2026-12-11, "Two steps, like welcome"): the
/// two ways, then that way's services (and the client, for a personal project), then the wait for Google in the
/// same sheet, which stays up until the sign-in ends. Before this the sheet closed on Continue to Google, so an
/// account Google turned away ("Access blocked", which never comes back to the app) left nothing on screen.
@MainActor
final class AddAccountStepsTests: XCTestCase {
    /// Adds at once, refuses, or waits on Google until cancelled. Records the client each add went through.
    actor Accounts: AccountManaging {
        enum Outcome { case adds, fails, hangs }
        nonisolated let builtIn: Bool
        private let store: MailStore
        private let outcome: Outcome
        private(set) var clients: [GoogleClientCredentials?] = []
        private(set) var cancelled = 0

        init(store: MailStore, outcome: Outcome = .adds, builtIn: Bool = true) {
            self.store = store; self.outcome = outcome; self.builtIn = builtIn
        }

        nonisolated var clientReader: any GoogleClientReading {
            OwnClientStepModelTests.FakeReader(hasBuiltInClient: builtIn)
        }
        func addAccount(services: Set<GoogleService>) async throws -> String {
            try await addAccount(services: services, client: nil)
        }
        func addAccount(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws -> String {
            clients.append(client)
            switch outcome {
            case .fails:
                throw Refused()
            case .hangs:
                do { try await Task.sleep(for: .seconds(3600)) } catch { cancelled += 1; throw error }
                return "never"
            case .adds:
                try await store.upsertAccount(Account(id: "added", email: "added@example.com", sortIndex: 9))
                return "added"
            }
        }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
    }

    /// The first add has made its account and returns only when released, whatever Cancel says (Google had already
    /// answered); later adds wait on Google until cancelled.
    actor LateAccounts: AccountManaging {
        private let store: MailStore
        private(set) var started = 0
        private var gate: CheckedContinuation<Void, Never>?
        init(store: MailStore) { self.store = store }
        func release() { gate?.resume(); gate = nil }
        var isHeld: Bool { gate != nil }
        func addAccount(services: Set<GoogleService>) async throws -> String {
            started += 1
            if started == 1 {
                try await store.upsertAccount(Account(id: "added", email: "added@example.com", sortIndex: 9))
                await withCheckedContinuation { gate = $0 }
                return "added"
            }
            try await Task.sleep(for: .seconds(3600))
            return "never"
        }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
    }

    struct Refused: Error, LocalizedError { var errorDescription: String? { "That mailbox is already open." } }

    private let mine = GoogleClientCredentials(id: "mine.apps.googleusercontent.com", secret: "my-secret")

    private func model(_ outcome: Accounts.Outcome = .adds, builtIn: Bool = true) async throws
        -> (AccountsSettingsModel, Accounts) {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "first@example.com", sortIndex: 0))
        let accounts = Accounts(store: store, outcome: outcome, builtIn: builtIn)
        let m = AccountsSettingsModel(store: store, accounts: accounts)
        await m.load()
        return (m, accounts)
    }

    private func waitFor(_ predicate: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    // MARK: - The steps

    func testTheSheetOpensOnTheTwoWays() async throws {
        let (m, _) = try await model()
        XCTAssertNil(m.addStep, "no sheet before +")
        m.beginAdd()
        XCTAssertEqual(m.addStep, .choice)
    }

    /// The public build has no client of ours, so there is nothing to choose: its one way, open, with no Back.
    func testABuildWithoutOurClientOpensOnThePersonalProject() async throws {
        let (m, _) = try await model(builtIn: false)
        m.beginAdd()
        XCTAssertEqual(m.addStep, .signIn(.own))
        XCTAssertTrue(m.addClientStep.isOn)
        XCTAssertFalse(m.addCanGoBack)
    }

    func testEachWayOpensItsStepAndBackReturnsToTheChoice() async throws {
        let (m, _) = try await model()
        m.beginAdd()
        m.chooseAddWay(.own)
        XCTAssertEqual(m.addStep, .signIn(.own))
        XCTAssertTrue(m.addClientStep.isOn, "the personal project's step shows the client fields")
        XCTAssertTrue(m.addCanGoBack)
        m.addGoBack()
        XCTAssertEqual(m.addStep, .choice)
        m.chooseAddWay(.ours)
        XCTAssertEqual(m.addStep, .signIn(.ours))
        XCTAssertFalse(m.addClientStep.isOn, "Farnsworth's way asks for no client")
    }

    /// The client typed on the personal project's step survives a trip Back and in again, as the welcome's does.
    func testBackKeepsWhatWasTypedForThePersonalProject() async throws {
        let (m, _) = try await model()
        m.beginAdd()
        m.chooseAddWay(.own)
        m.addClientStep.clientID = mine.id
        m.addGoBack()
        m.chooseAddWay(.own)
        XCTAssertEqual(m.addClientStep.clientID, mine.id)
    }

    // MARK: - Continue to Google

    /// The fix for the founder's "Farnsworth seems to have just closed the window?": the sheet waits with them.
    func testContinueWaitsInTheSheetForGoogle() async throws {
        let (m, accounts) = try await model(.hangs)
        m.beginAdd()
        m.chooseAddWay(.ours)
        let adding = Task { await m.continueAdd() }
        let started = await waitFor { await accounts.clients.count == 1 }
        XCTAssertTrue(started, "Continue never reached Google")
        XCTAssertEqual(m.addStep, .waiting(.ours))
        XCTAssertTrue(m.isAdding)
        m.cancelAdd()
        adding.cancel()
    }

    func testCancelWhileWaitingStopsTheSignInAndReturnsToTheStep() async throws {
        let (m, accounts) = try await model(.hangs)
        m.beginAdd()
        m.chooseAddWay(.ours)
        let adding = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.clients.count == 1 }
        m.cancelAdd()
        XCTAssertEqual(m.addStep, .signIn(.ours))
        XCTAssertFalse(m.isAdding)
        let reached = await waitFor { await accounts.cancelled == 1 }
        XCTAssertTrue(reached, "the wait on Google kept running after Cancel")
        adding.cancel()
        XCTAssertNil(m.errorMessage, "a person's own cancel is not an error")
    }

    func testAnAddThatWorksEndsOnAccountAdded() async throws {
        let (m, accounts) = try await model(.adds)
        m.beginAdd()
        m.chooseAddWay(.ours)
        await m.continueAdd()
        XCTAssertNil(m.addStep, "the steps are over")
        XCTAssertEqual(m.setup?.accountID, "added", "the same sheet goes on to Account Added")
        let clients = await accounts.clients
        XCTAssertEqual(clients, [nil], "Farnsworth's way signs in through ours")
    }

    func testThePersonalProjectsAddGoesThroughItsClient() async throws {
        let (m, accounts) = try await model(.adds)
        m.beginAdd()
        m.chooseAddWay(.own)
        m.addClientStep.clientID = mine.id
        m.addClientStep.clientSecret = mine.secret
        await m.continueAdd()
        let clients = await accounts.clients
        XCTAssertEqual(clients, [mine])
    }

    /// A client that does not check out keeps the step, with the reason under the fields, and opens nothing.
    func testAClientThatDoesNotCheckOutOpensNothing() async throws {
        let (m, accounts) = try await model(.adds)
        m.beginAdd()
        m.chooseAddWay(.own)
        m.addClientStep.clientID = "not a client"
        m.addClientStep.clientSecret = "s"
        await m.continueAdd()
        XCTAssertEqual(m.addStep, .signIn(.own))
        XCTAssertNotNil(m.addClientStep.problem)
        let clients = await accounts.clients
        XCTAssertTrue(clients.isEmpty, "Google opened for a client that did not check out")
    }

    /// A failed add keeps the way and the typed client, and says why in the sheet.
    func testAFailedAddReturnsToTheStepWithTheReason() async throws {
        let (m, _) = try await model(.fails)
        m.beginAdd()
        m.chooseAddWay(.own)
        m.addClientStep.clientID = mine.id
        m.addClientStep.clientSecret = mine.secret
        await m.continueAdd()
        XCTAssertEqual(m.addStep, .signIn(.own))
        XCTAssertEqual(m.errorMessage, "That mailbox is already open.")
        XCTAssertEqual(m.addClientStep.clientID, mine.id)
        XCTAssertFalse(m.isAdding)
    }

    /// "Run it yourself instead" under the refusal: the sign-in through ours stops and the personal project's step
    /// opens, with Back to the choice.
    func testRunItYourselfInsteadSwitchesToThePersonalProject() async throws {
        let (m, accounts) = try await model(.hangs)
        m.beginAdd()
        m.chooseAddWay(.ours)
        let adding = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.clients.count == 1 }
        m.addRunItYourselfInstead()
        XCTAssertEqual(m.addStep, .signIn(.own))
        XCTAssertTrue(m.addClientStep.isOn)
        XCTAssertFalse(m.isAdding)
        let reached = await waitFor { await accounts.cancelled == 1 }
        XCTAssertTrue(reached, "the sign-in through ours kept waiting")
        adding.cancel()
    }

    /// The sheet's own Cancel, from any step, closes it; from the wait it also stops the sign-in.
    func testDismissClosesTheSheetAndStopsAnyWait() async throws {
        let (m, accounts) = try await model(.hangs)
        m.beginAdd()
        m.dismissAdd()
        XCTAssertNil(m.addStep)

        m.beginAdd()
        m.chooseAddWay(.ours)
        let adding = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.clients.count == 1 }
        m.dismissAdd()
        XCTAssertNil(m.addStep)
        XCTAssertFalse(m.isAdding)
        let reached = await waitFor { await accounts.cancelled == 1 }
        XCTAssertTrue(reached)
        adding.cancel()
    }

    /// The refusal ("Google says Access blocked?") shows only while waiting on Farnsworth's project before the
    /// subscription is offered, the welcome screen's rule (`SigningInView.showsRefusal`).
    func testTheRefusalShowsOnlyWhileWaitingOnOurProjectInTheClosedBeta() async throws {
        let (m, accounts) = try await model(.hangs)
        m.beginAdd()
        XCTAssertFalse(m.addShowsRefusal(offered: false), "not on the choice")
        m.chooseAddWay(.ours)
        XCTAssertFalse(m.addShowsRefusal(offered: false), "not before Continue")
        let adding = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.clients.count == 1 }
        XCTAssertTrue(m.addShowsRefusal(offered: false))
        XCTAssertFalse(m.addShowsRefusal(offered: true), "once offered, Google lets anyone in")
        m.addRunItYourselfInstead()
        adding.cancel()

        m.addClientStep.clientID = mine.id
        m.addClientStep.clientSecret = mine.secret
        let own = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.clients.count == 2 }
        XCTAssertEqual(m.addStep, .waiting(.own))
        XCTAssertFalse(m.addShowsRefusal(offered: false), "a personal project has no invite list")
        m.cancelAdd()
        own.cancel()
    }

    /// A Cancel that lost the race to a sign-in Google had already finished, after a second add began waiting: the
    /// first account is real and gets Account Added, but the second add keeps its sheet, since nothing else on
    /// screen can stop it now that the list has no Cancel of its own.
    func testALateFinishedAddLeavesANewerWaitingAddItsSheet() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "first@example.com", sortIndex: 0))
        let accounts = LateAccounts(store: store)
        let m = AccountsSettingsModel(store: store, accounts: accounts)
        await m.load()
        m.beginAdd()
        m.chooseAddWay(.ours)
        let first = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.isHeld }
        m.cancelAdd()
        let second = Task { await m.continueAdd() }
        _ = await waitFor { await accounts.started == 2 }
        XCTAssertEqual(m.addStep, .waiting(.ours))

        await accounts.release()
        let added = await waitFor { m.setup != nil }
        XCTAssertTrue(added, "the late account got no Account Added")
        XCTAssertEqual(m.addStep, .waiting(.ours), "the newer add lost its sheet while still waiting on Google")
        XCTAssertTrue(m.isAdding)
        m.dismissAdd()
        first.cancel(); second.cancel()
    }
}
