import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-480: an open message shows the sender's address and lets you copy it.
///
/// Founder report 2026-09-18: *"in the message pane, i cant actually see
/// the email of the sender, nor can i click on it to see it or something."* Beyond convenience, the
/// address is how you tell a real sender from a lookalike, which is a thing a mail client should make
/// easy rather than impossible.
final class SenderIdentityTests: XCTestCase {

    // MARK: - The address must be shown AS WRITTEN

    /// `DisplayName.address` lowercases on purpose: it seeds the avatar colour, which must not change
    /// with capitalisation, and the GRE-188 trusted-sender list compares against it. Displaying or
    /// copying that value would hand the user an address the sender does not actually use, so the
    /// display path needs its own accessor rather than reusing the normalised one.
    func testTheDisplayedAddressKeepsItsCase() {
        XCTAssertEqual(DisplayName.addressAsWritten("Ada Lovelace <Ada.Lovelace@Example.COM>"),
                       "Ada.Lovelace@Example.COM")
    }

    func testTheNormalisedAddressStillLowercases() {
        XCTAssertEqual(DisplayName.address("Ada Lovelace <Ada.Lovelace@Example.COM>"),
                       "ada.lovelace@example.com",
                       "the avatar colour and the trusted-sender list depend on this staying normalised")
    }

    func testABareAddressNeedsNoAngleBrackets() {
        XCTAssertEqual(DisplayName.addressAsWritten("Someone@Example.com"), "Someone@Example.com")
    }

    func testAHeaderWithNoAddressIsEmpty() {
        XCTAssertEqual(DisplayName.addressAsWritten(""), "")
        XCTAssertEqual(DisplayName.addressAsWritten("Just A Name"), "")
    }

    // MARK: - What the two Copy items put on the pasteboard

    func testCopyAddressIsTheBareAddress() {
        XCTAssertEqual(SenderIdentity.address(name: "Linear", address: "notifications@linear.app"),
                       "notifications@linear.app")
    }

    func testCopyNameAndAddressIsRFC5322Formatted() {
        XCTAssertEqual(SenderIdentity.nameAndAddress(name: "Linear", address: "notifications@linear.app"),
                       "Linear <notifications@linear.app>")
    }

    /// Quoting comes from the foundation `AddressParser`, so a name carrying a comma round-trips as ONE
    /// address rather than splitting into two the next time anything parses it.
    func testANameWithACommaIsQuoted() {
        XCTAssertEqual(SenderIdentity.nameAndAddress(name: "Doe, John", address: "j@x.com"),
                       "\"Doe, John\" <j@x.com>")
    }

    /// With no name there is nothing to prepend, and "<addr>" alone would be worse than the address.
    func testNoNameCopiesJustTheAddress() {
        XCTAssertEqual(SenderIdentity.nameAndAddress(name: "", address: "j@x.com"), "j@x.com")
    }

    /// A sender whose display name IS its address must not read "a@b.com <a@b.com>".
    func testANameThatIsAlreadyTheAddressIsNotDoubled() {
        XCTAssertEqual(SenderIdentity.nameAndAddress(name: "j@x.com", address: "j@x.com"), "j@x.com")
    }

    // MARK: - New Message from a sender's own menu

    /// The menu item that needed the intent to change. `.new` carried nothing, so there was no way to
    /// open compose already addressed to someone.
    @MainActor
    func testNewMessageToAnAddressPrefillsTheRecipient() async throws {
        let s = try MailStore()
        let m = await ComposeModel(intent: .new(to: "notifications@linear.app"), store: s,
                                   composing: NoComposing())
        XCTAssertEqual(m.to, "notifications@linear.app")
        XCTAssertEqual(m.subject, "", "addressing it must not invent a subject")
    }

    /// The ordinary New Message entry points pass no recipient and must stay blank, including for
    /// GRE-469's dirty check: a compose that starts pre-addressed by accident would prompt on Escape.
    @MainActor
    func testAnOrdinaryNewMessageStaysBlank() async throws {
        let s = try MailStore()
        let m = await ComposeModel(intent: .new(to: ""), store: s,
                                   composing: NoComposing())
        XCTAssertEqual(m.to, "")
        XCTAssertFalse(m.isDirty, "a blank compose is not dirty, or Escape would prompt for nothing")
    }

    // MARK: - What the pane hands the view

    /// The two addresses must not be the same value. The normalised one drives the avatar colour and the
    /// trusted-sender comparison; the displayed one is what the user reads and copies.
    @MainActor
    func testThePaneCarriesBothTheNormalisedAndTheWrittenAddress() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T",
                                            sender: "Ada Lovelace <Ada.Lovelace@Example.COM>",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let m = try XCTUnwrap(model.messages.first)
        XCTAssertEqual(m.senderAddressDisplay, "Ada.Lovelace@Example.COM", "shown and copied as written")
        XCTAssertEqual(m.senderAddress, "ada.lovelace@example.com", "normalised for colour and trust")
    }

    /// A sender header with no parseable address yields an empty display address, which is what makes
    /// `SenderToken` fall back to plain text rather than offering a menu of actions that cannot work.
    @MainActor
    func testASenderWithNoAddressHasNothingToShow() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Mailer Daemon",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(try XCTUnwrap(model.messages.first).senderAddressDisplay, "")
    }
}
