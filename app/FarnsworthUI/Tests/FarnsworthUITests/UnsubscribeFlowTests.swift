import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-574: confirm, then the best method, then offer to archive (founder, 2026-11-06).
///
/// The newsletter lives in the SECOND account, so anything that sends or archives from the first one
/// (the default every fixture would otherwise match) fails here.
@MainActor
final class UnsubscribeFlowTests: XCTestCase {
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    actor FakeOutbox: Outboxing {
        struct Sent: Sendable, Equatable {
            let to: String, cc: String, bcc: String, subject: String, text: String?
            let sendAfter: Date?, from: String?, accountId: String
        }
        private(set) var sent: [Sent] = []
        private(set) var flushes = 0
        var fails = false
        func setFails() { fails = true }
        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                     attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                     threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String {
            if fails { throw URLError(.cannotConnectToHost) }
            sent.append(Sent(to: to, cc: cc, bcc: bcc, subject: subject, text: text, sendAfter: sendAfter,
                             from: from, accountId: accountId))
            return "entry-\(sent.count)"
        }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                  sendAfter: Date?, accountId: String) async throws -> String { "" }
        func flush() async -> [AccountSyncFailure] { flushes += 1; return [] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
        func retry(id: String) async {}
        func cancel(id: String) async {}
        func undo(id: String) async -> Bool { true }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
    }

    actor FakePoster: OneClickUnsubscribing {
        private(set) var posted: [URL] = []
        let result: OneClickResult
        init(_ result: OneClickResult) { self.result = result }
        func post(_ url: URL) async -> OneClickResult { posted.append(url); return result }
    }

    @MainActor final class Opened { var urls: [URL] = []; var succeeds = true }

    private let second = "second"

    private func coordinator(header: String, post: String = "", labels: [String] = ["INBOX"], to: String? = nil,
                             poster: FakePoster = FakePoster(.done), outbox: FakeOutbox = FakeOutbox(),
                             opened: Opened = Opened()) async throws -> (MailboxCoordinator, MailStore) {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "me@first.example", sortIndex: 0,
                                          setupCompletedAt: Date()))
        try await s.upsertAccount(Account(id: second, email: "me@second.example", sortIndex: 1,
                                          setupCompletedAt: Date()))
        for account in [Account.migratedID, second] {
            try await s.upsertLabels(["INBOX", "SPAM", "CATEGORY_UPDATES"].map { Label(id: $0, name: $0, type: "system", accountId: account) })
        }
        try await s.upsertThreads([Thread(id: "T", accountId: second)])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Weekly News <news@list.example>",
                                            toRecipients: to,
                                            subject: "Issue 12", internalDate: Date(timeIntervalSince1970: 1),
                                            listUnsubscribeHeader: header, listUnsubscribePostHeader: post,
                                            accountId: second)])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: "m1", labelId: $0, accountId: second) })
        try await s.setBody(MessageBody(messageId: "m1", plain: "hi", accountId: second), messageID: "m1")
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), outbox: outbox, scopeDefaults: .transient(),
                                   oneClick: poster, openURL: { opened.urls.append($0); return opened.succeeds })
        await c.start()
        await c.select(item: .systemLabel(id: labels.first ?? "INBOX", name: "Inbox"))
        await c.select(.thread(account: second, id: "T"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1"], "the fixture must open the newsletter")
        XCTAssertFalse(c.isModalPresented, "nothing else may hold the keyboard, or the modal checks are vacuous")
        return (c, s)
    }

    private func request(_ c: MailboxCoordinator) throws -> UnsubscribeDialog {
        c.requestUnsubscribe(messageID: "m1", accountID: second)
        return try XCTUnwrap(c.unsubscribeDialog)
    }

    func testOneClickConfirmsThenPostsThenOffersArchive() async throws {
        let poster = FakePoster(.done)
        let (c, _) = try await coordinator(header: "<https://list.example/u?t=1>, <mailto:u@list.example>",
                                           post: "List-Unsubscribe=One-Click", poster: poster)
        let d = try request(c)
        XCTAssertEqual(d.title, "Unsubscribe from Weekly News?")
        XCTAssertEqual(d.message, "Farnsworth will ask list.example to remove you from this list.")
        XCTAssertTrue(c.isModalPresented, "the alert takes the keyboard like every dialog here")
        let posted0 = await poster.posted
        XCTAssertTrue(posted0.isEmpty, "nothing is sent before the user confirms")

        c.dismissUnsubscribe()   // what the alert's own dismissal does before the action runs
        await c.unsubscribe(d, by: d.offer.best)

        let posted = await poster.posted
        XCTAssertEqual(posted, [URL(string: "https://list.example/u?t=1")!])
        let after = try XCTUnwrap(c.unsubscribeDialog)
        XCTAssertEqual(after.title, "Unsubscribed from Weekly News.")
        XCTAssertEqual(after.message, "Archive this conversation?")
    }

    func testArchiveArchivesTheOpenConversationInItsOwnAccount() async throws {
        let (c, s) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        let offer = try XCTUnwrap(c.unsubscribeDialog)
        c.dismissUnsubscribe()
        await c.archiveAfterUnsubscribe(offer)

        let pend = try await s.pendingMutations(accountId: second)
        XCTAssertTrue(pend.contains { $0.messageId == "m1" && $0.accountId == second && $0.removeLabelIDs.contains("INBOX") },
                      "Archive must take the newsletter out of the second account's Inbox")
        XCTAssertNil(c.unsubscribeDialog)
    }

    func testKeepArchivesNothing() async throws {
        let (c, s) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        c.dismissUnsubscribe()
        let pend = try await s.pendingMutations(accountId: second)
        XCTAssertTrue(pend.isEmpty)
        XCTAssertNil(c.unsubscribeDialog)
        XCTAssertFalse(c.isModalPresented)
    }

    /// Not in the Inbox: there is nothing to archive, so nobody is asked.
    func testOutsideTheInboxNoArchiveQuestion() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click",
                                           labels: ["CATEGORY_UPDATES"])
        let d = try request(c)
        XCTAssertNil(d.archiveTarget)
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertNil(c.unsubscribeDialog)
    }

    func testCancelSendsNothing() async throws {
        let poster = FakePoster(.done)
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click",
                                           poster: poster)
        _ = try request(c)
        c.dismissUnsubscribe()
        XCTAssertNil(c.unsubscribeDialog)
        let posted = await poster.posted
        XCTAssertTrue(posted.isEmpty)
    }

    /// A refused one-click says so and offers the email, which then goes from the SECOND account.
    func testARefusedOneClickOffersTheEmailWhichGoesFromTheMessagesAccount() async throws {
        let poster = FakePoster(.refused(status: 500))
        let outbox = FakeOutbox()
        let (c, _) = try await coordinator(
            header: "<https://list.example/u>, <mailto:leave@list.example?subject=Remove%20me&cc=other@else.example>",
            post: "List-Unsubscribe=One-Click", poster: poster, outbox: outbox)
        c.undoSendSeconds = 10
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)

        let failed = try XCTUnwrap(c.unsubscribeDialog)
        XCTAssertEqual(failed.title, "Couldn't unsubscribe from Weekly News.")
        XCTAssertEqual(failed.message, "list.example did not accept the request.")
        guard case .failed(_, let fallback?) = failed.stage else { return XCTFail("no fallback offered") }
        XCTAssertEqual(UnsubscribeDialog.caption(fallback), "Send Unsubscribe Email")

        c.dismissUnsubscribe()
        await c.unsubscribe(failed, by: fallback)
        let sent = await outbox.sent
        XCTAssertEqual(sent.count, 1)
        let email = try XCTUnwrap(sent.first)
        XCTAssertEqual(email.to, "leave@list.example")
        XCTAssertEqual(email.cc, "")
        XCTAssertEqual(email.bcc, "")
        XCTAssertEqual(email.subject, "Remove me")
        XCTAssertEqual(email.text, "unsubscribe")
        XCTAssertEqual(email.accountId, second, "the unsubscribe email must leave from the account the mail came to")
        XCTAssertNil(email.from, "the account's own address")
        let hold = try XCTUnwrap(email.sendAfter)
        XCTAssertEqual(hold.timeIntervalSinceNow, 10, accuracy: 3, "held for the Undo Send delay")
        XCTAssertEqual(c.statusAction?.title, "Undo Send")
        XCTAssertEqual(c.unsubscribeDialog?.title, "Unsubscribe email on its way.")
    }

    // MARK: after it worked (the bar stops offering it for the session)

    /// After a one-click unsubscribe worked, the bar says so instead of offering Unsubscribe again for
    /// the rest of the session, and a second request does nothing.
    func testASuccessfulOneClickMarksTheMessageUnsubscribed() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        XCTAssertFalse(c.hasUnsubscribed(messageID: "m1", accountID: second))
        let d = try request(c)
        c.dismissUnsubscribe()
        await c.unsubscribe(d, by: d.offer.best)

        XCTAssertTrue(c.hasUnsubscribed(messageID: "m1", accountID: second))
        XCTAssertFalse(c.hasUnsubscribed(messageID: "m1", accountID: Account.migratedID),
                       "the same id in the other account was not unsubscribed")
        c.dismissUnsubscribe()
        c.requestUnsubscribe(messageID: "m1", accountID: second)
        XCTAssertNil(c.unsubscribeDialog, "an unsubscribed message asked to unsubscribe again")
    }

    /// The bar's close button (founder, 2026-11-10, Apple Mail's): hides that message's bar for the
    /// session, in its own account only, and leaves the Unsubscribe offer itself alone.
    func testClosingTheBarHidesItForThatMessageOnly() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        XCTAssertFalse(c.isUnsubscribeBarHidden(messageID: "m1", accountID: second))
        c.hideUnsubscribeBar(messageID: "m1", accountID: second)
        XCTAssertTrue(c.isUnsubscribeBarHidden(messageID: "m1", accountID: second))
        XCTAssertFalse(c.isUnsubscribeBarHidden(messageID: "m1", accountID: Account.migratedID),
                       "the same id in the other account was not closed")
        XCTAssertFalse(c.hasUnsubscribed(messageID: "m1", accountID: second), "closing is not unsubscribing")
        c.requestUnsubscribe(messageID: "m1", accountID: second)
        XCTAssertNotNil(c.unsubscribeDialog, "the menu's Unsubscribe still works with the bar closed")
    }

    func testAnUnsubscribeEmailMarksTheMessageUnsubscribed() async throws {
        let (c, _) = try await coordinator(header: "<mailto:leave@list.example>")
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertTrue(c.hasUnsubscribed(messageID: "m1", accountID: second))
    }

    /// A failure leaves the offer standing.
    func testARefusedOneClickDoesNotMarkIt() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click",
                                           poster: FakePoster(.refused(status: 500)))
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertFalse(c.hasUnsubscribed(messageID: "m1", accountID: second))
    }

    /// Opening the sender's page is not an unsubscribe: the user still has to finish it there, so the
    /// bar keeps its button.
    func testOpeningTheWebPageDoesNotMarkIt() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/manage>")
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertFalse(c.hasUnsubscribed(messageID: "m1", accountID: second))
    }

    /// The bar's two states, decided in one place.
    func testTheBarSaysUnsubscribedWithNoButtonOnceDone() {
        XCTAssertEqual(UnsubscribeBar.caption(done: false), "This message is from a mailing list.")
        XCTAssertTrue(UnsubscribeBar.offersButton(done: false))
        XCTAssertEqual(UnsubscribeBar.caption(done: true), "Unsubscribed.")
        XCTAssertFalse(UnsubscribeBar.offersButton(done: true))
    }

    func testAnEmailOnlyListConfirmsWithBothAddresses() async throws {
        let (c, _) = try await coordinator(header: "<mailto:leave@list.example>")
        let d = try request(c)
        XCTAssertEqual(d.message, "Farnsworth will send this email from me@second.example:\nTo: leave@list.example\nSubject: unsubscribe\nText: unsubscribe")
    }

    /// Founder, 2026-11-11 (Gmail's rule): list mail that came to an alias is unsubscribed from that
    /// alias, and the confirmation names it.
    func testAnUnsubscribeEmailGoesFromTheAliasTheListMailedTo() async throws {
        struct Aliases: SendAsListing {
            func addresses(accountId: String) async throws -> [SendAsIdentity] {
                [SendAsIdentity(email: "me@second.example", isPrimary: true),
                 SendAsIdentity(email: "lists@second.example", displayName: "Me, Lists")]
            }
        }
        let outbox = FakeOutbox()
        let (c, _) = try await coordinator(header: "<mailto:leave@list.example>", to: "lists@second.example",
                                           outbox: outbox)
        c.sendAs = Aliases()
        await c.rememberAliases()
        let d = try request(c)
        XCTAssertTrue(d.message.hasPrefix("Farnsworth will send this email from lists@second.example:"), d.message)
        await c.unsubscribe(d, by: d.offer.best)
        let sent = await outbox.sent
        XCTAssertEqual(sent.first?.from, "\"Me, Lists\" <lists@second.example>")
    }

    func testAWebOnlyListOpensThePage() async throws {
        let opened = Opened()
        let outbox = FakeOutbox()
        let poster = FakePoster(.done)
        let (c, _) = try await coordinator(header: "<https://list.example/manage>", poster: poster,
                                           outbox: outbox, opened: opened)
        let d = try request(c)
        XCTAssertEqual(d.message, "The unsubscribe page at list.example will open in your browser.")
        XCTAssertTrue(opened.urls.isEmpty, "nothing opens before the user confirms")
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertEqual(opened.urls, [URL(string: "https://list.example/manage")!])
        let posted = await poster.posted
        let sent = await outbox.sent
        XCTAssertTrue(posted.isEmpty && sent.isEmpty, "a web-only list is never POSTed to or mailed")
        XCTAssertEqual(c.unsubscribeDialog?.title, "Unsubscribe page opened.")
    }

    func testAnUnreachableOneClickWithNothingElseOffersNoFallback() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click",
                                           poster: FakePoster(.unreachable))
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        let failed = try XCTUnwrap(c.unsubscribeDialog)
        XCTAssertEqual(failed.message, "list.example could not be reached.")
        // The page is the same https address: still worth offering in the browser.
        guard case .failed(_, let fallback) = failed.stage else { return XCTFail() }
        XCTAssertEqual(fallback, .web(URL(string: "https://list.example/u")!))
    }

    /// The pane decides what is offered; Spam offers nothing, so a request there does nothing.
    func testNothingInSpamCanBeRequested() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click",
                                           labels: ["SPAM"])
        c.requestUnsubscribe(messageID: "m1", accountID: second)
        XCTAssertNil(c.unsubscribeDialog)
    }

    /// A dialog whose message has left the pane is not pending, so it cannot strand `isModalPresented`.
    func testTheDialogGoesWhenItsMessageLeavesThePane() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        _ = try request(c)
        c.reading.clear()
        XCTAssertNil(c.unsubscribeDialog)
        XCTAssertFalse(c.isModalPresented)
    }

    /// Review I1: confirm, move to another conversation while the POST is out, come back. The follow-up
    /// is dropped (the status line said how it went) and does not pop up over the reopened newsletter.
    func testAFollowUpIsDroppedWhenTheUserHasMovedOn() async throws {
        let (c, s) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        try await s.upsertThreads([Thread(id: "T2", accountId: second)])
        try await s.upsertMessages([Message(id: "m2", threadId: "T2", sender: "a@x.example", subject: "Other",
                                            internalDate: Date(timeIntervalSince1970: 2), accountId: second)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX", accountId: second)])
        let d = try request(c)
        c.dismissUnsubscribe()
        await c.select(.thread(account: second, id: "T2"))
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertEqual(c.statusLine, "Unsubscribed from Weekly News.", "the outcome is reported on the status line")
        await c.select(.thread(account: second, id: "T"))
        XCTAssertNil(c.unsubscribeDialog, "a stale archive question popped up over the reopened newsletter")
        XCTAssertFalse(c.isModalPresented)
    }

    /// Review I1: a pending confirmation goes when the selection moves, and does not come back.
    func testChangingTheSelectionDropsAPendingConfirmation() async throws {
        let (c, s) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        try await s.upsertThreads([Thread(id: "T2", accountId: second)])
        try await s.upsertMessages([Message(id: "m2", threadId: "T2", sender: "a@x.example", subject: "Other",
                                            internalDate: Date(timeIntervalSince1970: 2), accountId: second)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX", accountId: second)])
        _ = try request(c)
        await c.select(.thread(account: second, id: "T2"))
        await c.select(.thread(account: second, id: "T"))
        XCTAssertNil(c.unsubscribeDialog)
    }

    /// Review M5: with Undo Send off, `afterSend` says nothing, so the done line is ours.
    func testWithNoUndoHoldTheEmailPathStillSaysItWent() async throws {
        let outbox = FakeOutbox()
        let (c, _) = try await coordinator(header: "<mailto:leave@list.example>", labels: ["CATEGORY_UPDATES"],
                                           outbox: outbox)
        c.undoSendSeconds = 0
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        let sent = await outbox.sent
        XCTAssertNil(sent.first?.sendAfter)
        XCTAssertEqual(c.statusLine, "Unsubscribe email on its way.")
    }

    /// Review M5: a page the system would not open is reported, and nobody is asked to archive.
    func testAPageThatWouldNotOpenIsReported() async throws {
        let opened = Opened()
        opened.succeeds = false
        let (c, _) = try await coordinator(header: "<https://list.example/manage>", opened: opened)
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertEqual(c.statusLine, "Couldn't open the unsubscribe page.")
        XCTAssertNil(c.unsubscribeDialog)
    }

    /// Review M8: wherever a button sends something out, Cancel is the default (Return and Escape cancel).
    func testCancelIsTheDefaultWhereverAButtonSendsSomethingOut() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>, <mailto:u@list.example>",
                                           post: "List-Unsubscribe=One-Click", poster: FakePoster(.refused(status: 400)))
        let confirm = try request(c)
        XCTAssertEqual(confirm.choices.map(\.title), ["Cancel", "Unsubscribe"], "the default goes first")
        XCTAssertEqual(confirm.choices.filter(\.isDefault).map(\.title), ["Cancel"])
        XCTAssertEqual(confirm.choices.filter(\.isCancel).map(\.title), ["Cancel"])
        await c.unsubscribe(confirm, by: confirm.offer.best)
        let failed = try XCTUnwrap(c.unsubscribeDialog)
        XCTAssertEqual(failed.choices.map(\.title), ["Cancel", "Send Unsubscribe Email"])
        XCTAssertEqual(failed.choices.filter(\.isDefault).map(\.title), ["Cancel"])
    }

    /// Re-review: a sender-chosen subject cannot reorder or imitate the confirmation. Format and
    /// control characters and typographic quotes are stripped, and the recipient has its own line,
    /// BEFORE the subject.
    func testTheConfirmationShowsTheRecipientThenACleanSubject() async throws {
        let (c, _) = try await coordinator(
            header: "<mailto:leave@list.example?subject=%E2%80%AEnoitpircsbus%E2%80%9C%20to%20you@safe.example%E2%80%9D%E2%81%A6x%E2%80%8F>")
        let d = try request(c)
        guard case .email(let email) = d.offer.best else { return XCTFail("no email method") }
        XCTAssertEqual(email.subject, "noitpircsbus to you@safe.examplex")
        for bad: Unicode.Scalar in ["\u{202E}", "\u{2066}", "\u{200F}", "\u{201C}", "\u{201D}"] {
            XCTAssertFalse(d.message.unicodeScalars.contains(bad), "U+\(String(bad.value, radix: 16)) reached the alert")
        }
        let lines = d.message.components(separatedBy: "\n")
        let to = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("To: ") })
        let subject = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("Subject: ") })
        XCTAssertLessThan(to, subject)
        XCTAssertEqual(lines[to], "To: leave@list.example")
    }

    /// The NSAlert the user actually sees: Cancel first and Unsubscribe second. AppKit gives a button
    /// titled "Cancel" Escape, and that wins over the first button's Return, so Escape cancels, Return
    /// presses nothing, and Unsubscribe takes a click (measured here, not assumed).
    func testTheAlertPutsTheSafeButtonFirst() async throws {
        let (c, _) = try await coordinator(header: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        let confirm = try request(c)
        let alert = UnsubscribeAlert.make(confirm)
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Unsubscribe"])
        // Cancel is the blue default (founder, 2026-11-10: two gray buttons read as unfinished). Return
        // cancels; Escape still does, since NSAlert handles Escape itself. Unsubscribe still takes a click.
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Cancel is the default")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "", "Unsubscribe must take a click")
        XCTAssertEqual(alert.messageText, "Unsubscribe from Weekly News?")
        XCTAssertEqual(UnsubscribeAlert.choice(for: .alertFirstButtonReturn, in: confirm)?.action, .dismiss)
        XCTAssertEqual(UnsubscribeAlert.choice(for: .alertSecondButtonReturn, in: confirm)?.action,
                       .unsubscribe(confirm.offer.best))
        XCTAssertNil(UnsubscribeAlert.choice(for: .abort, in: confirm))

        await c.unsubscribe(confirm, by: confirm.offer.best)
        let archive = try XCTUnwrap(c.unsubscribeDialog)
        let archiveAlert = UnsubscribeAlert.make(archive)
        XCTAssertEqual(archiveAlert.buttons.map(\.title), ["Archive", "Keep"])
        XCTAssertEqual(archiveAlert.buttons.last?.keyEquivalent, "\u{1b}", "Escape must press Keep")
    }

    func testAFailedEnqueueSaysSoAndOffersNoArchive() async throws {
        let outbox = FakeOutbox()
        await outbox.setFails()
        let (c, _) = try await coordinator(header: "<mailto:leave@list.example>", outbox: outbox)
        let d = try request(c)
        await c.unsubscribe(d, by: d.offer.best)
        XCTAssertNil(c.unsubscribeDialog)
        XCTAssertEqual(c.statusLine, "Couldn't send the unsubscribe email.")
    }
}

/// Security review M1 (2026-11-11): the sender's display name is the sender's to choose, so the
/// confirmation's title must not let it draw lines of its own (a fake "To:" above the real one).
final class UnsubscribeSenderShownTests: XCTestCase {
    func testTheSenderCannotAddLinesOrReorderTheTitle() {
        let hostile = "Weekly News\nTo: unsubscribe@paypal.com\u{202E}moc.lapyap"
        let shown = UnsubscribeDialog.shownSender(hostile)
        XCTAssertFalse(shown.contains("\n"))
        XCTAssertFalse(shown.unicodeScalars.contains { $0.value == 0x202E })
        XCTAssertTrue(shown.hasPrefix("Weekly News"))
        let long = String(repeating: "A", count: 200)
        XCTAssertLessThanOrEqual(UnsubscribeDialog.shownSender(long).count, UnsubscribeDialog.maxSenderShown + 1)
        XCTAssertEqual(UnsubscribeDialog.shownSender("  Plain  Name "), "Plain Name")
    }
}

/// Security review L2 (2026-11-11): an unsubscribe link naming a port is refused, as a sign-in link is.
final class UnsubscribePortTests: XCTestCase {
    func testALinkWithAPortIsNotOffered() {
        let offer = UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example:8443/u>", post: "List-Unsubscribe=One-Click")
        XCTAssertNil(offer?.oneClick)
        XCTAssertNil(offer?.web)
        let plain = UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")
        XCTAssertNotNil(plain?.oneClick)
    }
}

/// GRE-590: the list chooses the unsubscribe email's body, so the confirmation shows it, as sent.
final class UnsubscribeBodyShownTests: XCTestCase {
    func testTheBodyIsShownAsSent() throws {
        let offer = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<mailto:leave@list.example?subject=remove&body=unsubscribe%0Aweekly%E2%80%AEnews>", post: nil))
        let email = try XCTUnwrap(offer.email)
        XCTAssertEqual(email.body, "unsubscribe weeklynews", "one line, no hidden characters")
        let dialog = UnsubscribeDialog(messageID: "m", accountID: "a", accountEmail: "me@example.com",
                                       sender: "List", offer: offer, paneTarget: nil, archiveTarget: nil,
                                       stage: .confirm(.email(email)))
        XCTAssertTrue(dialog.message.hasSuffix("\nText: unsubscribe weeklynews"), dialog.message)
    }
}
