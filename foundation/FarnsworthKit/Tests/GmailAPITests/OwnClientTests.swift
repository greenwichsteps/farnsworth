import XCTest
import Foundation
@testable import GmailAPI

/// An account signed in through its owner's own Google client (Personal mode; decision-log 2026-12-08,
/// `app/own-client-design.md`). Every token request for that account must use its client, and no
/// other account's.
final class OwnClientTests: XCTestCase {
    private var saved: (shared: any SecretStore, login: any SecretStore)!
    private let own = OAuthClient(clientId: "1234-own.apps.googleusercontent.com", clientSecret: "GOCSPX-own")

    override func setUp() {
        super.setUp()
        saved = Keychain.stores
        Keychain.stores = (shared: InMemorySecretStore(), login: InMemorySecretStore())
    }

    override func tearDown() {
        Keychain.stores = saved
        super.tearDown()
    }

    /// Records the form body of every token request, answering as Google does to a refresh.
    final class Bodies: @unchecked Sendable {
        private let lock = NSLock(); private var all: [[String: String]] = []
        func add(_ b: [String: String]) { lock.withLock { all.append(b) } }
        var last: [String: String]? { lock.withLock { all.last } }
    }

    private func oauth(_ id: String, bodies: Bodies) async -> GoogleOAuth {
        let o = GoogleOAuth(accountID: id)
        await o.useForTesting(transport: { request in
            let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            var form: [String: String] = [:]
            for pair in text.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? String($0) }
                if kv.count == 2 { form[kv[0]] = kv[1] }
            }
            bodies.add(form)
            let reply = #"{"access_token":"a","expires_in":3600}"#
            return (Data(reply.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "r")
        return o
    }

    // MARK: handing a sign-in to the account it belongs to (review 4-accounts-signin #1)

    func testASignInHandedOverMovesItsTokensAndClient() async throws {
        let from = GoogleOAuth(accountID: "primary")
        let to = GoogleOAuth(accountID: "acct-2")
        await from.setOwnClient(own)
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: "r-new", expiry: .distantFuture,
                                       grantedScopes: ["s1"])
        try await from.adoptUnconfirmed(fresh, since: await from.credentialGeneration())
        await from.handOver(to: to)
        let moved = try await to.accessTokenSilent()
        XCTAssertEqual(moved, "new")
        XCTAssertEqual(Keychain.get(account: Keychain.refreshTokenAccount(forAccountID: "acct-2", legacyID: GoogleOAuth.defaultAccountID)), "r-new")
        let movedClient = await to.ownClient()
        XCTAssertEqual(movedClient, own)
        let granted = await to.lastGrantedScopes()
        XCTAssertEqual(granted, ["s1"])
        let left = await from.hasSignIn()
        XCTAssertFalse(left, "the welcome screen's account keeps nothing")
        let leftClient = await from.ownClient()
        XCTAssertNil(leftClient)
    }

    // MARK: the client file and the fields

    func testTheDownloadedDesktopClientFileReads() throws {
        let json = #"{"installed":{"client_id":"1234-own.apps.googleusercontent.com","project_id":"p","client_secret":"GOCSPX-own","redirect_uris":["http://localhost"]}}"#
        XCTAssertEqual(try OAuthClient.parse(downloadedFile: Data(json.utf8)), own)
    }

    func testAWebClientFileIsRefusedByName() {
        let json = #"{"web":{"client_id":"1234-own.apps.googleusercontent.com","client_secret":"GOCSPX-own"}}"#
        XCTAssertThrowsError(try OAuthClient.parse(downloadedFile: Data(json.utf8))) {
            XCTAssertEqual($0 as? OAuthClient.Problem, .webClient)
        }
    }

    func testAnUnreadableFileIsRefused() {
        XCTAssertThrowsError(try OAuthClient.parse(downloadedFile: Data("not json".utf8))) {
            XCTAssertEqual($0 as? OAuthClient.Problem, .unreadableFile)
        }
    }

    func testPastedFieldsAreTrimmedAndChecked() throws {
        XCTAssertEqual(try OAuthClient.validated(id: "  1234-own.apps.googleusercontent.com\n", secret: " GOCSPX-own "), own)
        XCTAssertThrowsError(try OAuthClient.validated(id: "1234-own", secret: "s")) {
            XCTAssertEqual($0 as? OAuthClient.Problem, .notAClientID)
        }
        XCTAssertThrowsError(try OAuthClient.validated(id: own.clientId, secret: "  ")) {
            XCTAssertEqual($0 as? OAuthClient.Problem, .emptySecret)
        }
    }

    /// The public source has the template's placeholders, which is how a build knows it has no client
    /// of ours and must ask for the user's own from the first step.
    func testThePlaceholderIsNoBuiltInClient() {
        XCTAssertFalse(OAuthClient.isReal(id: "REPLACE_ME.apps.googleusercontent.com", secret: "REPLACE_ME"))
        XCTAssertFalse(OAuthClient.isReal(id: "", secret: ""))
        XCTAssertTrue(OAuthClient.isReal(id: own.clientId, secret: own.clientSecret))
    }

    // MARK: which client a request uses

    func testARefreshUsesTheAccountsOwnClient() async throws {
        let bodies = Bodies()
        let o = await oauth("a-\(UUID().uuidString)", bodies: bodies)
        await o.setOwnClient(own)
        _ = try await o.accessTokenSilent()
        XCTAssertEqual(bodies.last?["client_id"], own.clientId)
        XCTAssertEqual(bodies.last?["client_secret"], own.clientSecret)
    }

    func testWithoutItsOwnClientARefreshUsesTheBuiltInOne() async throws {
        let bodies = Bodies()
        let o = await oauth("a-\(UUID().uuidString)", bodies: bodies)
        _ = try await o.accessTokenSilent()
        XCTAssertEqual(bodies.last?["client_id"], OAuthClient.builtIn.clientId)
    }

    /// Two accounts at once: one account's client must never reach the other (CLAUDE.md, a fixture
    /// matching the default cannot see the parameter).
    func testOneAccountsClientNeverReachesAnother() async throws {
        let bodiesA = Bodies(), bodiesB = Bodies()
        let a = await oauth("a-\(UUID().uuidString)", bodies: bodiesA)
        let b = await oauth("b-\(UUID().uuidString)", bodies: bodiesB)
        await a.setOwnClient(own)
        _ = try await a.accessTokenSilent()
        _ = try await b.accessTokenSilent()
        XCTAssertEqual(bodiesA.last?["client_id"], own.clientId)
        XCTAssertEqual(bodiesB.last?["client_id"], OAuthClient.builtIn.clientId)
        let bOwn = await b.ownClient()
        XCTAssertNil(bOwn)
    }

    func testTheOwnClientIsReadBackFromTheKeychain() async {
        let id = "a-\(UUID().uuidString)"
        await GoogleOAuth(accountID: id).setOwnClient(own)
        let again = await GoogleOAuth(accountID: id).ownClient()
        XCTAssertEqual(again, own, "a relaunch builds a new instance; the client must survive it")
    }

    /// Removing the account removes its client with its token.
    func testForgettingTheAccountForgetsItsClient() async {
        let o = GoogleOAuth(accountID: "a-\(UUID().uuidString)")
        await o.setOwnClient(own)
        await o.forgetCredentials()
        let after = await o.ownClient()
        XCTAssertNil(after)
    }

    // MARK: moving an existing account

    /// Moving to its own client keeps the client ONLY once the new sign-in opened the same mailbox.
    func testMovingToItsOwnClientKeepsItOnlyAfterTheMailboxCheck() async throws {
        let o = GoogleOAuth(accountID: "a-\(UUID().uuidString)")
        let since = await o.credentialGeneration()
        let t = GoogleOAuth.Tokens(accessToken: "new", refreshToken: "r2", expiry: .distantFuture)
        struct WrongMailbox: Error {}
        do {
            try await o.adoptIfConfirmed(t, since: since, switching: .ownClient(own)) { _ in throw WrongMailbox() }
            XCTFail("expected the check to refuse")
        } catch is WrongMailbox {}
        let refused = await o.ownClient()
        XCTAssertNil(refused, "a different mailbox leaves the account on its old client")

        try await o.adoptIfConfirmed(t, since: since, switching: .ownClient(own)) { _ in }
        let kept = await o.ownClient()
        XCTAssertEqual(kept, own)
    }

    func testMovingBackToTheBuiltInClientDropsTheOwnOne() async throws {
        let o = GoogleOAuth(accountID: "a-\(UUID().uuidString)")
        await o.setOwnClient(own)
        let since = await o.credentialGeneration()
        let t = GoogleOAuth.Tokens(accessToken: "new", refreshToken: "r2", expiry: .distantFuture)
        try await o.adoptIfConfirmed(t, since: since, switching: .builtIn) { _ in }
        let after = await o.ownClient()
        XCTAssertNil(after)
    }
}
