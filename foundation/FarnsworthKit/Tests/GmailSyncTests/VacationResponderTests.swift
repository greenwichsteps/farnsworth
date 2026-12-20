import XCTest
import Foundation
import GmailAPI
@testable import GmailSync

final class VacationResponderTests: XCTestCase {
    func testGetMapsWireToDomain() async throws {
        let fake = FakeGmailAPI()
        fake.vacation = GmailVacation(enableAutoReply: true, responseSubject: "OOO",
                                      responseBodyPlainText: "Back Monday.",
                                      restrictToContacts: true, restrictToDomain: false,
                                      startTime: "1700000000000", endTime: "1700600000000")
        let s = try await VacationResponder(api: fake).get()
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.subject, "OOO")
        XCTAssertEqual(s.bodyPlainText, "Back Monday.")
        XCTAssertTrue(s.restrictToContacts)
        XCTAssertFalse(s.restrictToDomain)
        XCTAssertEqual(s.start, Date(timeIntervalSince1970: 1_700_000_000))   // epoch ms -> Date
        XCTAssertEqual(s.end, Date(timeIntervalSince1970: 1_700_600_000))
    }

    func testUpdateSendsWireAndReturnsDomain() async throws {
        let fake = FakeGmailAPI()
        let settings = VacationSettings(enabled: true, subject: "OOO", bodyPlainText: "Away",
                                        start: Date(timeIntervalSince1970: 1_700_000_000))
        let returned = try await VacationResponder(api: fake).update(settings)
        XCTAssertEqual(fake.updatedVacations.count, 1)
        let sent = try XCTUnwrap(fake.updatedVacations.first)
        XCTAssertEqual(sent.enableAutoReply, true)
        XCTAssertEqual(sent.responseSubject, "OOO")
        XCTAssertEqual(sent.startTime, "1700000000000")                        // Date -> epoch ms string
        XCTAssertEqual(returned.subject, "OOO")
        XCTAssertEqual(returned.start, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testDisableOmitsWindow() async throws {
        // enabled=false with no active window -> times omitted (nil).
        let fake = FakeGmailAPI()
        _ = try await VacationResponder(api: fake).update(VacationSettings(enabled: false))
        let sent = try XCTUnwrap(fake.updatedVacations.first)
        XCTAssertEqual(sent.enableAutoReply, false)
        XCTAssertNil(sent.startTime)
        XCTAssertNil(sent.endTime)
    }

    func testWireRoundTripPreservesFields() {
        let full = VacationSettings(enabled: true, subject: "S", bodyPlainText: "P", bodyHtml: "<p>P</p>",
                                    restrictToContacts: true, restrictToDomain: true,
                                    start: Date(timeIntervalSince1970: 1_700_000_000),
                                    end: Date(timeIntervalSince1970: 1_700_600_000))
        XCTAssertEqual(VacationSettings(wire: full.wire), full)   // domain -> wire -> domain, all fields
    }
}
