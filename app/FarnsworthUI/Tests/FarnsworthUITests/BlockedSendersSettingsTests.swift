import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-577: Settings > Filters lists blocked senders on their own, and Unblock deletes exactly the
/// block's filter on its own account.
@MainActor
final class BlockedSendersSettingsTests: XCTestCase {
    actor Filters: FilterManaging {
        var listed: [String: [MailFilterSpec]]
        private(set) var deletes: [(id: String, accountId: String)] = []
        private(set) var edits: [MailFilterSpec] = []
        init(_ listed: [String: [MailFilterSpec]]) { self.listed = listed }
        func list(accountId: String) async throws -> [MailFilterSpec] { listed[accountId] ?? [] }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {}
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws { edits.append(filter) }
        func delete(id: String, accountId: String) async throws {
            deletes.append((id, accountId))
            listed[accountId]?.removeAll { $0.id == id }
        }
    }

    let b = "second"

    func filters() -> [MailFilterSpec] {
        [MailFilterSpec(accountId: b, id: "block", from: "zed@spam.com", addLabelIds: ["TRASH"]),
         MailFilterSpec(accountId: b, id: "block2", from: "amy@spam.com", addLabelIds: ["TRASH"]),
         // One field more than a block: the user's own filter.
         MailFilterSpec(accountId: b, id: "near", from: "zed@spam.com", subject: "sale",
                        addLabelIds: ["TRASH"]),
         MailFilterSpec(accountId: b, id: "plain", from: "boss@work.com", addLabelIds: ["STARRED"])]
    }

    func testBlocksAreListedApartFromTheFilters() async throws {
        let model = FilterSettingsModel(store: try MailStore(), filtering: Filters([b: filters()]), accountId: b)
        await model.load()
        XCTAssertEqual(model.blockedSenders.map(\.id), ["block2", "block"], "sorted by address")
        XCTAssertEqual(model.filters.map(\.id), ["near", "plain"])
        XCTAssertFalse(model.showsEmptyState)
    }

    /// A read that is cut short (the Settings window closed mid-read) is not a Gmail failure: what is on
    /// screen stays, and no "CancellationError" is shown (live, Mac mini, 2026-11-09). A block made
    /// elsewhere then shows on the next read.
    func testACancelledReadKeepsTheListAndShowsNoError() async throws {
        actor Cancelling: FilterManaging {
            var cancel = false
            let base: [MailFilterSpec]
            init(_ base: [MailFilterSpec]) { self.base = base }
            func setCancel(_ on: Bool) { cancel = on }
            func list(accountId: String) async throws -> [MailFilterSpec] {
                if cancel { throw CancellationError() }
                return base
            }
            func create(_ filter: MailFilterSpec, accountId: String) async throws {}
            func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {}
            func delete(id: String, accountId: String) async throws {}
        }
        let gmail = Cancelling(filters())
        let model = FilterSettingsModel(store: try MailStore(), filtering: gmail, accountId: b)
        await model.load()
        XCTAssertEqual(model.blockedSenders.count, 2)
        await gmail.setCancel(true)
        await model.load()
        XCTAssertNil(model.error, "a cancelled read is not shown as an error")
        XCTAssertEqual(model.blockedSenders.count, 2, "what was on screen stays")
        XCTAssertFalse(model.isLoading)
    }

    /// Review L7 (2026-11-11): a FIRST read cut short leaves the spinner up, not a blank pane.
    func testAFirstReadCutShortKeepsTheSpinner() async throws {
        actor AlwaysCancelled: FilterManaging {
            func list(accountId: String) async throws -> [MailFilterSpec] { throw CancellationError() }
            func create(_ filter: MailFilterSpec, accountId: String) async throws {}
            func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {}
            func delete(id: String, accountId: String) async throws {}
        }
        let model = FilterSettingsModel(store: try MailStore(), filtering: AlwaysCancelled(), accountId: b)
        await model.load()
        XCTAssertFalse(model.hasLoaded)
        XCTAssertTrue(model.isLoading, "neither a list nor a spinner: the pane was blank")
        XCTAssertNil(model.error)
    }

    func testOnlyBlocksIsNotTheNoFiltersEmptyState() async throws {
        let model = FilterSettingsModel(store: try MailStore(),
                                        filtering: Filters([b: Array(filters().prefix(1))]), accountId: b)
        await model.load()
        XCTAssertTrue(model.filters.isEmpty)
        XCTAssertFalse(model.showsEmptyState, "the pane is not empty: it has a blocked sender")
    }

    func testUnblockDeletesTheBlocksOwnFilterOnItsAccount() async throws {
        let fake = Filters([b: filters()])
        let model = FilterSettingsModel(store: try MailStore(), filtering: fake, accountId: b)
        await model.load()
        await model.unblock(model.blockedSenders[1])
        let deletes = await fake.deletes
        XCTAssertEqual(deletes.map(\.id), ["block"])
        XCTAssertEqual(deletes.map(\.accountId), [b])
        XCTAssertEqual(model.blockedSenders.map(\.id), ["block2"])
        XCTAssertEqual(model.filters.map(\.id), ["near", "plain"], "the near miss is untouched")
    }

    func testASpamFilterSaysSoInsteadOfNamingAMissingLabel() {
        let spec = MailFilterSpec(accountId: b, from: "x@y.com", subject: "sale",
                                  addLabelIds: ["SPAM"], removeLabelIds: ["INBOX"])
        XCTAssertEqual(FilterSummary.does(spec, labelNames: [:]), "skip the inbox and send it to Spam")
    }

    // MARK: - Review wave (I2, M5)

    /// An action Gmail's API does not model survives from the list into a save, so the foundation's
    /// refusal to rebuild such a filter can see it.
    func testAnUnmodelledActionSurvivesFromListIntoSave() async throws {
        let template = MailFilterSpec(accountId: b, id: "tpl", from: "x@y.com", removeLabelIds: ["INBOX"],
                                      unreproducible: ["sendTemplate"])
        let fake = Filters([b: [template]])
        let model = FilterSettingsModel(store: try MailStore(), filtering: fake, accountId: b)
        await model.load()
        await model.save(model.filters[0])
        let edits = await fake.edits
        XCTAssertEqual(edits.map(\.unreproducible), [["sendTemplate"]])
    }

    func testAnUnmodelledActionGatesEditAndSaysWhereToGo() {
        let template = MailFilterSpec(accountId: b, id: "tpl", from: "x@y.com", removeLabelIds: ["INBOX"],
                                      unreproducible: ["sendTemplate"])
        XCTAssertFalse(template.isEditableHere)
        let note = FilterSummary.gmailOnlyNote(template)
        XCTAssertEqual(note, "Does something Farnsworth can't show. Edit this filter in Gmail.")
        XCTAssertFalse(note?.contains("sendTemplate") ?? true, "no raw API key names")
        let forwarding = MailFilterSpec(accountId: b, id: "f", from: "x@y.com", forward: "z@y.com")
        XCTAssertTrue(forwarding.isEditableHere)
        XCTAssertEqual(FilterSummary.gmailOnlyNote(forwarding),
                       "Also has settings made in Gmail that Farnsworth keeps but cannot edit.")
        XCTAssertNil(FilterSummary.gmailOnlyNote(MailFilterSpec(accountId: b, from: "x@y.com", addLabelIds: ["STARRED"])))
    }

    func testEveryWriteTellsTheMailboxWhichAccount() async throws {
        var told: [String] = []
        let model = FilterSettingsModel(store: try MailStore(), filtering: Filters([b: filters()]), accountId: b,
                                        onFiltersChanged: { told.append($0) })
        await model.load()
        XCTAssertTrue(told.isEmpty, "a list is not a write")
        await model.unblock(model.blockedSenders[0])
        await model.delete(model.filters[0])
        XCTAssertEqual(told, [b, b])
    }
}
