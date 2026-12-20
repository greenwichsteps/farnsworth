import XCTest
@testable import GmailAPI

final class WireModelTests: XCTestCase {
    func testDecodeMessageMeta() throws {
        let json = """
        {"id":"M1","threadId":"T1","labelIds":["INBOX","WORK"],"snippet":"hi",
         "internalDate":"1700000000000","sizeEstimate":1234,
         "payload":{"headers":[{"name":"Subject","value":"Hello"},{"name":"From","value":"a@b.com"}]}}
        """.data(using: .utf8)!
        let m = try JSONDecoder().decode(GmailMessageMeta.self, from: json)
        XCTAssertEqual(m.id, "M1")
        XCTAssertEqual(m.labelIds, ["INBOX", "WORK"])
        XCTAssertEqual(m.payload?.headers?.first(where: { $0.name == "Subject" })?.value, "Hello")
    }

    func testDecodeLabelColorAndVisibility() throws {
        // Shape of a users.labels.get response for a colored user label (GRE-217).
        let json = """
        {"id":"Label_3","name":"Mercury","type":"user",
         "messageListVisibility":"show","labelListVisibility":"labelShow",
         "color":{"textColor":"#000000","backgroundColor":"#8e63ce"}}
        """.data(using: .utf8)!
        let l = try JSONDecoder().decode(GmailLabel.self, from: json)
        XCTAssertEqual(l.color?.textColor, "#000000")
        XCTAssertEqual(l.color?.backgroundColor, "#8e63ce")
        XCTAssertEqual(l.messageListVisibility, "show")
        XCTAssertEqual(l.labelListVisibility, "labelShow")

        // A system label (or a user label with no color set) decodes color = nil.
        let system = try JSONDecoder().decode(GmailLabel.self,
            from: #"{"id":"INBOX","name":"INBOX","type":"system"}"#.data(using: .utf8)!)
        XCTAssertNil(system.color)
    }

    func testDecodeVacation() throws {
        // users.settings.vacation shape. startTime/endTime are int64 epoch millis serialized as strings.
        let json = """
        {"enableAutoReply":true,"responseSubject":"Out of office",
         "responseBodyPlainText":"Back Monday.","restrictToContacts":true,
         "startTime":"1700000000000","endTime":"1700600000000"}
        """.data(using: .utf8)!
        let v = try JSONDecoder().decode(GmailVacation.self, from: json)
        XCTAssertEqual(v.enableAutoReply, true)
        XCTAssertEqual(v.responseSubject, "Out of office")
        XCTAssertEqual(v.responseBodyPlainText, "Back Monday.")
        XCTAssertEqual(v.restrictToContacts, true)
        XCTAssertNil(v.restrictToDomain)          // absent -> nil
        XCTAssertEqual(v.startTime, "1700000000000")
        XCTAssertEqual(v.endTime, "1700600000000")
    }

    func testDecodeSendAs() throws {
        // users.settings.sendAs.list entry for an alias with a signature.
        let json = """
        {"sendAsEmail":"alias@example.com","displayName":"Aliased Me",
         "replyToAddress":"reply@example.com","signature":"<p>Cheers</p>",
         "isPrimary":false,"isDefault":true,"treatAsAlias":true,"verificationStatus":"accepted"}
        """.data(using: .utf8)!
        let s = try JSONDecoder().decode(GmailSendAs.self, from: json)
        XCTAssertEqual(s.sendAsEmail, "alias@example.com")
        XCTAssertEqual(s.displayName, "Aliased Me")
        XCTAssertEqual(s.replyToAddress, "reply@example.com")
        XCTAssertEqual(s.signature, "<p>Cheers</p>")
        XCTAssertEqual(s.isDefault, true)
        XCTAssertEqual(s.treatAsAlias, true)
        XCTAssertEqual(s.verificationStatus, "accepted")

        // Primary-only shape (no optional keys) decodes with nils.
        let primary = try JSONDecoder().decode(GmailSendAs.self,
            from: #"{"sendAsEmail":"me@example.com","isPrimary":true}"#.data(using: .utf8)!)
        XCTAssertEqual(primary.isPrimary, true)
        XCTAssertNil(primary.signature)
        XCTAssertNil(primary.verificationStatus)
    }
}
