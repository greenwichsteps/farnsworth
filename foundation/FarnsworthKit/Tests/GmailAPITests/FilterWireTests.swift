import XCTest
@testable import GmailAPI

final class FilterWireTests: XCTestCase {
    func testCreateBodyOmitsIDAndNilFields() throws {
        let f = GmailFilter(id: nil,
                            criteria: .init(from: "boss@example.com"),
                            action: .init(addLabelIds: ["Label_5"]))
        let json = String(decoding: try JSONEncoder().encode(f), as: UTF8.self)
        XCTAssertFalse(json.contains("\"id\""))                       // server assigns id
        XCTAssertTrue(json.contains("\"from\":\"boss@example.com\""))
        XCTAssertTrue(json.contains("\"addLabelIds\":[\"Label_5\"]"))
        XCTAssertFalse(json.contains("\"subject\""))                  // nil criteria field omitted
        XCTAssertFalse(json.contains("\"forward\""))                  // nil action field omitted
    }

    func testDecodeFilterResource() throws {
        let sample = #"{"id":"Filter_1","criteria":{"from":"a@b.com","hasAttachment":true},"action":{"addLabelIds":["L1"],"removeLabelIds":["INBOX"]}}"#
        let f = try JSONDecoder().decode(GmailFilter.self, from: Data(sample.utf8))
        XCTAssertEqual(f.id, "Filter_1")
        XCTAssertEqual(f.criteria?.from, "a@b.com")
        XCTAssertEqual(f.criteria?.hasAttachment, true)
        XCTAssertEqual(f.action?.addLabelIds, ["L1"])
        XCTAssertEqual(f.action?.removeLabelIds, ["INBOX"])
    }

    // decodeFilterList is the settings.filters.list response parser. Live verification (GRE-203
    // T4) revealed Gmail returns 204 No Content (empty body) when the account has no filters, so
    // the parser must map an empty body to [] rather than crashing on JSON decode.
    func testDecodeFilterListEmptyBodyIsEmpty() throws {
        XCTAssertEqual(try LiveGmailAPI.decodeFilterList(Data()).count, 0)          // 204 No Content
    }

    func testDecodeFilterListEmptyObjectIsEmpty() throws {
        XCTAssertEqual(try LiveGmailAPI.decodeFilterList(Data("{}".utf8)).count, 0)  // 200 {}
    }

    func testDecodeFilterListParsesEntries() throws {
        let sample = #"{"filter":[{"id":"Filter_1","criteria":{"from":"a@b.com"},"action":{"addLabelIds":["L1"]}}]}"#
        let filters = try LiveGmailAPI.decodeFilterList(Data(sample.utf8))
        XCTAssertEqual(filters.count, 1)
        XCTAssertEqual(filters.first?.id, "Filter_1")
    }
}
