import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class MessageMapperTests: XCTestCase {
    func testMapMessage() {
        let meta = GmailMessageMeta(
            id: "M1", threadId: "T1", labelIds: ["INBOX", "WORK"], snippet: "hi",
            internalDate: "1700000000000", sizeEstimate: 42,
            payload: .init(headers: [
                .init(name: "From", value: "a@b.com"),
                .init(name: "Subject", value: "Hello"),
                .init(name: "To", value: "me@x.com"),
            ]))
        let (msg, labels, thread) = MessageMapper.message(meta, accountId: Account.migratedID)
        XCTAssertEqual(msg.id, "M1")
        XCTAssertEqual(msg.threadId, "T1")
        XCTAssertEqual(msg.subject, "Hello")
        XCTAssertEqual(msg.sender, "a@b.com")
        XCTAssertEqual(msg.toRecipients, "me@x.com")
        XCTAssertEqual(Set(labels.map(\.labelId)), ["INBOX", "WORK"])
        XCTAssertTrue(labels.allSatisfy { $0.messageId == "M1" })
        XCTAssertEqual(thread.id, "T1")
        XCTAssertEqual(msg.internalDate, Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// Fix round 1 on GRE-205 Task 8: the message, its thread AND every one of its labels all carry
    /// the account PASSED IN, not a placeholder. Before this fix only the message and thread were
    /// re-stamped afterward by `SyncEngine.ingest`; the labels kept whatever this function gave them,
    /// which was always `Account.migratedID` regardless of which account was actually syncing. A
    /// non-default account here is the fixture that would have missed that: a test that only ever
    /// asks for the migrated account cannot see a bug that only shows up under a different one.
    func testMapStampsTheGivenAccountOnTheMessageThreadAndEveryLabel() {
        let meta = GmailMessageMeta(id: "M1", threadId: "T1", labelIds: ["INBOX", "WORK"])
        let (msg, labels, thread) = MessageMapper.message(meta, accountId: "second")
        XCTAssertEqual(msg.accountId, "second")
        XCTAssertEqual(thread.accountId, "second")
        XCTAssertEqual(Set(labels.map(\.accountId)), ["second"], "a label kept the placeholder account")
    }

    func testMapDetectsAttachmentFromContentType() {
        // The metadata sync returns headers only (no MIME parts), so a top-level multipart/mixed
        // Content-Type is the attachment signal (it wraps the body plus attachment parts).
        let mixed = GmailMessageMeta(id: "M1", threadId: "T1",
            payload: .init(headers: [.init(name: "Content-Type", value: "multipart/mixed; boundary=\"abc\"")]))
        XCTAssertTrue(MessageMapper.message(mixed, accountId: Account.migratedID).message.hasAttachments)

        let alternative = GmailMessageMeta(id: "M2", threadId: "T2",
            payload: .init(headers: [.init(name: "Content-Type", value: "multipart/alternative; boundary=\"x\"")]))
        XCTAssertFalse(MessageMapper.message(alternative, accountId: Account.migratedID).message.hasAttachments)

        let noHeaders = GmailMessageMeta(id: "M3", threadId: "T3", payload: .init(headers: []))
        XCTAssertFalse(MessageMapper.message(noHeaders, accountId: Account.migratedID).message.hasAttachments)
    }

    func testMapLabel() {
        let l = MessageMapper.label(GmailLabel(id: "WORK", name: "Work", type: "user"), accountId: Account.migratedID)
        XCTAssertEqual(l.id, "WORK")
        XCTAssertEqual(l.name, "Work")
    }

    func testMapLabelColorAndVisibility() {
        // GRE-217: MessageMapper.label carries the get-fetched color + visibility onto the stored Label.
        let l = MessageMapper.label(GmailLabel(
            id: "Label_3", name: "Mercury", type: "user",
            color: .init(textColor: "#000000", backgroundColor: "#8e63ce"),
            messageListVisibility: "show", labelListVisibility: "labelShow"), accountId: Account.migratedID)
        XCTAssertEqual(l.textColor, "#000000")
        XCTAssertEqual(l.bgColor, "#8e63ce")
        XCTAssertEqual(l.messageListVisibility, "show")
        XCTAssertEqual(l.labelListVisibility, "labelShow")

        // No color object -> nil color fields (not empty strings).
        let plain = MessageMapper.label(GmailLabel(id: "INBOX", name: "INBOX", type: "system"), accountId: Account.migratedID)
        XCTAssertNil(plain.textColor)
        XCTAssertNil(plain.bgColor)
    }

    /// The account is stamped exactly as given, not defaulted (GRE-511): `LabelManager` writes each
    /// label under the account whose credentials fetched it, and this is the one place that stamp is
    /// applied.
    func testLabelStampsTheGivenAccount() {
        let l = MessageMapper.label(GmailLabel(id: "Label_1", name: "Work", type: "user"), accountId: "second")
        XCTAssertEqual(l.accountId, "second")
    }
}
