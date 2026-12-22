import XCTest
import CoreSpotlight
import UniformTypeIdentifiers
import MailStore
@testable import FarnsworthUI

/// What a Spotlight result is called, and how a click on one finds its message again (GRE-578).
final class SpotlightItemTests: XCTestCase {
    private func summary(account: String = "a", id: String = "m1", subject: String? = "Lunch",
                         sender: String? = "\"Ada Lovelace\" <Ada@Example.com>", snippet: String? = "Let&#39;s meet",
                         labels: Set<String> = ["INBOX"]) -> MessageSummary {
        MessageSummary(accountId: account, id: id, threadId: "t", subject: subject, sender: sender, snippet: snippet,
                       date: Date(timeIntervalSince1970: 1_000), labelIds: labels, hasAttachments: false)
    }

    // MARK: Identity

    func testAnIdentifierRoundTripsEvenWithDotsAndColonsInTheAccount() {
        for account in ["primary", "lee@x.com", "a:b.c", "3F2504E0-4F89-11D3-9A0C-0305E82C3301", "ünï"] {
            let ref = MessageRef(accountId: account, id: "18c0ffee")
            XCTAssertEqual(SpotlightIdentity.ref(fromIdentifier: SpotlightIdentity.identifier(for: ref)), ref, account)
        }
    }

    func testTwoAccountsWithTheSameMessageIdGetDifferentIdentifiers() {
        XCTAssertNotEqual(SpotlightIdentity.identifier(for: MessageRef(accountId: "a", id: "m")),
                          SpotlightIdentity.identifier(for: MessageRef(accountId: "b", id: "m")))
    }

    /// Domain identifiers are dot-hierarchical: deleting one deletes its subdomains. An account's
    /// domain must never be a prefix-by-dots of another's.
    func testNoAccountsDomainContainsAnotherAccountsAsASubdomain() {
        let a = SpotlightIdentity.domain(for: "lee@x.com")
        let b = SpotlightIdentity.domain(for: "lee@x.com.au")
        XCTAssertFalse(b.hasPrefix(a + "."))
        XCTAssertEqual(a.split(separator: ".").count, 2, "one dot only: \(a)")
        XCTAssertNotEqual(a, b)
    }

    func testJunkIdentifiersAreRefused() {
        for junk in ["", "m:", "m:zz:1", "m:61", "x:61:1", "m:61:", "m::1"] {
            XCTAssertNil(SpotlightIdentity.ref(fromIdentifier: junk), junk)
        }
    }

    func testAnActivityIsReadOnlyWhenItIsASpotlightResult() {
        let ref = MessageRef(accountId: "a", id: "m1")
        let info: [AnyHashable: Any] = [CSSearchableItemActivityIdentifier: SpotlightIdentity.identifier(for: ref)]
        XCTAssertEqual(SpotlightIdentity.ref(activityType: CSSearchableItemActionType, userInfo: info), ref)
        XCTAssertNil(SpotlightIdentity.ref(activityType: "com.example.other", userInfo: info))
        XCTAssertNil(SpotlightIdentity.ref(activityType: CSSearchableItemActionType, userInfo: nil))
        XCTAssertNil(SpotlightIdentity.ref(activityType: CSSearchableItemActionType, userInfo: [CSSearchableItemActivityIdentifier: 7]))
    }

    // MARK: What is indexed

    func testSpamTrashAndDraftsAreNotIndexableEverythingElseIs() {
        XCTAssertTrue(SpotlightPolicy.isIndexable(summary(labels: ["INBOX", "UNREAD"])))
        XCTAssertTrue(SpotlightPolicy.isIndexable(summary(labels: ["SENT"])))
        XCTAssertTrue(SpotlightPolicy.isIndexable(summary(labels: [])))
        for label in ["SPAM", "TRASH", "DRAFT"] {
            XCTAssertFalse(SpotlightPolicy.isIndexable(summary(labels: ["INBOX", label])), label)
        }
    }

    /// One owner: the labels the store's change log watches are exactly the ones the policy excludes.
    func testTheStoreTracksExactlyTheExcludedLabels() {
        XCTAssertEqual(Set(MailStore.indexTrackedLabels), SpotlightPolicy.excludedLabels)
    }

    func testAnItemCarriesSubjectSenderSnippetAndDateOnly() {
        let item = SpotlightItem(summary())
        XCTAssertEqual(item.identifier, SpotlightIdentity.identifier(for: MessageRef(accountId: "a", id: "m1")))
        XCTAssertEqual(item.domain, SpotlightIdentity.domain(for: "a"))
        XCTAssertEqual(item.title, "Lunch")
        XCTAssertEqual(item.senderName, "Ada Lovelace")
        XCTAssertEqual(item.senderAddress, "Ada@Example.com", "the address as written, case kept")
        XCTAssertEqual(item.snippet, "Let's meet", "Gmail's snippet is HTML-escaped")
        XCTAssertEqual(item.date, Date(timeIntervalSince1970: 1_000))
    }

    func testAMissingSubjectAndABareAddressStillSaySomething() {
        let item = SpotlightItem(summary(subject: "  ", sender: "ada@example.com", snippet: nil))
        XCTAssertEqual(item.title, "(no subject)")
        XCTAssertNil(item.senderName)
        XCTAssertEqual(item.senderAddress, "ada@example.com")
        XCTAssertNil(item.snippet)
    }

    func testTheSearchableItemIsFarnsworthsOwnTypeAndNeverExpires() throws {
        let item = SpotlightItem(summary()).searchableItem()
        XCTAssertEqual(item.uniqueIdentifier, SpotlightIdentity.identifier(for: MessageRef(accountId: "a", id: "m1")))
        XCTAssertEqual(item.domainIdentifier, SpotlightIdentity.domain(for: "a"))
        let set = item.attributeSet
        XCTAssertEqual(set.contentType, "com.greenwichsteps.farnsworth.message")
        XCTAssertEqual(set.title, "Ada Lovelace · Lunch")
        XCTAssertEqual(set.displayName, "Ada Lovelace · Lunch")
        XCTAssertEqual(set.contentDescription, "\(SpotlightItem.dateText(Date(timeIntervalSince1970: 1_000))) · Let's meet")
        XCTAssertEqual(set.authorNames, ["Ada Lovelace"])
        XCTAssertEqual(set.authorEmailAddresses, ["Ada@Example.com"])
        XCTAssertEqual(set.contentCreationDate, Date(timeIntervalSince1970: 1_000))
        XCTAssertNil(set.textContent, "no bodies (founder, 2026-11-06)")
        // CoreSpotlight drops an item after a month by default, silently.
        XCTAssertGreaterThan(item.expirationDate, Date().addingTimeInterval(50 * 365 * 86_400))
    }

    /// Spotlight draws its own layout (sender, date at the right) only for its email types, so a result
    /// says who and when in the lines it does draw (founder, live, 2026-11-10, Apple Mail's results).
    func testAResultSaysWhoAndWhen() {
        let date = Date(timeIntervalSince1970: 1_794_000_000)
        let full = SpotlightItem(summary(snippet: "See you there")).searchableItem().attributeSet
        XCTAssertEqual(full.title, "Ada Lovelace · Lunch")
        let bare = SpotlightItem(summary(sender: "ada@example.com")).searchableItem().attributeSet
        XCTAssertEqual(bare.title, "ada@example.com · Lunch", "no name: the address")
        XCTAssertEqual(SpotlightItem(summary(sender: nil)).searchableItem().attributeSet.title, "Lunch")
        XCTAssertEqual(SpotlightItem.dateText(date), date.formatted(.dateTime.month(.abbreviated).day().year()))
        let undated = MessageSummary(accountId: "a", id: "m2", threadId: "t", subject: "Hi", sender: nil, snippet: "Yo",
                                     date: nil, labelIds: ["INBOX"], hasAttachments: false)
        XCTAssertEqual(SpotlightItem(undated).searchableItem().attributeSet.contentDescription, "Yo")
        XCTAssertFalse((full.title ?? "").contains("\u{2014}"), "no em-dashes in copy")
        XCTAssertEqual(SpotlightIndexState.currentItemFormat, 5, "items already in Spotlight must be written again")
    }

    /// Spotlight matches `authorNames` and `authorEmailAddresses` only for its own email types: with
    /// Farnsworth's type, typing a sender's name found nothing unless it was also in the subject or
    /// snippet (founder, live, 2026-11-10). Keywords are searched for any type.
    func testTheSenderIsSearchableAsKeywords() {
        let set = SpotlightItem(summary()).searchableItem().attributeSet
        XCTAssertEqual(set.keywords, ["Ada Lovelace", "Ada@Example.com"])
        let bare = SpotlightItem(summary(sender: "ada@example.com")).searchableItem().attributeSet
        XCTAssertEqual(bare.keywords, ["ada@example.com"])
        XCTAssertNil(SpotlightItem(summary(sender: nil)).searchableItem().attributeSet.keywords)
    }

    /// As `public.email-message`, choosing a result opened Apple Mail (live, 2026-11-09). The item's type
    /// must not be an email in macOS's eyes, and the app must declare it, or macOS knows nothing of it.
    func testTheItemTypeIsNotAnEmailAndTheAppDeclaresIt() throws {
        let type = SpotlightItem.contentType
        XCTAssertFalse(type.conforms(to: .emailMessage))
        XCTAssertFalse(type.conforms(to: .message))
        // Its conformance to public.content comes from the app's declaration, which the test process
        // does not load, so it is checked in the plist below rather than with `conforms(to:)`.
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Farnsworth/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any], plist.path)
        let declared = try XCTUnwrap(info["UTExportedTypeDeclarations"] as? [[String: Any]])
        let ours = try XCTUnwrap(declared.first { $0["UTTypeIdentifier"] as? String == type.identifier })
        XCTAssertEqual(ours["UTTypeConformsTo"] as? [String], ["public.content"])
    }
    /// GRE-784: when the message was last opened in Farnsworth, which Spotlight ranks by; none when never.
    func testTheItemCarriesWhenItWasLastUsed() {
        let never = SpotlightItem(summary()).searchableItem().attributeSet
        XCTAssertNil(never.lastUsedDate)
        let t = Date(timeIntervalSince1970: 2_000_000)
        let used = SpotlightItem(summary()).usedAt(t).searchableItem().attributeSet
        XCTAssertEqual(used.lastUsedDate, t)
    }
}

/// GRE-594: Spotlight keeps an item for years and shows it to anyone at the Mac; a sign-in code is
/// good for minutes, so it is hidden from both the title and the snippet.
final class SpotlightHidesCodesTests: XCTestCase {
    private func item(subject: String, snippet: String) -> SpotlightItem {
        SpotlightItem(MessageSummary(accountId: "a", id: "m", threadId: "t", subject: subject,
                                     sender: "Shop <no-reply@shop.example>", snippet: snippet, date: Date(),
                                     labelIds: ["INBOX"], hasAttachments: false))
    }

    func testACodeIsHiddenInTitleAndSnippet() {
        let i = item(subject: "Your verification code is 552019", snippet: "Use 552019 to sign in. It expires in 10 minutes.")
        XCTAssertFalse(i.title.contains("552019"), i.title)
        XCTAssertFalse(i.snippet?.contains("552019") ?? false, i.snippet ?? "")
        XCTAssertTrue(i.title.contains("Your verification code is"))
    }

    func testOrdinaryNumbersStay() {
        let i = item(subject: "Order 552019 has shipped", snippet: "Your order of 3 items is on its way.")
        XCTAssertTrue(i.title.contains("552019"), "an order number is not a sign-in code")
    }
}
