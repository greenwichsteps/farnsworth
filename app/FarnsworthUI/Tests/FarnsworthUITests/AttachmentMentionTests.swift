import XCTest
@testable import FarnsworthUI

final class AttachmentMentionTests: XCTestCase {
    func testWordingThatMeansAFileIsComing() {
        let yes = [
            "Please see the attached report.",
            "I've attached the invoice.",
            "Attached is the contract.",
            "I'll attach it tomorrow",
            "The attachment has the numbers.",
            "Find the enclosed form.",
            "See the file for details.",
            "Here's the PDF you wanted.",
            "Hi,\nsee attached.\nThanks",
            "I\u{2019}m attaching the slides.",
            "This is attached to this email.",
            "ATTACHED you will find it",
            "No worries, I've attached it.",
            "Not sure it fits, see attached.",
        ]
        for text in yes { XCTAssertTrue(AttachmentMention.mentions(in: text), text) }
    }

    func testWordingThatDoesNot() {
        let no = [
            "",
            "Thanks, talk soon.",
            "There is no attachment.",
            "I sent it without an attachment.",
            "I didn't attach anything.",
            "I can't open your attachment.",
            "Thanks for the attachment.",
            "You attached the wrong one.",
            "Please attach the receipt when you reply.",
            "Could you attach the file?",
            "Her attachment style is anxious.",
            "He has an emotional attachment to the house.",
            "The shed is attached to the garage.",
            "Detach the cable.",
            "Attachments are not allowed here.",
        ]
        for text in no { XCTAssertFalse(AttachmentMention.mentions(in: text), text) }
    }
}
