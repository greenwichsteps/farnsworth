import XCTest
@testable import GmailAPI

/// The People API client (GRE-381), exercised through its static parser, classifier and path builder:
/// no network, no token.
final class PeopleAPITests: XCTestCase {
    func testAContactsPageChoosesThePrimaryNameAndSkipsDefaultPhotos() throws {
        let json = #"""
        {"connections":[
          {"resourceName":"people/c1",
           "names":[{"displayName":"Secondary Name","metadata":{"primary":false}},
                    {"displayName":"Ada Lovelace","metadata":{"primary":true}}],
           "emailAddresses":[{"value":"ada@example.com"},{"value":"countess@example.com"}],
           "photos":[{"url":"https://img/default.jpg","default":true,"metadata":{"primary":true}}]},
          {"resourceName":"people/c2",
           "names":[{"displayName":"Grace Hopper"}],
           "emailAddresses":[{"value":"grace@example.com"}],
           "photos":[{"url":"https://img/other.jpg","metadata":{"primary":false}},
                     {"url":"https://img/grace.jpg","default":false,"metadata":{"primary":true}}]}
        ],"nextPageToken":"next-1"}
        """#
        let page = try LivePeopleAPI.parse(Data(json.utf8), source: .contacts)
        XCTAssertEqual(page.nextPageToken, "next-1")
        XCTAssertNil(page.nextSyncToken)
        XCTAssertEqual(page.people, [
            PersonEntry(resourceName: "people/c1", name: "Ada Lovelace",
                        emails: ["ada@example.com", "countess@example.com"], photoURL: nil, deleted: false),
            PersonEntry(resourceName: "people/c2", name: "Grace Hopper",
                        emails: ["grace@example.com"], photoURL: "https://img/grace.jpg", deleted: false),
        ])
    }

    func testOtherContactsAndDirectoryUseTheirOwnKeys() throws {
        let other = #"{"otherContacts":[{"resourceName":"otherContacts/o1","emailAddresses":[{"value":"o@x.com"}]}],"nextSyncToken":"sync-o"}"#
        let page = try LivePeopleAPI.parse(Data(other.utf8), source: .otherContacts)
        XCTAssertEqual(page.people.map(\.resourceName), ["otherContacts/o1"])
        XCTAssertNil(page.people[0].name)
        XCTAssertEqual(page.nextSyncToken, "sync-o")
        XCTAssertNil(page.nextPageToken)

        let dir = #"{"people":[{"resourceName":"people/d1","names":[{"displayName":"Dee"}],"emailAddresses":[{"value":"dee@corp.com"}]}],"nextSyncToken":"sync-d"}"#
        let dirPage = try LivePeopleAPI.parse(Data(dir.utf8), source: .directory)
        XCTAssertEqual(dirPage.people.map(\.name), ["Dee"])
        XCTAssertEqual(dirPage.nextSyncToken, "sync-d")
    }

    func testTheWrongKeyForASourceYieldsNoPeople() throws {
        let page = try LivePeopleAPI.parse(Data(#"{"people":[{"resourceName":"people/d1"}]}"#.utf8), source: .contacts)
        XCTAssertEqual(page.people, [])
    }

    func testADeletedPersonIsMarked() throws {
        let json = #"{"connections":[{"resourceName":"people/c9","metadata":{"deleted":true}}],"nextSyncToken":"s"}"#
        let page = try LivePeopleAPI.parse(Data(json.utf8), source: .contacts)
        XCTAssertEqual(page.people.count, 1)
        XCTAssertTrue(page.people[0].deleted)
        XCTAssertEqual(page.people[0].emails, [])
    }

    func testAPersonWithNoEmailsIsKept() throws {
        let json = #"{"connections":[{"resourceName":"people/c3","names":[{"displayName":"No Mail"}]}]}"#
        let page = try LivePeopleAPI.parse(Data(json.utf8), source: .contacts)
        XCTAssertEqual(page.people.first?.emails, [])
        XCTAssertEqual(page.people.first?.name, "No Mail")
    }

    func testAnEmptyBodyIsAnEmptyPage() throws {
        let page = try LivePeopleAPI.parse(Data("{}".utf8), source: .contacts)
        XCTAssertEqual(page.people, [])
        XCTAssertNil(page.nextPageToken)
    }

    func testErrorClassification() {
        XCTAssertEqual(LivePeopleAPI.classify(status: 400, body: #"{"error":{"status":"FAILED_PRECONDITION","message":"Sync token is expired. Clear local cache and retry call without the sync token."}}"#),
                       .syncTokenExpired)
        XCTAssertEqual(LivePeopleAPI.classify(status: 410, body: "gone"), .syncTokenExpired)
        XCTAssertEqual(LivePeopleAPI.classify(status: 403, body: "denied"), .http(status: 403, body: "denied"))
        XCTAssertEqual(LivePeopleAPI.classify(status: 400, body: "bad request"), .http(status: 400, body: "bad request"))
    }

    /// Final review: Google's English message can change; its reason code is the stable part.
    func testA400NamingExpiredSyncTokenIsExpiredWhateverTheMessage() {
        let body = #"{"error":{"code":400,"status":"FAILED_PRECONDITION","details":[{"reason":"EXPIRED_SYNC_TOKEN"}]}}"#
        XCTAssertEqual(LivePeopleAPI.classify(status: 400, body: body), .syncTokenExpired)
        XCTAssertEqual(LivePeopleAPI.classify(status: 403, body: body), .http(status: 403, body: body),
                       "only a 400 means the token expired")
    }

    func testRequestPaths() {
        let tail = "pageSize=1000&requestSyncToken=true"
        XCTAssertEqual(LivePeopleAPI.path(.contacts, pageToken: nil, syncToken: nil),
                       "/people/me/connections?personFields=names,emailAddresses,photos,metadata&\(tail)")
        XCTAssertEqual(LivePeopleAPI.path(.otherContacts, pageToken: nil, syncToken: nil),
                       "/otherContacts?readMask=names,emailAddresses,photos,metadata&\(tail)")
        XCTAssertEqual(LivePeopleAPI.path(.directory, pageToken: nil, syncToken: nil),
                       "/people:listDirectoryPeople?readMask=names,emailAddresses,photos,metadata&sources=DIRECTORY_SOURCE_TYPE_DOMAIN_PROFILE&\(tail)")
    }

    func testTokensArePercentEncoded() {
        XCTAssertEqual(LivePeopleAPI.path(.contacts, pageToken: "a+b/c=", syncToken: nil),
                       "/people/me/connections?personFields=names,emailAddresses,photos,metadata&pageSize=1000&requestSyncToken=true&pageToken=a%2Bb%2Fc%3D")
        XCTAssertEqual(LivePeopleAPI.path(.otherContacts, pageToken: nil, syncToken: "s&t"),
                       "/otherContacts?readMask=names,emailAddresses,photos,metadata&pageSize=1000&requestSyncToken=true&syncToken=s%26t")
    }

    func testTheSessionKeepsNoURLCache() {
        let config = LivePeopleAPI.sessionConfiguration
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }
}
