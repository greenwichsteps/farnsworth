import XCTest
@testable import GmailAPI

final class HistoryDecodeTests: XCTestCase {
    func testLabelRemovedRecordDecodesMessageID() throws {
        // Gmail shape: labelsRemoved carries {message:{id,threadId,labelIds}, labelIds:[...]}.
        let json = """
        {"messagesAdded":null,"messagesDeleted":null,
         "labelsRemoved":[{"message":{"id":"M1","threadId":"T1","labelIds":["INBOX"]},"labelIds":["INBOX"]}]}
        """.data(using: .utf8)!
        let rec = try JSONDecoder().decode(GmailHistoryRecord.self, from: json)
        XCTAssertEqual(rec.labelsRemoved?.first?.message.id, "M1")
        XCTAssertNil(rec.messagesAdded)
    }
}
