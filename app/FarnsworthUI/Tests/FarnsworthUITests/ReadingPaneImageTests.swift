import XCTest
@testable import FarnsworthUI
import MailStore
// Only to open the SAME database a second time, read-only, which is the one way to get a real `MailStore`
// that throws on a write while every read still works. No source file in this package imports GRDB.
import GRDB

/// Holds one recorded policy for a `beforeCommit` closure. Swift 6 strict concurrency does not let a
/// closure mutate a captured local `var`, so the recorded value lives on a class, as `CommitGate` does.
@MainActor
final class PolicyRecorder {
    var policy: ImagePolicy?
}

/// GRE-188 §6.1 and §7.1: the reading pane inlines embedded images and decides each message's image policy.
@MainActor
final class ReadingPaneImageTests: XCTestCase {
    private let remoteHTML = "<p>News</p><img src=\"https://t.example/art.png\">"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "SPAM", name: "SPAM", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        return s
    }

    private func add(_ s: MailStore, id: String, from sender: String, html: String, date: TimeInterval = 1,
                     spam: Bool = false, authenticated: Bool? = nil) async throws {
        try await s.upsertMessages([Message(id: id, threadId: "T", sender: sender, subject: "S",
                                            internalDate: Date(timeIntervalSince1970: date),
                                            senderAuthenticated: authenticated)])
        try await s.setBody(MessageBody(messageId: id, html: html), messageID: id)
        if spam { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "SPAM")]) }
    }

    /// Writes one image's bytes to a temporary file that is removed when the test ends.
    private func imageFile(_ data: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadingPaneImageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("image")
        try data.write(to: file)
        return file
    }

    private func policy(_ model: ReadingPaneModel, _ id: String) -> ImagePolicy? {
        model.messages.first { $0.id == id }?.imagePolicy
    }

    // MARK: the setting

    func testTheLoadRemoteImagesKeyAndValuesArePinned() {
        // The key and the raw values ARE the contract with every user's stored choice.
        XCTAssertEqual(RemoteImageSetting.storageKey, "loadRemoteImages")
        XCTAssertEqual(RemoteImageSetting.ask.rawValue, "ask")
        XCTAssertEqual(RemoteImageSetting.always.rawValue, "always")
        XCTAssertEqual(RemoteImageSetting.defaultValue, .ask, "remote images are blocked unless the user says otherwise")
    }

    // MARK: policy resolution (§7.1)

    private func resolve(sender: String = "a@x.com", spam: Bool = false, own: Bool = false,
                         setting: RemoteImageSetting = .ask,
                         trusted: Set<String> = [], loaded: Set<String> = [],
                         authenticated: Bool? = nil) -> ImagePolicy {
        ReadingPaneModel.imagePolicy(messageID: "m1", senderAddress: sender, senderAuthenticated: authenticated,
                                     isInSpam: spam, isOwn: own,
                                     setting: setting, trusted: trusted, loadedThisSession: loaded)
    }

    /// GRE-542: the user's own mail (Gmail labelled it SENT or DRAFT) loads its images, as their own
    /// signature preview does. Spam still wins.
    func testTheUsersOwnMailLoadsRemoteImagesButNotInSpam() {
        XCTAssertEqual(resolve(own: true), .remoteAllowed)
        XCTAssertEqual(resolve(spam: true, own: true), .embeddedOnly)
    }

    func testAskWithNothingElseKeepsRemoteImagesBlocked() {
        XCTAssertEqual(resolve(), .embeddedOnly)
    }

    func testAlwaysLoadsRemoteImages() {
        XCTAssertEqual(resolve(setting: .always), .remoteAllowed)
    }

    func testATrustedSenderLoadsRemoteImagesWhateverTheCaseOfTheAddress() {
        XCTAssertEqual(resolve(sender: "Alice@Example.com", trusted: ["alice@example.com"]), .remoteAllowed)
        XCTAssertEqual(resolve(sender: "bob@example.com", trusted: ["alice@example.com"]), .embeddedOnly)
        XCTAssertEqual(resolve(sender: "", trusted: [""]), .embeddedOnly, "a message with no address is never trusted")
    }

    /// Security review L2: trust is keyed on the From address, which anyone can write, so it applies only
    /// when Gmail confirmed the sender's domain. Never checked (nil: mail synced before this was kept)
    /// keeps the old answer. The Always setting and a click on this message are not about the sender.
    func testTrustAppliesOnlyWhenGmailConfirmedTheSender() {
        XCTAssertEqual(resolve(trusted: ["a@x.com"], authenticated: false), .embeddedOnly)
        XCTAssertEqual(resolve(trusted: ["a@x.com"], authenticated: true), .remoteAllowed)
        XCTAssertEqual(resolve(trusted: ["a@x.com"], authenticated: nil), .remoteAllowed)
        XCTAssertEqual(resolve(setting: .always, authenticated: false), .remoteAllowed)
        XCTAssertEqual(resolve(loaded: ["m1"], authenticated: false), .remoteAllowed)
    }

    func testALoadThisSessionLoadsRemoteImages() {
        XCTAssertEqual(resolve(loaded: ["m1"]), .remoteAllowed)
        XCTAssertEqual(resolve(loaded: ["m2"]), .embeddedOnly)
    }

    /// §7.1: Spam overrides Always and trust, but not the user's own click on that message.
    func testSpamIgnoresAlwaysAndTrustButNotALoadThisSession() {
        XCTAssertEqual(resolve(spam: true, setting: .always, trusted: ["a@x.com"]), .embeddedOnly)
        XCTAssertEqual(resolve(spam: true, loaded: ["m1"]), .remoteAllowed)
    }

    // MARK: the model

    /// GRE-542: the user's reply arriving in the OPEN conversation by a refresh (a sync after sending)
    /// loads too. A refresh builds the message and applies no trust pass afterwards, so this is the case
    /// that proves the policy is decided where the message is built, not only re-applied after a load.
    func testTheUsersOwnReplyArrivingByRefreshLoadsItsImages() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system")])
        try await add(s, id: "theirs", from: "a@x.com", html: remoteHTML, date: 1)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        try await add(s, id: "mine", from: "Me <me@self.com>", html: remoteHTML, date: 2)
        try await s.upsertMessageLabels([MessageLabel(messageId: "mine", labelId: "SENT")])
        await model.refreshMessages()
        XCTAssertEqual(policy(model, "mine"), .remoteAllowed)
        XCTAssertEqual(policy(model, "theirs"), .embeddedOnly)
    }

    /// GRE-542 across accounts: the SAME message id in two accounts, labelled SENT only in the second.
    /// The first account's copy is not the user's own, so it stays blocked.
    func testAnotherAccountsSentLabelMakesNothingHereOwn() async throws {
        let s = try await store()
        let b = "second"
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system", accountId: b)])
        try await s.upsertThreads([Thread(id: "T", accountId: b)])
        try await add(s, id: "m", from: "x@x.com", html: remoteHTML)
        try await s.upsertMessages([Message(id: "m", threadId: "T", sender: "b@example.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1), accountId: b)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m", labelId: "SENT", accountId: b)])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread(account: Account.migratedID, id: "T"), accounts: [Account.migratedID, b])
        XCTAssertEqual(policy(model, "m"), .embeddedOnly)
    }

    /// Founder decision 2026-11-02 (GRE-542 follow-up): a sent or draft FORWARD carries the whole
    /// forwarded email, tracking pixels included, so it is not the user's own mail for images. Known by
    /// its "Fwd:"/"Fw:" subject; replies keep loading. Through the refresh path too, which has no trust
    /// re-pass, so a forward decided wrongly where it is built would show here.
    func testASentOrDraftForwardIsNotOwnMailForImages() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system"),
                                  Label(id: "DRAFT", name: "DRAFT", type: "system")])
        try await add(s, id: "reply", from: "Me <me@self.com>", html: remoteHTML, date: 1)
        let model = ReadingPaneModel(store: s)
        try await s.upsertMessageLabels([MessageLabel(messageId: "reply", labelId: "SENT")])
        await model.load(.thread("T"), accounts: [Account.migratedID])
        for (id, subject, label, date) in [("fwd", "Fwd: Newsletter", "SENT", 2.0), ("fw", "FW: Deck", "DRAFT", 3.0)] {
            try await s.upsertMessages([Message(id: id, threadId: "T", sender: "Me <me@self.com>", subject: subject,
                                                internalDate: Date(timeIntervalSince1970: date))])
            try await s.setBody(MessageBody(messageId: id, html: remoteHTML), messageID: id)
            try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: label)])
        }
        await model.refreshMessages()
        XCTAssertEqual(policy(model, "reply"), .remoteAllowed, "a reply is still the user's own")
        XCTAssertEqual(policy(model, "fwd"), .embeddedOnly, "a sent forward carries someone else's email")
        XCTAssertEqual(policy(model, "fw"), .embeddedOnly, "and so does a draft one")
        // A fresh load (which does run the trust re-pass) agrees.
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(policy(model, "fwd"), .embeddedOnly)
    }

    func testAForwardIsKnownByItsSubject() {
        for s in ["Fwd: x", "fwd:x", "FW: x", "  Fw: x"] { XCTAssertTrue(ReadingPaneModel.looksForwarded(subject: s), s) }
        for s in ["Re: Fwd: x", "Forward planning", "x", ""] { XCTAssertFalse(ReadingPaneModel.looksForwarded(subject: s), s) }
    }

    /// GRE-542, the spoof case and the real one, side by side: a message whose From is the user's own
    /// address but which Gmail did NOT label SENT (anyone can forge a From) stays blocked; the user's
    /// actual sent message and their draft load. Keyed on the label, never on the address.
    func testOwnMailIsKnownByItsSentOrDraftLabelNeverByTheFromAddress() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system"),
                                  Label(id: "DRAFT", name: "DRAFT", type: "system")])
        try await add(s, id: "forged", from: "Me <me@self.com>", html: remoteHTML, date: 1)
        try await add(s, id: "sent", from: "Me <me@self.com>", html: remoteHTML, date: 2)
        try await add(s, id: "draft", from: "Me <me@self.com>", html: remoteHTML, date: 3)
        try await s.upsertMessageLabels([MessageLabel(messageId: "sent", labelId: "SENT"),
                                         MessageLabel(messageId: "draft", labelId: "DRAFT")])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(policy(model, "forged"), .embeddedOnly, "a From address proves nothing")
        XCTAssertEqual(policy(model, "sent"), .remoteAllowed)
        XCTAssertEqual(policy(model, "draft"), .remoteAllowed)
    }

    /// §6.1: fails if the load renders the raw `cid:` rather than the saved bytes, or inlines only one of
    /// the body's two forms.
    func testLoadInlinesSavedImagesIntoBothFormsOfTheBody() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com",
                      html: "<img src=\"cid:logo\"><p>hi</p><div class=\"gmail_quote\">old <img src=\"cid:logo\"></div>")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadingPaneImageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("logo")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: file)
        try await s.upsertInlineImage(InlineImage(messageId: "m1", contentId: "logo", mimeType: "image/png",
                                                  filePath: file.path))
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        guard case .html(let full) = model.messages.first?.body else {
            return XCTFail("expected an html body")
        }
        XCTAssertFalse(full.contains("cid:logo"))
        XCTAssertTrue(full.hasPrefix("<img src=\"data:image/png;base64,iVBORw==#\(InlineImageHTML.fragment(contentID: "logo", mark: InlineImageHTML.mark(accountId: Account.migratedID, messageId: "m1")))\">"))
        XCTAssertEqual(model.messages.first?.hasRemoteImages, false)
    }

    /// §7.1 through the store: trust saved in any case matches, Spam overrides it, and remote references
    /// are marked. Fails if the pane stops reading trust, Spam or the scan.
    func testLoadResolvesEachMessagesPolicyFromTrustAndSpam() async throws {
        let s = try await store()
        try await s.trustSender(address: "Alice@X.com")
        try await add(s, id: "m1", from: "Alice <alice@x.com>", html: remoteHTML, date: 1)
        try await add(s, id: "m2", from: "alice@x.com", html: remoteHTML, date: 2, spam: true)
        try await add(s, id: "m3", from: "bob@x.com", html: remoteHTML, date: 3)
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
        XCTAssertEqual(policy(model, "m2"), .embeddedOnly, "Spam ignores trust")
        XCTAssertEqual(model.messages.first { $0.id == "m2" }?.isInSpam, true)
        XCTAssertEqual(policy(model, "m3"), .embeddedOnly)
        XCTAssertTrue(model.messages.allSatisfy(\.hasRemoteImages))
    }

    /// Controller ruling A: every other test here would pass with the BUILD-time trust read deleted,
    /// because `load`'s trailing `applyTrustedSenders()` upgrades the messages afterwards. This records
    /// the policy at the `.threadState` hold point, which `load` reaches after committing its messages
    /// and before that upgrade runs. Fails if `makeMessage` stops resolving trust.
    func testTheMessagesTheLoadCommitsAlreadyCarryTheTrustedSendersPolicy() async throws {
        let s = try await store()
        try await s.trustSender(address: "a@x.com")
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML)
        let model = ReadingPaneModel(store: s)
        let recorder = PolicyRecorder()
        model.beforeCommit = { [weak model] point in
            if point == .threadState { recorder.policy = model?.messages.first?.imagePolicy }
        }

        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(recorder.policy, .remoteAllowed)
    }

    /// §6.3: the scan reads the whole message. A remote image only in the quoted history still raises the
    /// bar, because opening the quote renders under the same policy and a trimmed scan would leave those
    /// images with no way to load them. Fails if the scan is narrowed to the trimmed body on screen.
    func testARemoteImageOnlyInTheQuotedHistoryStillRaisesTheBar() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com",
                      html: "<p>hi</p><div class=\"gmail_quote\">old <img src=\"https://t.example/art.png\"></div>")
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(model.messages.first?.hasRemoteImages, true)
    }

    /// §5.2 through §6.1: a cached image file that a cleaner or storage pressure removed leaves that
    /// reference exactly as written, so it renders blank, with nothing thrown and the message intact.
    func testAMissingCachedImageFileLeavesTheReferenceUntouched() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: "<img src=\"cid:gone\"><p>hi</p>")
        try await s.upsertInlineImage(InlineImage(messageId: "m1", contentId: "gone", mimeType: "image/png",
                                                  filePath: "/nonexistent/dir/gone.png"))
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(model.messages.count, 1, "the message still builds")
        guard case .html(let full) = model.messages.first?.body else { return XCTFail("expected html") }
        XCTAssertEqual(full, "<img src=\"cid:gone\"><p>hi</p>")
    }

    /// With threading off the pane holds one message, whose own labels decide Spam (GRE-448 §8.3).
    func testASingleMessageLoadReadsItsOwnSpamLabelAndTheAlwaysSetting() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML, date: 1, spam: true)
        try await add(s, id: "m2", from: "a@x.com", html: remoteHTML, date: 2)
        let model = ReadingPaneModel(store: s)
        model.remoteImageSetting = .always

        await model.load(.message("m1"), accounts: [Account.migratedID])
        XCTAssertEqual(policy(model, "m1"), .embeddedOnly)

        await model.load(.message("m2"), accounts: [Account.migratedID])
        XCTAssertEqual(policy(model, "m2"), .remoteAllowed)
    }

    func testLoadImagesLoadsThatMessageOnly() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML, date: 1)
        try await add(s, id: "m2", from: "a@x.com", html: remoteHTML, date: 2)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        model.loadImages(messageID: "m1")

        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
        XCTAssertEqual(policy(model, "m2"), .embeddedOnly)
        let trusted = try await s.trustedSenders()
        XCTAssertEqual(trusted, [], "Load images trusts nobody")
    }

    /// Founder, 2026-11-28: the bar offers only "Load images"; "Always load from" appears after that click,
    /// for that message, and goes once the sender is trusted or the offer is closed. Fails if the offer is
    /// made up front, made for another message, or outlives the trust.
    func testAlwaysIsOfferedOnlyAfterLoadImagesAndGoesOnceTrusted() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML, date: 1)
        try await add(s, id: "m2", from: "a@x.com", html: remoteHTML, date: 2)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertFalse(model.offersAlwaysLoad(messageID: "m1"), "not before Load images")

        model.loadImages(messageID: "m1")
        XCTAssertTrue(model.offersAlwaysLoad(messageID: "m1"))
        XCTAssertFalse(model.offersAlwaysLoad(messageID: "m2"), "only the message clicked")

        await model.alwaysLoadImages(from: "a@x.com")
        XCTAssertFalse(model.offersAlwaysLoad(messageID: "m1"), "the sender is trusted now")
    }

    /// Security review L2, through the store: a trusted address on a message Gmail could not verify keeps
    /// its images hidden, carries the verdict for the bar, and Load images there offers no Always (trusting
    /// from a forged message is the thing being prevented). Always from a verified message still loads
    /// only the verified ones.
    func testATrustedAddressOnAnUnverifiedMessageStaysBlockedAndOffersNoAlways() async throws {
        let s = try await store()
        try await s.trustSender(address: "a@x.com")
        try await add(s, id: "forged", from: "a@x.com", html: remoteHTML, date: 1, authenticated: false)
        try await add(s, id: "real", from: "a@x.com", html: remoteHTML, date: 2, authenticated: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(policy(model, "forged"), .embeddedOnly)
        XCTAssertEqual(policy(model, "real"), .remoteAllowed)
        XCTAssertEqual(model.messages.first { $0.id == "forged" }?.senderAuthenticated, false)

        model.loadImages(messageID: "forged")
        XCTAssertEqual(policy(model, "forged"), .remoteAllowed, "the user's own click still loads")
        XCTAssertFalse(model.offersAlwaysLoad(messageID: "forged"))
    }

    func testAlwaysFromAVerifiedMessageLeavesAnUnverifiedOneBlocked() async throws {
        let s = try await store()
        try await add(s, id: "forged", from: "a@x.com", html: remoteHTML, date: 1, authenticated: false)
        try await add(s, id: "real", from: "a@x.com", html: remoteHTML, date: 2, authenticated: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.loadImages(messageID: "real")
        XCTAssertTrue(model.offersAlwaysLoad(messageID: "real"))

        await model.alwaysLoadImages(from: "a@x.com")

        XCTAssertEqual(policy(model, "real"), .remoteAllowed)
        XCTAssertEqual(policy(model, "forged"), .embeddedOnly)
    }

    func testClosingTheAlwaysOfferHidesIt() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML, date: 1)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.loadImages(messageID: "m1")

        model.closeAlwaysLoadOffer(messageID: "m1")

        XCTAssertFalse(model.offersAlwaysLoad(messageID: "m1"))
        XCTAssertEqual(policy(model, "m1"), .remoteAllowed, "closing the offer keeps the images loaded")
    }

    /// Spam ignores trust (§7.1), so loading there offers nothing to make permanent.
    func testLoadImagesInSpamOffersNoAlways() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML, date: 1, spam: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        model.loadImages(messageID: "m1")

        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
        XCTAssertFalse(model.offersAlwaysLoad(messageID: "m1"))
    }

    /// §7.2: Always trusts the exact address and re-renders every open message from it, except in Spam.
    func testAlwaysLoadTrustsTheAddressAndLoadsEveryOpenMessageFromItOutsideSpam() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML, date: 1)
        try await add(s, id: "m2", from: "A <a@x.com>", html: remoteHTML, date: 2, spam: true)
        try await add(s, id: "m3", from: "b@x.com", html: remoteHTML, date: 3)
        try await add(s, id: "m4", from: "a@x.com", html: remoteHTML, date: 4)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        await model.alwaysLoadImages(from: "a@x.com")

        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
        XCTAssertEqual(policy(model, "m2"), .embeddedOnly)
        XCTAssertEqual(policy(model, "m3"), .embeddedOnly)
        XCTAssertEqual(policy(model, "m4"), .remoteAllowed)
        let trusted = try await s.trustedSenders()
        XCTAssertEqual(trusted, ["a@x.com"])
    }

    /// §7.2 when the write fails: the click does the weaker half of what was asked rather than nothing.
    /// Fails if the `catch` goes back to a bare `return`.
    func testAnAlwaysLoadThatCannotBeSavedStillLoadsTheOpenMessagesForThisSession() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadingPaneImageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mail.sqlite")
        let writable = try MailStore(DatabaseQueue(path: url.path))
        try await writable.upsertLabels([Label(id: "SPAM", name: "SPAM", type: "system")])
        try await writable.upsertThreads([Thread(id: "T")])
        try await add(writable, id: "m1", from: "a@x.com", html: remoteHTML, date: 1)
        try await add(writable, id: "m2", from: "A <a@x.com>", html: remoteHTML, date: 2, spam: true)
        try await add(writable, id: "m3", from: "b@x.com", html: remoteHTML, date: 3)
        var readOnly = Configuration()
        readOnly.readonly = true
        let store = try MailStore(DatabaseQueue(path: url.path, configuration: readOnly))
        let model = ReadingPaneModel(store: store)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        await model.alwaysLoadImages(from: "a@x.com")

        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
        XCTAssertEqual(policy(model, "m2"), .embeddedOnly, "Spam stays blocked on this path too")
        XCTAssertEqual(policy(model, "m3"), .embeddedOnly)
        let trusted = try await store.trustedSenders()
        XCTAssertEqual(trusted, [], "nothing was saved, so the next load asks again")
    }

    /// §7.4: removing a sender does not re-block the pane already open, and the next load asks again.
    /// Fails if a refresh downgrades the open messages, or if the next load keeps the old answer.
    func testUntrustingDoesNotReblockTheOpenPaneButTheNextLoadAsks() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML)
        try await s.trustSender(address: "a@x.com")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)

        try await s.untrustSender(address: "a@x.com")
        await model.reloadThreadState()
        XCTAssertEqual(policy(model, "m1"), .remoteAllowed, "the open pane keeps what it loaded")

        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(policy(model, "m1"), .embeddedOnly)
    }

    // MARK: the order of the quote split and the cid rewrite (final review F1)

    /// The same claim through the pane, on a body carrying an embedded image in BOTH halves: the exact
    /// strings the reorder must not change. `testLoadInlinesSavedImagesIntoBothFormsOfTheBody` asserts a
    /// prefix of `full`; this pins all of it.
    func testABodyWithAQuoteAndAnImageInBothHalvesRendersTheSameTwoForms() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com",
                      html: "<p>hi <img src=\"cid:logo\"></p><div class=\"gmail_quote\">old <img src=\"cid:logo\"></div>")
        try await s.upsertInlineImage(InlineImage(messageId: "m1", contentId: "logo", mimeType: "image/png",
                                                  filePath: try imageFile(Data([0x89, 0x50, 0x4E, 0x47])).path))
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        guard case .html(let full) = model.messages.first?.body else {
            return XCTFail("expected an html body")
        }
        let uri = "data:image/png;base64,iVBORw==#" + InlineImageHTML.fragment(contentID: "logo", mark: InlineImageHTML.mark(accountId: Account.migratedID, messageId: "m1"))
        XCTAssertEqual(full, "<p>hi <img src=\"\(uri)\"></p><div class=\"gmail_quote\">old <img src=\"\(uri)\"></div>")
    }

    /// Fails with `applyImagesLoadedThisSession()` removed from `load`'s commit: the held load built its
    /// messages before the click, so it would put m1 back behind the bar.
    ///
    /// The value is read at the `.threadState` hold point, which is inside the commit, not after `load`
    /// returns. `applyTrustedSenders()` runs last and asks `imagePolicy`, which also honours the session
    /// set, so the state after the load cannot see this line at all. What the line adds is that the click
    /// applies IN the commit, with no await in between, so the pane never draws the bar again afterwards.
    func testALoadImagesClickWhileALoadIsHeldAppliesWhenItCommits() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML)
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        let recorder = PolicyRecorder()
        model.beforeCommit = { [weak model] point in
            switch point {
            case .load: await gate.holdIfArmed()
            case .threadState: recorder.policy = model?.messages.first?.imagePolicy
            case .trustedSenders: break
            }
        }

        let loading = Task { await model.load(.thread("T"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        model.loadImages(messageID: "m1")
        gate.release()
        await loading.value

        XCTAssertEqual(recorder.policy, .remoteAllowed, "the click applies in the commit, not a read later")
        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
    }

    /// The trailing trust apply suspends in a store read, so a newer load can commit inside it. Fails with
    /// the `loadGeneration` check in `applyTrustedSenders` removed: the older load's trusted set would then
    /// light up the newer load's messages for a sender the user removed in between.
    func testATrustApplyHeldPastANewerLoadDoesNotApplyItsStaleTrustedSet() async throws {
        let s = try await store()
        try await s.trustSender(address: "a@x.com")
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML)
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .trustedSenders { await gate.holdIfArmed() } }

        let held = Task { await model.load(.thread("T"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)                 // that load has read trusted = [a@x.com] and is holding
        try await s.untrustSender(address: "a@x.com")
        await model.load(.thread("T"), accounts: [Account.migratedID])            // a newer load commits, and its own read finds nobody
        XCTAssertEqual(policy(model, "m1"), .embeddedOnly, "the newer load is the one on screen")
        gate.release()
        await held.value

        XCTAssertEqual(policy(model, "m1"), .embeddedOnly)
    }

    /// Fails with the trailing `applyTrustedSenders()` removed from `load`: the trust was written after the
    /// held load read the list, and the click itself found no m1 on screen to upgrade.
    func testAnAlwaysLoadWhileALoadIsHeldAppliesWhenItCommits() async throws {
        let s = try await store()
        try await add(s, id: "m1", from: "a@x.com", html: remoteHTML)
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }

        let loading = Task { await model.load(.thread("T"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        await model.alwaysLoadImages(from: "a@x.com")
        gate.release()
        await loading.value

        XCTAssertEqual(policy(model, "m1"), .remoteAllowed)
    }
}
