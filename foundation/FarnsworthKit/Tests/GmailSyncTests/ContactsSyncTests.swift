import XCTest
import GmailAPI
@testable import MailStore
@testable import GmailSync

/// GRE-381 Task 3: one account's refresh of the three Google sources.
final class ContactsSyncTests: XCTestCase {
    private let a = "acct-a"
    private let b = "acct-b"
    private let t0 = Date(timeIntervalSince1970: 5_000)

    private func makeStore(usable: Bool = true) async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in [a, b].enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@example.com", sortIndex: i))
            if usable {
                try await s.setEnabledServices(id: id, [.contacts])
                try await s.setGrantedScopes(id: id, AccountServices.scopes(for: .contacts))
            }
        }
        return s
    }

    private func entry(_ rn: String, _ email: String, deleted: Bool = false) -> PersonEntry {
        PersonEntry(resourceName: rn, name: rn, emails: [email], photoURL: nil, deleted: deleted)
    }

    private func page(_ people: [PersonEntry], next: String? = nil, sync: String? = nil) -> PeoplePage {
        PeoplePage(people: people, nextPageToken: next, nextSyncToken: sync)
    }

    private func addresses(_ s: MailStore, _ id: String, _ source: PeopleSource) async throws -> [String] {
        try await s.contacts(accountIds: [id]).filter { $0.source == source.rawValue }.map(\.address)
    }

    private func scriptFull(_ api: FakePeopleAPI) {
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, page([entry("otherContacts/1", "other@x.com")], sync: "o1"))
        api.script(.directory, page([entry("people/d1", "dir@x.com")], sync: "d1"))
    }

    private func sync(_ s: MailStore, _ api: FakePeopleAPI) -> ContactsSync {
        ContactsSync(store: s, api: api, now: { [t0] in t0 })
    }

    func testSkipsAccountWhereContactsIsNotUsable() async throws {
        let s = try await makeStore(usable: false)
        let api = FakePeopleAPI()
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r, ContactsRefreshResult())
        XCTAssertTrue(api.calls.isEmpty)
    }

    func testFirstRefreshReadsAllThreeSourcesFullyAcrossPages() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], next: "p2"))
        api.script(.contacts, pageToken: "p2", page([entry("people/2", "two@x.com")], sync: "c1"))
        api.script(.otherContacts, page([entry("otherContacts/1", "other@x.com")], sync: "o1"))
        api.script(.directory, page([entry("people/d1", "dir@x.com")], sync: "d1"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.sourcesRead, ["contacts", "otherContacts", "directory"])
        XCTAssertTrue(r.failures.isEmpty)
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(Set(contacts), ["one@x.com", "two@x.com"])
        for (src, tok) in [(PeopleSource.contacts, "c1"), (.otherContacts, "o1"), (.directory, "d1")] {
            let state = try await s.contactSyncState(accountId: a, source: src.rawValue)
            XCTAssertEqual(state?.syncToken, tok)
            XCTAssertEqual(state?.refreshedAt, t0)
        }
        XCTAssertTrue(api.calls.allSatisfy { $0.syncToken == nil })
        let other = try await s.contacts(accountIds: [b])
        XCTAssertTrue(other.isEmpty)
    }

    func testSecondRefreshPassesStoredTokenAndAppliesChanges() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com"), entry("people/2", "two@x.com")], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1",
                   page([entry("people/2", "", deleted: true), entry("people/3", "three@x.com")], sync: "c2"))
        api.script(.otherContacts, syncToken: "o1", page([], sync: "o2"))
        api.script(.directory, syncToken: "d1", page([], sync: "d2"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.failures.isEmpty)
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(Set(contacts), ["one@x.com", "three@x.com"])
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertEqual(state?.syncToken, "c2")
        XCTAssertEqual(api.calls.suffix(3).map(\.syncToken), ["c1", "o1", "d1"])
    }

    func testExpiredTokenDoesOneFullReadThatReplaces() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com"), entry("people/2", "two@x.com")], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1", error: PeopleError.syncTokenExpired)
        api.script(.contacts, page([entry("people/2", "two@x.com")], sync: "c9"))
        api.script(.otherContacts, syncToken: "o1", page([], sync: "o2"))
        api.script(.directory, syncToken: "d1", page([], sync: "d2"))
        let before = api.calls.count
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.failures.isEmpty)
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(contacts, ["two@x.com"])
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertEqual(state?.syncToken, "c9")
        let mine = api.calls.dropFirst(before).filter { $0.source == .contacts }
        XCTAssertEqual(mine.map(\.syncToken), ["c1", nil])
    }

    /// Final review: any 400 on a request that carried a sync token is read as an expired token, so
    /// a source cannot stick on a token Google no longer accepts, whatever the body says.
    func testAny400WithASyncTokenDoesOneFullReadThatReplaces() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com"), entry("people/2", "two@x.com")], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1", error: PeopleError.http(status: 400, body: "Request had invalid argument"))
        api.script(.contacts, page([entry("people/2", "two@x.com")], sync: "c9"))
        api.script(.otherContacts, syncToken: "o1", page([], sync: "o2"))
        api.script(.directory, syncToken: "d1", page([], sync: "d2"))
        let before = api.calls.count
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.failures.isEmpty)
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(contacts, ["two@x.com"])
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertEqual(state?.syncToken, "c9")
        let mine = api.calls.dropFirst(before).filter { $0.source == .contacts }
        XCTAssertEqual(mine.map(\.syncToken), ["c1", nil])
    }

    /// A 400 on a FULL read (no token to blame) is an ordinary failure: no second read.
    func testA400OnAFullReadIsAFailureNotARetry() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, error: PeopleError.http(status: 400, body: "bad"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures["contacts"], "HTTP 400")
        XCTAssertEqual(api.calls.filter { $0.source == .contacts }.count, 1)
    }

    /// Final review: a refresh in which EVERY source failed is a failure of the whole refresh, so the
    /// loop retries it soon and does not reload photos; one source read is enough to count.
    func testEverySourceFailed() {
        XCTAssertFalse(ContactsRefreshResult().everySourceFailed, "nothing read and nothing failed: a skipped account")
        XCTAssertTrue(ContactsRefreshResult(failures: ["contacts": "HTTP 500", "otherContacts": "HTTP 500",
                                                       "directory": "HTTP 500"]).everySourceFailed)
        XCTAssertFalse(ContactsRefreshResult(sourcesRead: ["directory"],
                                             failures: ["contacts": "HTTP 500", "otherContacts": "HTTP 500"]).everySourceFailed)
    }

    func testRefreshOrThrowThrowsOnlyWhenEverySourceFailed() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        for source in PeopleSource.allCases { api.script(source, error: PeopleError.http(status: 500, body: "x")) }
        do {
            _ = try await sync(s, api).refreshOrThrow(accountId: a)
            XCTFail("every source failed: must throw")
        } catch let error as ContactsSync.EverySourceFailed {
            XCTAssertEqual(error.failures.count, 3)
        }
        let some = FakePeopleAPI()
        some.script(.contacts, error: PeopleError.http(status: 500, body: "x"))
        some.script(.otherContacts, error: PeopleError.http(status: 500, body: "x"))
        some.script(.directory, page([], sync: "d1"))
        let partial = try await sync(s, some).refreshOrThrow(accountId: a)
        XCTAssertEqual(partial.sourcesRead, ["directory"])
        XCTAssertEqual(partial.failures.count, 2)
    }

    func testExpiredTokenWhoseFullReadAlsoFailsIsRecordedAndKeepsRows() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1", error: PeopleError.syncTokenExpired)
        api.script(.contacts, error: PeopleError.http(status: 500, body: "boom"))
        api.script(.otherContacts, syncToken: "o1", page([], sync: "o2"))
        api.script(.directory, syncToken: "d1", page([], sync: "d2"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures["contacts"], "HTTP 500")
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(contacts, ["one@x.com"])
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertEqual(state?.syncToken, "c1")
    }

    func testRefusedDirectoryIsEmptyAndNotAFailure() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, page([entry("otherContacts/1", "other@x.com")], sync: "o1"))
        api.script(.directory, error: PeopleError.http(status: 403, body: "{\"status\":\"PERMISSION_DENIED\"}"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.failures.isEmpty)
        let dir = try await addresses(s, a, .directory)
        XCTAssertTrue(dir.isEmpty)
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(contacts, ["one@x.com"])
        let other = try await addresses(s, a, .otherContacts)
        XCTAssertEqual(other, ["other@x.com"])
    }

    /// A personal @gmail.com account has no directory, and Google answers listDirectoryPeople with 400
    /// FAILED_PRECONDITION (live, 2026-11-05: "HTTP 400" on every refresh of the founder's account).
    /// That is "no directory", not a failure. Any other 400 still is one.
    func testADirectoryGoogleSaysTheAccountCannotHaveIsEmptyAndNotAFailure() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, error: PeopleError.http(status: 400, body:
            "{\"error\":{\"code\":400,\"message\":\"Must be a G Suite domain user.\",\"status\":\"FAILED_PRECONDITION\"}}"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.failures.isEmpty)
        XCTAssertEqual(r.sourcesRead, ["contacts", "otherContacts", "directory"])
        let dir = try await addresses(s, a, .directory)
        XCTAssertTrue(dir.isEmpty)
    }

    func testAnyOther400OnTheDirectoryIsStillAFailure() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, error: PeopleError.http(status: 400, body:
            "{\"error\":{\"code\":400,\"status\":\"INVALID_ARGUMENT\"}}"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures["directory"], "HTTP 400")
    }

    func testRateLimited403OnDirectoryIsAFailureThatKeepsRows() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([entry("people/d1", "dir@x.com")], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1", page([], sync: "c2"))
        api.script(.otherContacts, syncToken: "o1", page([], sync: "o2"))
        api.script(.directory, syncToken: "d1", error: PeopleError.http(
            status: 403, body: "{\"errors\":[{\"reason\":\"rateLimitExceeded\"}],\"status\":\"RATE_LIMIT_EXCEEDED\"}"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures["directory"], "HTTP 403")
        let dir = try await addresses(s, a, .directory)
        XCTAssertEqual(dir, ["dir@x.com"])
    }

    func testRefused403OnAnySourceEmptiesItAndIsNotAFailure() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, page([entry("otherContacts/1", "other@x.com")], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1",
                   error: PeopleError.http(status: 403, body: "insufficient authentication scopes"))
        api.script(.otherContacts, syncToken: "o1",
                   error: PeopleError.http(status: 403, body: "PERMISSION_DENIED"))
        api.script(.directory, syncToken: "d1", page([], sync: "d2"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.failures.isEmpty)
        XCTAssertEqual(r.sourcesRead, ["contacts", "otherContacts", "directory"])
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertTrue(rows.isEmpty)
    }

    func testRepeatedPageTokenIsATransientFailureThatKeepsRows() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        _ = try await sync(s, api).refresh(accountId: a)
        api.script(.contacts, syncToken: "c1", page([entry("people/2", "two@x.com")], next: "p1"))
        api.script(.contacts, syncToken: "c1", pageToken: "p1", page([entry("people/3", "x@x.com")], next: "p1"))
        api.script(.otherContacts, syncToken: "o1", page([], sync: "o2"))
        api.script(.directory, syncToken: "d1", page([], sync: "d2"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures["contacts"], "paging did not end")
        XCTAssertEqual(r.sourcesRead, ["otherContacts", "directory"])
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertEqual(contacts, ["one@x.com"])
        XCTAssertLessThan(api.calls.count, 20)
    }

    func testCancellationIsRethrownNotRecorded() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        scriptFull(api)
        let refresher = sync(s, api)
        let account = a
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await refresher.refresh(accountId: account)
        }
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertTrue(rows.isEmpty)
    }

    func testOneSourceFailingDoesNotStopTheOthers() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], sync: "c1"))
        api.script(.otherContacts, error: PeopleError.http(status: 500, body: "x"))
        api.script(.directory, page([entry("people/d1", "dir@x.com")], sync: "d1"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures, ["otherContacts": "HTTP 500"])
        XCTAssertEqual(r.sourcesRead, ["contacts", "directory"])
        let state = try await s.contactSyncState(accountId: a, source: "otherContacts")
        XCTAssertNil(state)
    }

    func testMalformedBodyIsATransientFailure() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        let bad = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))
        api.script(.contacts, error: bad)
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertEqual(r.failures["contacts"], "unreadable response")
    }

    func testMidPagingFailureWritesNothingForThatSource() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        api.script(.contacts, page([entry("people/1", "one@x.com")], next: "p2"))
        api.script(.contacts, pageToken: "p2", error: PeopleError.http(status: 500, body: "x"))
        api.script(.otherContacts, page([], sync: "o1"))
        api.script(.directory, page([], sync: "d1"))
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertNotNil(r.failures["contacts"])
        let contacts = try await addresses(s, a, .contacts)
        XCTAssertTrue(contacts.isEmpty)
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertNil(state)
    }

    func testRefreshRacingASwitchOffWritesNothing() async throws {
        let s = try await makeStore()
        let api = FakePeopleAPI()
        scriptFull(api)
        let account = a
        api.beforePage = { try? await s.setEnabledServices(id: account, []) }
        let r = try await sync(s, api).refresh(accountId: a)
        XCTAssertTrue(r.sourcesRead.isEmpty)
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertTrue(rows.isEmpty)
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertNil(state)
    }
}
