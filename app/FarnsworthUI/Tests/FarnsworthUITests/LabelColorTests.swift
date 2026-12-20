import XCTest
import MailStore
@testable import FarnsworthUI

/// Drawing a Gmail label's colour in a UI Gmail did not pick it for (GRE-407).
final class LabelColorTests: XCTestCase {
    private let lightGround = DSColor.hex("#F5F5F5")   // the macOS 27 sidebar, light
    private let darkGround = DSColor.hex("#323232")    // and dark

    /// The floor itself, pinned.
    ///
    /// Every other assertion here compares against `LabelColor.minimumRatio`, which is right — they
    /// test "meets our floor" and should follow it if the floor moves deliberately. But it also means
    /// lowering the constant to 1 would make the whole file pass while every swatch went invisible.
    /// This is the one test that would fail.
    func testTheFloorIsThreeToOne() {
        XCTAssertEqual(LabelColor.minimumRatio, 3,
                       "the AA threshold for non-text graphics; 4.5 is for body text and these carry none")
    }

    // MARK: the maths, checked against values that can be verified by hand

    func testBlackOnWhiteIsTheMaximumRatio() {
        let ratio = LabelColor.contrast(DSColor.hex("#000000"), DSColor.hex("#FFFFFF"))
        XCTAssertEqual(ratio, 21, accuracy: 0.01)
    }

    func testAColourAgainstItselfHasNoContrast() {
        XCTAssertEqual(LabelColor.contrast(DSColor.hex("#8e63ce"), DSColor.hex("#8e63ce")),
                       1, accuracy: 0.0001)
    }

    /// Pinned against the published sRGB value rather than against our own implementation, so a
    /// mistake in the gamma expansion cannot agree with itself.
    func testLuminanceUsesTheGammaExpansionNotTheRawChannels() {
        // Mid-grey #808080 is 0.2159 in linear light, NOT 0.5.
        XCTAssertEqual(LabelColor.luminance(DSColor.hex("#808080")), 0.2159, accuracy: 0.001)
        XCTAssertEqual(LabelColor.luminance(DSColor.hex("#FFFFFF")), 1, accuracy: 0.0001)
        XCTAssertEqual(LabelColor.luminance(DSColor.hex("#000000")), 0, accuracy: 0.0001)
    }

    // MARK: parsing, which takes input from a server rather than from us

    func testAGmailColourParses() {
        let c = LabelColor.parse("#8e63ce")
        XCTAssertEqual(c?.r ?? 0, 142.0 / 255, accuracy: 0.001)
        XCTAssertEqual(c?.g ?? 0, 99.0 / 255, accuracy: 0.001)
        XCTAssertEqual(c?.b ?? 0, 206.0 / 255, accuracy: 0.001)
    }

    func testTheHashIsOptional() {
        XCTAssertEqual(LabelColor.parse("8e63ce"), LabelColor.parse("#8e63ce"))
    }

    /// `DSColor.hex` returns BLACK for anything it cannot parse, which is right for our own tokens
    /// and wrong for a value off the wire: it would put an invisible swatch on the dark sidebar with
    /// nothing to say why. Nil means "no colour", and the view draws nothing.
    func testJunkIsNilAndNotBlack() {
        for junk in ["", "#", "nope", "#12345", "#1234567", "#12345g", "rgb(1,2,3)"] {
            XCTAssertNil(LabelColor.parse(junk), "\(junk) was accepted as a colour")
        }
        XCTAssertNil(LabelColor.parse(nil))
    }

    func testALabelWithNoColourGetsNoSwatch() {
        XCTAssertNil(LabelColor.swatch(for: nil, on: lightGround))
        XCTAssertNil(LabelColor.swatch(for: "not a colour", on: lightGround))
    }

    // MARK: the rule itself

    /// The common case: Gmail's colour is already visible and is used exactly.
    func testAVisibleColourIsUsedUnchanged() {
        let swatch = LabelColor.swatch(for: "#8e63ce", on: lightGround)
        XCTAssertEqual(swatch, LabelColor.parse("#8e63ce"))
    }

    /// The case this rule exists for. Gmail offers near-black labels, which are legible in its own
    /// white chips and invisible on our dark sidebar.
    func testANearBlackLabelIsLiftedOffTheDarkSidebar() throws {
        let swatch = try XCTUnwrap(LabelColor.swatch(for: "#000000", on: darkGround))
        XCTAssertGreaterThanOrEqual(LabelColor.contrast(swatch, darkGround), LabelColor.minimumRatio)
    }

    /// And its mirror, which the dark mode alone would have missed.
    func testANearWhiteLabelIsDarkenedOffTheLightSidebar() throws {
        let swatch = try XCTUnwrap(LabelColor.swatch(for: "#FFFFFF", on: lightGround))
        XCTAssertGreaterThanOrEqual(LabelColor.contrast(swatch, lightGround), LabelColor.minimumRatio)
    }

    /// Blended rather than substituted: a user who coloured a label purple should still see purple,
    /// just a purple they can find. A near-black purple lifted on the dark ground must stay purple,
    /// which means blue stays the dominant channel and red stays above green.
    func testLiftingAColourKeepsItsHue() throws {
        let swatch = try XCTUnwrap(LabelColor.swatch(for: "#1a0033", on: darkGround))
        XCTAssertGreaterThan(swatch.b, swatch.r, "the purple lost its blue")
        XCTAssertGreaterThan(swatch.r, swatch.g, "the purple turned teal")
    }

    /// The direction comes from the GROUND, not from the label: only the ground can say which way has
    /// room.
    ///
    /// It takes two different labels to show that, and the first version of this test used one. A
    /// MID-grey is far from both extremes and clears 3:1 against either ground, so it never moves and
    /// the test asserted a change that correctly did not happen. The colours that move are the ones
    /// NEAR a ground, and each of them is near only one.
    func testTheDirectionFollowsTheGroundNotTheLabel() throws {
        // #434343 is one of Gmail's own, and it sits almost on the dark sidebar.
        let nearDark = DSColor.hex("#434343")
        let lifted = try XCTUnwrap(LabelColor.swatch(for: "#434343", on: darkGround))
        XCTAssertGreaterThan(LabelColor.luminance(lifted), LabelColor.luminance(nearDark),
                             "a near-black label was not lifted off the dark ground")

        // #efefef is too, and it sits almost on the light one.
        let nearLight = DSColor.hex("#efefef")
        let darkened = try XCTUnwrap(LabelColor.swatch(for: "#efefef", on: lightGround))
        XCTAssertLessThan(LabelColor.luminance(darkened), LabelColor.luminance(nearLight),
                          "a near-white label was not darkened against the light ground")
    }

    /// The other half of the same rule: a colour that was already fine is never repainted.
    ///
    /// #808080 is used rather than any mid-grey because the window is narrower than it looks. Solving
    /// for the greys that clear 3:1 against BOTH of our sidebar grounds gives exactly #7b7b7b through
    /// #8e8e8e, twenty values out of 256. That is the measurement that makes this guard worth having
    /// rather than theoretical: #6a6a6a looks like a safe mid-grey and is 2.37:1 on the dark sidebar.
    func testAColourThatIsAlreadyVisibleOnBothThemesIsNeverRepainted() {
        XCTAssertEqual(LabelColor.swatch(for: "#808080", on: lightGround), DSColor.hex("#808080"))
        XCTAssertEqual(LabelColor.swatch(for: "#808080", on: darkGround), DSColor.hex("#808080"))
    }

    /// And the trap that measurement exposed: a grey most people would call safe is not.
    func testAPlausibleLookingMidGreyStillNeedsLiftingOnTheDarkSidebar() throws {
        XCTAssertLessThan(LabelColor.contrast(DSColor.hex("#6a6a6a"), darkGround), LabelColor.minimumRatio)
        let lifted = try XCTUnwrap(LabelColor.swatch(for: "#6a6a6a", on: darkGround))
        XCTAssertGreaterThanOrEqual(LabelColor.contrast(lifted, darkGround), LabelColor.minimumRatio)
        // …while the same colour is left exactly as it is on the light one.
        XCTAssertEqual(LabelColor.swatch(for: "#6a6a6a", on: lightGround), DSColor.hex("#6a6a6a"))
    }

    /// Every colour Gmail actually offers must come out visible on BOTH themes. This is the assertion
    /// that would have caught shipping the raw hex.
    func testEveryGmailPaletteColourIsVisibleOnBothThemes() throws {
        // Gmail's label palette, as its API returns it.
        let palette = ["#000000", "#434343", "#666666", "#999999", "#cccccc", "#efefef", "#f3f3f3",
                       "#ffffff", "#fb4c2f", "#ffad47", "#fad165", "#16a766", "#43d692", "#4a86e8",
                       "#a479e2", "#f691b3", "#f6c5be", "#ffe6c7", "#c9daf8", "#e4d7f5", "#fcdee8",
                       "#8e63ce", "#3d4592", "#285bac", "#0d3472", "#076239", "#1a764d", "#83334c"]
        for hex in palette {
            for ground in [lightGround, darkGround] {
                let swatch = try XCTUnwrap(LabelColor.swatch(for: hex, on: ground), "\(hex) got no swatch")
                XCTAssertGreaterThanOrEqual(
                    LabelColor.contrast(swatch, ground), LabelColor.minimumRatio - 0.001,
                    "\(hex) is invisible on \(ground == darkGround ? "dark" : "light")")
            }
        }
    }
}

/// The sidebar's half of GRE-407: the store already held these colours, and the model now publishes
/// them without `SidebarItem` having to carry one.
@MainActor
final class SidebarLabelColorTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "L1", name: "Mercury", type: "user", textColor: "#ffffff", bgColor: "#8e63ce"),
            Label(id: "L2", name: "Plain", type: "user"),
        ])
        return s
    }

    func testAUserLabelsColourIsPublished() async throws {
        let model = SidebarModel(store: try await store())
        await model.load(accounts: [Account.migratedID])
        XCTAssertEqual(model.colour(for: UserLabel(account: Account.migratedID, labelID: "L1", name: "L1")), "#8e63ce")
    }

    /// A label with no colour must be ABSENT rather than present-and-empty: the view asks the map and
    /// draws no swatch for a miss, so an empty string would become a parse failure one layer down
    /// instead of a plain "no colour" here.
    func testALabelWithNoColourIsAbsentFromTheMap() async throws {
        let model = SidebarModel(store: try await store())
        await model.load(accounts: [Account.migratedID])
        XCTAssertNil(model.colour(for: UserLabel(account: Account.migratedID, labelID: "L2", name: "L2")))
    }

    /// System mailboxes carry no colour in Gmail, live-confirmed on this account (GRE-217). Publishing
    /// one for them would make Inbox look like a user label.
    func testSystemMailboxesCarryNoColour() async throws {
        let model = SidebarModel(store: try await store())
        await model.load(accounts: [Account.migratedID])
        XCTAssertNil(model.colour(for: UserLabel(account: Account.migratedID, labelID: "INBOX", name: "INBOX")))
    }

    /// The end-to-end shape the sidebar draws: Gmail's stored hex, through the contrast rule, on both
    /// grounds. Mercury is the founder's own label and its colour is `#8e63ce`.
    func testTheFoundersOwnLabelIsVisibleOnBothThemes() throws {
        for dark in [false, true] {
            let ground = LabelColor.sidebarGround(dark: dark)
            let swatch = try XCTUnwrap(LabelColor.swatch(for: "#8e63ce", on: ground))
            XCTAssertGreaterThanOrEqual(LabelColor.contrast(swatch, ground),
                                        LabelColor.minimumRatio - 0.001,
                                        "Mercury is invisible on \(dark ? "dark" : "light")")
        }
    }
}

/// The GRE-391 membership chips carrying their label's Gmail colour (GRE-407, second half).
@MainActor
final class RowChipColorTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "L1", name: "Mercury", type: "user", textColor: "#ffffff", bgColor: "#8e63ce"),
            Label(id: "L2", name: "Plain", type: "user"),
        ])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "L1"),
                                         MessageLabel(messageId: "m1", labelId: "L2")])
        return s
    }

    /// Viewed from the Mercury label, not from the Inbox: a chip for the mailbox you are ALREADY
    /// looking at is suppressed by design (GRE-391), so viewing the Inbox is the one place the Inbox
    /// chip cannot appear.
    private func chips(viewing item: SidebarItem = .userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Mercury")))
        async throws -> [RowChip] {
        let model = MailListModel(store: try await store())
        await model.load(item, accounts: [Account.migratedID])
        return model.rows.first?.chips ?? []
    }

    func testAColouredLabelsChipCarriesItsHex() async throws {
        // Viewed from the Inbox, so Mercury is a chip rather than the mailbox on screen.
        let chips = try await chips(viewing: .systemLabel(id: "INBOX", name: "Inbox"))
        let mercury = chips.first { $0.name == "Mercury" }
        XCTAssertEqual(mercury?.colorHex, "#8e63ce")
    }

    /// A user label Gmail never coloured keeps the neutral accent tint, so the chip must carry no
    /// colour rather than an empty string a parse would then have to reject.
    func testAnUncolouredLabelsChipCarriesNone() async throws {
        let plain = try await chips().first { $0.name == "Plain" }
        XCTAssertNotNil(plain, "the uncoloured label lost its chip entirely")
        XCTAssertNil(plain?.colorHex)
    }

    /// Mailboxes have no colour in Gmail, and a coloured "Inbox" chip would read as a user label.
    func testTheInboxChipIsNeverColoured() async throws {
        let inbox = try await chips().first { $0.isSystem }
        XCTAssertNotNil(inbox)
        XCTAssertNil(inbox?.colorHex)
    }

    /// The chip is a FILL, so the raw colour is used and the TEXT is what has to clear contrast.
    /// This is the pair the view draws.
    func testTheTextOnAChipIsLegibleOnEveryGmailColour() throws {
        let palette = ["#000000", "#434343", "#666666", "#999999", "#cccccc", "#efefef", "#ffffff",
                       "#fb4c2f", "#ffad47", "#fad165", "#16a766", "#43d692", "#4a86e8", "#a479e2",
                       "#f691b3", "#8e63ce", "#3d4592", "#285bac", "#0d3472", "#076239", "#83334c"]
        for hex in palette {
            let fill = try XCTUnwrap(LabelColor.parse(hex))
            let text = LabelColor.onChip(fill)
            XCTAssertGreaterThanOrEqual(LabelColor.contrast(text, fill), 4.5,
                                        "\(hex) does not carry legible text")
        }
    }

    /// And the outline is the lifted one, which is what stops a near-white label from becoming an
    /// invisible chip on the light list.
    func testANearWhiteChipStillHasAVisibleOutlineOnTheLightList() throws {
        let ground = LabelColor.listGround(dark: false)
        let fill = try XCTUnwrap(LabelColor.parse("#ffffff"))
        XCTAssertLessThan(LabelColor.contrast(fill, ground), LabelColor.minimumRatio,
                          "the fixture is not actually the invisible case")
        XCTAssertGreaterThanOrEqual(LabelColor.contrast(LabelColor.visible(fill, on: ground), ground),
                                    LabelColor.minimumRatio)
    }

    // MARK: the chip treatment (GRE-407, founder decision 2026-09-23)

    /// Gmail's whole published palette, which is the only fixture that would have caught the rule this
    /// one replaced: `onChip` picked whichever of black and white measured higher, and on Mercury that
    /// was 4.83 against 4.35 -- the narrowest gap and the LOWEST winning ratio in the palette, so the
    /// one chip the founder owned was the one it served worst.
    private static let palette = ["#000000", "#434343", "#666666", "#999999", "#cccccc", "#efefef",
                                  "#ffffff", "#fb4c2f", "#ffad47", "#fad165", "#16a766", "#43d692",
                                  "#4a86e8", "#a479e2", "#f691b3", "#8e63ce", "#3d4592", "#285bac",
                                  "#0d3472", "#076239", "#83334c"]

    func testEveryPaletteChipCanBeReadOnBothThemes() {
        for dark in [false, true] {
            let ground = LabelColor.listGround(dark: dark)
            for hex in Self.palette {
                let c = LabelColor.chip(LabelColor.parse(hex)!, on: ground)
                // 4.5 spelled out, NOT `LabelColor.textRatio`: a test that reads the constant it
                // guards passes for free the moment someone lowers it, which is the shape this repo
                // has already shipped once (the hand-copied `searchResultCap`, GRE-432).
                XCTAssertGreaterThanOrEqual(
                    LabelColor.contrast(c.text, c.fill), 4.5,
                    "\(hex) on the \(dark ? "dark" : "light") list reads at "
                        + String(format: "%.2f", LabelColor.contrast(c.text, c.fill)))
            }
        }
    }

    /// The fill is a TINT of the list, not a block on it. Without this the rule could satisfy the test
    /// above by leaving the fill saturated and pushing the ink to black or white, which is exactly the
    /// treatment the founder rejected.
    func testAChipsFillSitsCloseToTheListItIsDrawnOn() {
        for dark in [false, true] {
            let ground = LabelColor.listGround(dark: dark)
            for hex in Self.palette {
                let c = LabelColor.chip(LabelColor.parse(hex)!, on: ground)
                // Likewise a literal: a tint is a tint whatever the constant later says.
                XCTAssertLessThanOrEqual(LabelColor.contrast(c.fill, ground), 1.7,
                                         "\(hex) is a block, not a tint")
            }
        }
    }

    /// The ink keeps the label's HUE rather than collapsing to black or white, which is the whole
    /// point of a tinted chip: the colour is what identifies the label.
    func testTheInkKeepsTheLabelsHue() {
        let ground = LabelColor.listGround(dark: false)
        let mercury = LabelColor.chip(LabelColor.parse("#8e63ce")!, on: ground)
        XCTAssertGreaterThan(mercury.text.b, mercury.text.g, "Mercury's ink lost its purple")
        XCTAssertGreaterThan(mercury.text.r, mercury.text.g)

        let green = LabelColor.chip(LabelColor.parse("#16a766")!, on: ground)
        XCTAssertGreaterThan(green.text.g, green.text.r, "Green's ink lost its green")
    }

    /// A near-white label still produces a chip that is not the list itself.
    func testANearWhiteLabelStillDrawsAVisibleChipOnTheLightList() {
        let c = LabelColor.chip(LabelColor.parse("#ffffff")!, on: LabelColor.listGround(dark: false))
        XCTAssertGreaterThanOrEqual(LabelColor.contrast(c.text, c.fill), 4.5)
    }

}
