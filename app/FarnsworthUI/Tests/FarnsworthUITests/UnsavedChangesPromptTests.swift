import AppKit
import XCTest
@testable import FarnsworthUI

/// The Settings window must not close over unsaved vacation edits (founder, 2026-09-23).
final class UnsavedChangesPromptTests: XCTestCase {
    private func response(_ index: Int) -> NSApplication.ModalResponse {
        NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
    }

    func testTheDefaultButtonIsSave() {
        XCTAssertEqual(UnsavedChangesPrompt.buttons(canSave: true).first, "Save")
    }

    /// Save is omitted rather than disabled when the form is blocked: a Save that cannot run is a dead
    /// button, and the user still needs a way out of the window.
    func testABlockedFormIsNotOfferedASave() {
        XCTAssertEqual(UnsavedChangesPrompt.buttons(canSave: false), ["Cancel", "Don't Save"])
    }

    func testEachButtonMapsBackToItsOwnAnswer() {
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(0), canSave: true), .save)
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(1), canSave: true), .cancel)
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(2), canSave: true), .discard)
    }

    /// The reason the titles and this mapping live in one type. `NSAlert` answers by POSITION, so with
    /// Save absent the FIRST button is Cancel — and a switch written against the three-button order
    /// would read that as Save and run a save the form cannot do.
    func testThePositionsShiftWhenSaveIsAbsent() {
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(0), canSave: false), .cancel)
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(1), canSave: false), .discard)
    }

    /// Dismissed some way nobody anticipated. Never read as permission to throw work away.
    func testAnUnrecognisedResponseIsCancel() {
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(5), canSave: true), .cancel)
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: .cancel, canSave: true), .cancel)
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response(2), canSave: false), .cancel)
    }

    func testThePlainMessageSaysTheChangesWillBeLost() {
        XCTAssertEqual(UnsavedChangesPrompt.message(blocker: nil),
                       "Your changes will be lost if you don't save them.")
    }

    /// Telling someone their changes will be lost without saying why they cannot keep them is the
    /// unhelpful half of the truth. The blocker is a sentence of its own elsewhere, so it is lowercased
    /// into this one rather than dropped in mid-sentence with a capital.
    func testABlockedMessageSaysWhyItCannotBeSaved() {
        let text = UnsavedChangesPrompt.message(blocker: "Add a subject or a message before turning it on.")
        XCTAssertTrue(text.hasSuffix("they can't be saved yet: add a subject or a message before turning it on."),
                      text)
    }
}
