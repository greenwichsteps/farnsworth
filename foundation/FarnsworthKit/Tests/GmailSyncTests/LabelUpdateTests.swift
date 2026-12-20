import XCTest
@testable import GmailSync
@testable import GmailAPI
@testable import MailStore

/// GRE-217's write half: setting a label's colour and visibility.
final class LabelUpdateTests: XCTestCase {
    private func manager() async throws -> (LabelManager, FakeGmailAPI, MailStore) {
        let api = FakeGmailAPI()
        let store = try MailStore()
        api.labels = [GmailLabel(id: "L1", name: "Mercury", type: "user")]
        try await store.upsertLabels([Label(id: "L1", name: "Mercury", type: "user")])
        return (LabelManager(api: api, store: store, accountId: Account.migratedID), api, store)
    }

    /// Gmail accepts only its own palette and answers anything else with a bare 400. Caught here so
    /// the caller gets a precise error instead of a generic failure from the wire.
    func testAColourGmailWouldRejectNeverReachesTheAPI() async throws {
        let (labels, api, _) = try await manager()

        do {
            _ = try await labels.update(labelID: "L1", background: "#123456")
            XCTFail("an off-palette colour was accepted")
        } catch let e as LabelColorRejected {
            XCTAssertEqual(e.hex, "#123456")
        }
        XCTAssertNil(api.lastLabelPatch, "the call went out anyway")
    }

    /// `bgColor` is a BACKGROUND colour with a foreground Gmail pairs with it. Sending the background
    /// alone would leave the previous text colour on it, which is how a label ends up black on navy.
    func testAPaletteColourSendsGmailsOwnPairedTextColour() async throws {
        let (labels, api, _) = try await manager()

        _ = try await labels.update(labelID: "L1", background: "#8e63ce")

        XCTAssertEqual(api.lastLabelPatch?.background, "#8e63ce")
        XCTAssertEqual(api.lastLabelPatch?.text, "#ffffff", "Gmail pairs white with this purple")
    }

    /// The reason every field is optional. Gmail reads an omitted key as "leave it alone", so a
    /// colour change must not restate the name — restating it is how a rename race clobbers one.
    func testChangingOnlyTheColourDoesNotSendTheName() async throws {
        let (labels, api, _) = try await manager()

        _ = try await labels.update(labelID: "L1", background: "#16a766")

        XCTAssertNil(api.lastLabelPatch?.name, "the name was sent on a colour-only change")
        XCTAssertNil(api.lastLabelPatch?.labelListVisibility)
        XCTAssertNil(api.lastLabelPatch?.messageListVisibility)
    }

    func testVisibilityIsSentAsGmailsOwnStrings() async throws {
        let (labels, api, _) = try await manager()

        _ = try await labels.update(labelID: "L1", inLabelList: .showIfUnread, inMessageList: .hide)

        XCTAssertEqual(api.lastLabelPatch?.labelListVisibility, "labelShowIfUnread")
        XCTAssertEqual(api.lastLabelPatch?.messageListVisibility, "hide")
    }

    /// The store has to carry the change, or the sidebar keeps drawing the old colour until the next
    /// full sync — and a full sync is the only thing that re-reads colours (GRE-485).
    func testTheStoreIsUpdatedWithoutWaitingForASync() async throws {
        let (labels, _, store) = try await manager()

        _ = try await labels.update(labelID: "L1", background: "#fb4c2f")

        let stored = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "L1" }
        XCTAssertEqual(stored?.bgColor, "#fb4c2f")
    }

    func testRenamingStillWorksAndLeavesTheColourAlone() async throws {
        let (labels, api, _) = try await manager()
        _ = try await labels.update(labelID: "L1", background: "#fb4c2f")

        _ = try await labels.update(labelID: "L1", name: "Mercury Project")

        XCTAssertEqual(api.lastLabelPatch?.name, "Mercury Project")
        XCTAssertNil(api.lastLabelPatch?.background, "a rename must not restate the colour")
        XCTAssertEqual(api.labels.first { $0.id == "L1" }?.color?.backgroundColor, "#fb4c2f",
                       "the colour was lost on a rename")
    }
}

final class LabelPaletteTests: XCTestCase {
    func testGmailsOwnColoursAreFound() {
        XCTAssertEqual(LabelPalette.entry(forBackground: "#8e63ce")?.name, "Purple")
        XCTAssertTrue(LabelPalette.accepts("#fad165"))
    }

    /// Case, because Gmail has been observed returning both and a stored value round-trips through us.
    func testLookupIsCaseInsensitive() {
        XCTAssertNotNil(LabelPalette.entry(forBackground: "#8E63CE"))
    }

    /// Nil, never a nearest match: substituting would show one colour and save another, and the user
    /// would only find out by opening Gmail.
    func testAnUnknownColourIsNilRatherThanTheNearestMatch() {
        XCTAssertNil(LabelPalette.entry(forBackground: "#8e63cf"))
        XCTAssertNil(LabelPalette.entry(forBackground: nil))
        XCTAssertFalse(LabelPalette.accepts("#123456"))
    }

    /// Every entry pairs a foreground Gmail chose. A missing or empty one would put default-coloured
    /// text on a coloured chip.
    func testEveryEntryCarriesAPairedTextColour() {
        for e in LabelPalette.all {
            XCTAssertTrue(e.text == "#000000" || e.text == "#ffffff", "\(e.name) has text \(e.text)")
            XCTAssertTrue(e.background.hasPrefix("#") && e.background.count == 7, e.background)
        }
        XCTAssertEqual(Set(LabelPalette.all.map(\.background)).count, LabelPalette.all.count,
                       "a colour is listed twice")
    }
}
