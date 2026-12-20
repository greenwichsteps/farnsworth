import XCTest
@testable import MailStore

final class AttachmentTests: XCTestCase {
    func testAttachmentsForMessage() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1", hasAttachments: true)])
        try await store.upsertAttachment(Attachment(id: "A1", messageId: "M1", filename: "doc.pdf"))
        let atts = try await store.attachments(forMessage: "M1")
        XCTAssertEqual(atts.map(\.filename), ["doc.pdf"])
    }
}
