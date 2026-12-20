import XCTest
import GmailAPI
@testable import GmailSync

final class SendAsManagerTests: XCTestCase {
    func testListMapsWireToDomain() async throws {
        let fake = FakeGmailAPI()
        fake.sendAsAddresses = [
            // Real Gmail returns verificationStatus "unspecified" for the PRIMARY (the field only
            // applies to custom aliases), so the primary must be treated as verified via isPrimary.
            GmailSendAs(sendAsEmail: "me@example.com", displayName: "Me",
                        signature: "<p>Primary sig</p>", isPrimary: true, isDefault: true,
                        verificationStatus: "verificationStatusUnspecified"),
            GmailSendAs(sendAsEmail: "alias@example.com", replyToAddress: "reply@x.com",
                        signature: "<p>Alias sig</p>", treatAsAlias: true,
                        verificationStatus: "pending"),
        ]
        let list = try await SendAsManager(api: fake).list()
        XCTAssertEqual(list.count, 2)

        let primary = try XCTUnwrap(list.first { $0.email == "me@example.com" })
        XCTAssertEqual(primary.displayName, "Me")
        XCTAssertEqual(primary.signatureHTML, "<p>Primary sig</p>")
        XCTAssertTrue(primary.isPrimary)
        XCTAssertTrue(primary.isDefault)
        XCTAssertTrue(primary.isVerified)                 // "accepted" -> verified

        let alias = try XCTUnwrap(list.first { $0.email == "alias@example.com" })
        XCTAssertEqual(alias.replyTo, "reply@x.com")
        XCTAssertEqual(alias.signatureHTML, "<p>Alias sig</p>")
        XCTAssertTrue(alias.treatAsAlias)
        XCTAssertFalse(alias.isPrimary)
        XCTAssertFalse(alias.isVerified)                  // "pending" -> not verified
    }

    func testVerificationStatusMapping() {
        func verified(_ status: String?, isPrimary: Bool = false) -> Bool {
            SendAsAddress(wire: GmailSendAs(sendAsEmail: "x@y.com", isPrimary: isPrimary,
                                            verificationStatus: status)).isVerified
        }
        // Custom aliases: only "accepted" is usable.
        XCTAssertTrue(verified("accepted"))
        XCTAssertFalse(verified("pending"))
        XCTAssertFalse(verified("verificationStatusUnspecified"))
        XCTAssertFalse(verified(nil))
        // The primary is implicitly verified regardless of verificationStatus (Gmail returns
        // "unspecified" for it — the field only applies to custom aliases).
        XCTAssertTrue(verified("verificationStatusUnspecified", isPrimary: true))
        XCTAssertTrue(verified(nil, isPrimary: true))
    }
}
