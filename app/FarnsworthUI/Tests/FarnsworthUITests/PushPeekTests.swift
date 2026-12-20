import XCTest
@testable import FarnsworthUI

/// GRE-284 step 2: one push becomes one banner, nothing, or the "New mail" placeholder.
final class PushPeekTests: XCTestCase {
    private let ref = PushAccountRef(accountID: "a1", legacyAccountID: "legacy", pushKey: "k1", inboxOnly: true)

    private static let clock = Date(timeIntervalSince1970: 1_000_000)

    /// Records what the stub API was asked.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _fetched: [String] = []
        private var _since: [String] = []
        var fetched: [String] { lock.withLock { _fetched } }
        var since: [String] { lock.withLock { _since } }
        func fetch(_ id: String) { lock.withLock { _fetched.append(id) } }
        func ask(_ c: String) { lock.withLock { _since.append(c) } }
    }

    private func msg(_ id: String, labels: [String] = ["INBOX", "UNREAD"], from: String? = "Ana Lima <ana@example.com>",
                     subject: String? = "Hello", date: Int64? = nil) -> PeekMessage {
        PeekMessage(id: id, labelIds: labels, from: from, subject: subject, internalDate: date)
    }

    private func make(cursor: String? = "100",
                      added: [String] = [], newHistoryId: String? = nil,
                      historyError: (any Error)? = nil,
                      messages: [String: PeekMessage] = [:],
                      failing: Set<String> = [],
                      inboxOnly: Bool = true,
                      hiddenFromInbox: [String]? = nil,
                      now: Date = PushPeekTests.clock,
                      currentPaused: (@Sendable () async -> Set<String>?)? = nil,
                      watch: PushWatch? = nil,
                      rewatch: (@Sendable ([String]) async throws -> Int64)? = nil) -> (PushPeek, PushState, Calls) {
        let state = PushState(store: InMemoryPushStore())
        let r = PushAccountRef(accountID: "a1", legacyAccountID: "legacy", pushKey: "k1", inboxOnly: inboxOnly,
                               hiddenFromInbox: hiddenFromInbox)
        state.setRef(r)
        if let cursor { state.setCursor(cursor, accountID: "a1") }
        if let watch { state.setWatch(watch, accountID: "a1") }
        let calls = Calls()
        let peek = PushPeek(state: state, now: { now }, currentPaused: currentPaused ?? { nil }) { _ in
            PeekAPI(
                addedSince: { c in
                    calls.ask(c)
                    if let historyError { throw historyError }
                    return (added, newHistoryId)
                },
                message: { id in
                    calls.fetch(id)
                    if failing.contains(id) { throw PeekFetchError.other }
                    guard let m = messages[id] else { throw PeekFetchError.other }
                    return m
                },
                rewatch: rewatch)
        }
        return (peek, state, calls)
    }

    // MARK: renewing the watch while the app is closed (founder, 2026-12-17)

    private static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
    private static let day: TimeInterval = 24 * 60 * 60

    /// Records the labels each renewal asked for.
    private final class Renewals: @unchecked Sendable {
        private let lock = NSLock()
        private var _labels: [[String]] = []
        var labels: [[String]] { lock.withLock { _labels } }
        func add(_ l: [String]) { lock.withLock { _labels.append(l) } }
    }

    func testAPushRenewsAWatchWithUnderTwoDaysLeft() async {
        let renewals = Renewals()
        let renewed = Self.ms(Self.clock.addingTimeInterval(7 * Self.day))
        let (peek, state, _) = make(added: ["m1"], newHistoryId: "150", messages: ["m1": msg("m1")],
                                    watch: PushWatch(expiresAt: Self.ms(Self.clock.addingTimeInterval(Self.day)),
                                                     labelIds: ["INBOX"]),
                                    rewatch: { labels in renewals.add(labels); return renewed })
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertEqual(renewals.labels, [["INBOX"]], "the watch was not renewed with the labels it was armed with")
        XCTAssertEqual(state.watch(accountID: "a1"), PushWatch(expiresAt: renewed, labelIds: ["INBOX"]))
    }

    func testAWatchWithMoreThanTwoDaysLeftIsLeftAlone() async {
        let renewals = Renewals()
        let (peek, _, _) = make(added: [], newHistoryId: "150",
                                watch: PushWatch(expiresAt: Self.ms(Self.clock.addingTimeInterval(3 * Self.day)),
                                                 labelIds: ["INBOX"]),
                                rewatch: { labels in renewals.add(labels); return 0 })
        _ = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertTrue(renewals.labels.isEmpty, "a watch with days to run was renewed on every push")
    }

    func testAFailedRenewalStillBannersAndKeepsTheOldRecord() async {
        let old = PushWatch(expiresAt: Self.ms(Self.clock.addingTimeInterval(Self.day)), labelIds: [])
        let (peek, state, _) = make(added: ["m1"], newHistoryId: "150", messages: ["m1": msg("m1")], watch: old,
                                    rewatch: { _ in throw PeekFetchError.other })
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertEqual(state.watch(accountID: "a1"), old, "the next push must try the renewal again")
    }

    func testNoRecordedWatchIsNeverRenewed() async {
        let renewals = Renewals()
        let (peek, _, _) = make(added: [], newHistoryId: "150",
                                rewatch: { labels in renewals.add(labels); return 0 })
        _ = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertTrue(renewals.labels.isEmpty, "renewed a watch whose labels are unknown")
    }

    func testUnknownKeyIsEmpty() async {
        let (peek, _, calls) = make()
        let r = await peek.peek(pushKey: "nope", historyId: "200")
        XCTAssertEqual(r, .empty)
        XCTAssertTrue(calls.since.isEmpty)
    }

    func testLockedKeychainShowsPlaceholder() async {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref)
        state.setCursor("100", accountID: "a1")
        let calls = Calls()
        let peek = PushPeek(state: state) { _ in
            PeekAPI(addedSince: { c in calls.ask(c); return ([], nil) }, message: { _ in throw PeekFetchError.other })
        }
        store.failsReads = true
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "locked"))
        XCTAssertTrue(calls.since.isEmpty)
        store.failsReads = false
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    func testNoCursorShowsPlaceholderAndSeeds() async {
        let (peek, state, calls) = make(cursor: nil)
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .placeholder(reason: "nocursor"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "200")
        XCTAssertTrue(calls.since.isEmpty)
    }

    func testExpiredHistoryResetsCursor() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.historyExpired)
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "expired"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "900")
    }

    func testNetworkErrorKeepsCursor() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.other)
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "fetch"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    /// Every push is its own notification (relay, 2026-12-19), so while Gmail cannot be reached each
    /// change would put up another "New mail". One goes up, then nothing until Gmail answers again.
    func testAFailedReadShowsNewMailOnceUntilGmailAnswers() async {
        let (failing, state, _) = make(cursor: "100", historyError: PeekFetchError.other)
        let first = await failing.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(first, .placeholder(reason: "fetch"))
        let second = await failing.peek(pushKey: "k1", historyId: "901")
        XCTAssertEqual(second, .suppressed(reason: "fetch"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")

        let working = PushPeek(state: state, api: { _ in
            PeekAPI(addedSince: { _ in ([], "950") }, message: { _ in throw PeekFetchError.other })
        })
        let answered = await working.peek(pushKey: "k1", historyId: "950")
        XCTAssertEqual(answered, .empty)
        let later = await failing.peek(pushKey: "k1", historyId: "960")
        XCTAssertEqual(later, .placeholder(reason: "fetch"))
    }

    /// Prepared but not shown (`commit` not called): the next push still shows it.
    func testAnUnshownFailedReadIsNotRemembered() async {
        let (peek, _, _) = make(cursor: "100", historyError: PeekFetchError.other)
        _ = await peek.prepare(pushKey: "k1", historyId: "900")
        let r = await peek.peek(pushKey: "k1", historyId: "901")
        XCTAssertEqual(r, .placeholder(reason: "fetch"))
    }

    func testSignInExpiredIsPlaceholder() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.signInExpired)
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "signin"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    /// Review 5-notifications-relay #3: once the sign-in is gone every Gmail change (a read, an
    /// archive) still pushes for days. "New mail" goes up for the first, then nothing until the app
    /// registers this account again, which takes a working sign-in and writes the ref anew.
    func testAnExpiredSignInShowsNewMailOnceUntilTheAppRegistersAgain() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.signInExpired)
        let first = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(first, .placeholder(reason: "signin"))
        let second = await peek.peek(pushKey: "k1", historyId: "901")
        XCTAssertEqual(second, .suppressed(reason: "signin"))
        // The app registered again (a new sign-in): the next failure says so again.
        state.setRef(PushAccountRef(accountID: "a1", legacyAccountID: "legacy", pushKey: "k1", inboxOnly: true))
        let third = await peek.peek(pushKey: "k1", historyId: "902")
        XCTAssertEqual(third, .placeholder(reason: "signin"))
    }

    /// Prepared but not shown (`commit` not called): the next push still shows it.
    func testAnUnshownSignInPlaceholderIsNotRemembered() async {
        let (peek, _, _) = make(cursor: "100", historyError: PeekFetchError.signInExpired)
        _ = await peek.prepare(pushKey: "k1", historyId: "900")
        let r = await peek.peek(pushKey: "k1", historyId: "901")
        XCTAssertEqual(r, .placeholder(reason: "signin"))
    }

    func testReadOrArchiveIsEmpty() async {
        let (peek, state, _) = make(added: ["m1", "m2"], newHistoryId: "300",
                                    messages: ["m1": msg("m1", labels: ["INBOX"]),
                                               "m2": msg("m2", labels: ["UNREAD", "CATEGORY_UPDATES"])])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .empty)
        XCTAssertEqual(state.cursor(accountID: "a1"), "300")
    }

    func testNoAddedMessagesIsEmptyAndAdvancesWithPushHistoryId() async {
        let (peek, state, _) = make(added: [], newHistoryId: nil)
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .empty)
        XCTAssertEqual(state.cursor(accountID: "a1"), "200")
    }

    func testSentMessageIsEmpty() async {
        // An all-mail account (inboxOnly false): SENT without INBOX is the user's own mail.
        let (sent, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", labels: ["UNREAD", "SENT"])], inboxOnly: false)
        let r0 = await sent.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r0, .empty)
        for bad in ["DRAFT", "SPAM", "TRASH"] {
            let (peek, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", labels: ["INBOX", "UNREAD", bad])])
            let r = await peek.peek(pushKey: "k1", historyId: "200")
            XCTAssertEqual(r, .empty, bad)
        }
    }

    func testSentToYourselfInInboxQualifies() async {
        let (peek, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", labels: ["UNREAD", "SENT", "INBOX"])])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
    }

    func testOnlyQualifyingMessagesCountInOthers() async {
        let (peek, _, _) = make(added: ["m1", "m2"], messages: [
            "m1": msg("m1", date: 2), "m2": msg("m2", labels: ["INBOX"], date: 1)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
    }

    func testInboxOnlySkipsNonInbox() async {
        let m = ["m1": msg("m1", labels: ["UNREAD", "Label_1"])]
        let (only, _, _) = make(added: ["m1"], messages: m, inboxOnly: true)
        let r1 = await only.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r1, .empty)
        let (all, _, _) = make(added: ["m1"], messages: m, inboxOnly: false)
        let r2 = await all.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r2, .show(title: "Ana Lima", body: "Hello"))
    }

    /// Review 5-notifications-relay #2: with Categorized Inbox on, the running app announces only what
    /// the Inbox lists, so a Promotions message is not "Inbox" mail. Closed, the extension now agrees.
    func testInboxOnlySkipsATabTheAccountSplitsOut() async {
        let m = ["m1": msg("m1", labels: ["INBOX", "UNREAD", "CATEGORY_PROMOTIONS"])]
        let (split, _, _) = make(added: ["m1"], messages: m, inboxOnly: true,
                                 hiddenFromInbox: ["CATEGORY_PROMOTIONS", "CATEGORY_SOCIAL"])
        let r1 = await split.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r1, .empty)
        // All Mail announces the tabs too, as the app does.
        let (all, _, _) = make(added: ["m1"], messages: m, inboxOnly: false,
                               hiddenFromInbox: ["CATEGORY_PROMOTIONS"])
        let r2 = await all.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r2, .show(title: "Ana Lima", body: "Hello"))
        // A tab the account keeps in its Inbox still announces; so does an older ref with no list.
        let (kept, _, _) = make(added: ["m1"], messages: m, inboxOnly: true, hiddenFromInbox: ["CATEGORY_SOCIAL"])
        let r3 = await kept.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r3, .show(title: "Ana Lima", body: "Hello"))
    }

    /// A ref written before the list existed still decodes, as one with nothing split out.
    func testARefWithoutTheListStillDecodes() throws {
        let old = #"{"accountID":"a1","legacyAccountID":"legacy","pushKey":"k1","inboxOnly":true}"#
        let ref = try JSONDecoder().decode(PushAccountRef.self, from: Data(old.utf8))
        XCTAssertNil(ref.hiddenFromInbox)
    }

    func testOneMessageShowsSenderAndSubject() async {
        let (peek, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", subject: "=?UTF-8?B?Q2Fmw6k=?=")])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Café"))
    }

    func testEncodedSenderIsDecodedOnce() async {
        let (peek, _, _) = make(added: ["m1"],
                                messages: ["m1": msg("m1", from: "=?UTF-8?B?Q2Fmw6k=?= <c@example.com>")])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Café", body: "Hello"))
    }

    func testMissingFromAndSubjectUseTheAppsWording() async {
        let (peek, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", from: nil, subject: nil)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Unknown sender", body: "(no subject)"))
        let (peek2, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", from: "", subject: "  ")])
        let r2 = await peek2.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r2, .show(title: "Unknown sender", body: "(no subject)"))
    }

    func testThreeMessagesSayOthers() async {
        let (peek, _, _) = make(added: ["m1", "m2", "m3"], messages: [
            "m1": msg("m1", subject: "old", date: 1),
            "m2": msg("m2", subject: "newest", date: 3),
            "m3": msg("m3", subject: "mid", date: 2)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima and 2 others", body: "newest"))
    }

    /// Review 2026-12-18, 5 #2: what a click on the banner opens.
    func testABannerCarriesItsMessageOrForSeveralOnlyItsAccount() async {
        let (one, _, _) = make(added: ["m1"], messages: ["m1": msg("m1")])
        let single = await one.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(single.userInfo, ["messageID": "m1", "accountID": "a1"])
        let (two, _, _) = make(added: ["m1", "m2"], messages: ["m1": msg("m1"), "m2": msg("m2")])
        let several = await two.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(several.userInfo, ["accountID": "a1"])
    }

    func testTwoMessagesSayOneOther() async {
        let (peek, _, _) = make(added: ["m1", "m2"], messages: [
            "m1": msg("m1", subject: "a", date: 5), "m2": msg("m2", subject: "b", date: 4)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima and 1 other", body: "a"))
    }

    func testTitleNamesTheNewestSender() async {
        let (peek, _, _) = make(added: ["m1", "m2"], messages: [
            "m1": msg("m1", from: "Bo <bo@example.com>", date: 9),
            "m2": msg("m2", from: "Cy <cy@example.com>", date: 1)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Bo and 1 other", body: "Hello"))
    }

    func testNilDateIsOldestAndTiesFollowHistoryOrder() async {
        let (peek, _, _) = make(added: ["m1", "m2", "m3"], messages: [
            "m1": msg("m1", subject: "nodate", date: nil),
            "m2": msg("m2", subject: "tieEarly", date: 7),
            "m3": msg("m3", subject: "tieLate", date: 7)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima and 2 others", body: "tieLate"))
    }

    func testAtMostTenHeaderFetches() async {
        let ids = (1...15).map { "m\($0)" }
        var messages: [String: PeekMessage] = [:]
        for (i, id) in ids.enumerated() { messages[id] = msg(id, date: Int64(i)) }
        let (peek, _, calls) = make(added: ids + ["m15", "m3"], messages: messages)
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(Set(calls.fetched), Set(ids.suffix(10)))
        XCTAssertEqual(calls.fetched.count, 10)
        XCTAssertEqual(r, .show(title: "Ana Lima and 9 others", body: "Hello"))
    }

    func testOneFailedFetchIsSkipped() async {
        let (peek, state, _) = make(added: ["m1", "m2"], newHistoryId: "300",
                                    messages: ["m2": msg("m2", subject: "kept")], failing: ["m1"])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "kept"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "300")
    }

    func testAllFetchesFailingIsPlaceholderAndKeepsCursor() async {
        let (peek, state, _) = make(cursor: "100", added: ["m1", "m2"], failing: ["m1", "m2"])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .placeholder(reason: "fetch"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    func testCursorAdvancesAfterShow() async {
        let (peek, state, calls) = make(cursor: "100", added: ["m1"], newHistoryId: "250",
                                        messages: ["m1": msg("m1")])
        _ = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(calls.since, ["100"])
        XCTAssertEqual(state.cursor(accountID: "a1"), "250")
    }

    /// A newer message that does not qualify (read already) is neither named nor counted.
    func testANewerNonQualifyingMessageIsNotNamed() async {
        let (peek, _, _) = make(added: ["m1", "m2"], messages: [
            "m1": msg("m1", date: 1),
            "m2": msg("m2", labels: ["INBOX"], from: "Bob Ray <bob@example.com>", subject: "Read", date: 2)])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
    }

    /// An error that is not one of the peek's own (anything the adapter did not map) is a fetch
    /// failure: the placeholder, and the cursor stays.
    func testAnUnmappedHistoryErrorIsAFetchPlaceholder() async {
        struct Odd: Error {}
        let (peek, state, _) = make(cursor: "100", historyError: Odd())
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .placeholder(reason: "fetch"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    /// The extension's path: the cursor moves only when the prepared result is delivered. A peek
    /// that finishes after the timeout already showed "New mail" must leave the cursor, so the next
    /// push names that mail.
    func testPreparedPeekMovesTheCursorOnlyOnCommit() async {
        let (peek, state, _) = make(cursor: "100", added: ["m1"], newHistoryId: "250",
                                    messages: ["m1": msg("m1")])
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(prepared.result, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100", "moved before delivery")
        prepared.commit()
        XCTAssertEqual(state.cursor(accountID: "a1"), "250")
    }

    func testPreparedEmptyAlsoWaitsForCommit() async {
        let (peek, state, _) = make(cursor: "100", added: [], newHistoryId: "250")
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(prepared.result, .empty)
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
        prepared.commit()
        XCTAssertEqual(state.cursor(accountID: "a1"), "250")
    }

    func testBannerTextHasNoEmDash() async {
        let (peek, _, _) = make(added: ["m1"], messages: ["m1": msg("m1", from: nil, subject: nil)])
        guard case let .show(title, body) = await peek.peek(pushKey: "k1", historyId: "200") else {
            return XCTFail("expected a banner")
        }
        XCTAssertFalse((title + body).contains("\u{2014}"))
    }

    // MARK: step 3 rules

    func testAppRunningIsSuppressed() async {
        let (peek, state, calls) = make(added: ["m1"], messages: ["m1": msg("m1")])
        state.setAppRunning(at: Self.clock.addingTimeInterval(-10))
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "app"))
        XCTAssertTrue(calls.since.isEmpty)
        XCTAssertTrue(calls.fetched.isEmpty)
    }

    func testAppRunningLeavesTheCursor() async {
        let (peek, state, _) = make(added: ["m1"], newHistoryId: "300", messages: ["m1": msg("m1")])
        state.setAppRunning(at: Self.clock)
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        prepared.commit()
        XCTAssertEqual(prepared.result, .suppressed(reason: "app"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    func testStaleHeartbeatShows() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")])
        state.setAppRunning(at: Self.clock.addingTimeInterval(-PushState.appRunningWindow - 1))
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
    }

    func testAppRunningWinsOverALockedToken() async {
        let state = PushState(store: InMemoryPushStore())
        state.setRef(ref)
        state.setCursor("100", accountID: "a1")
        state.setAppRunning(at: Self.clock)
        let calls = Calls()
        let peek = PushPeek(state: state, now: { Self.clock }) { _ in
            PeekAPI(addedSince: { c in calls.ask(c); throw PeekFetchError.locked }, message: { _ in throw PeekFetchError.locked })
        }
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "app"))
        XCTAssertTrue(calls.since.isEmpty)
    }

    func testAppRunningWinsOverAnUnreadableRefList() async {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref)
        state.setAppRunning(at: Self.clock)
        store.failsListings = true  // the lookup lists the group and would be .unreadable
        let peek = PushPeek(state: state, now: { Self.clock }) { _ in
            PeekAPI(addedSince: { _ in ([], nil) }, message: { _ in throw PeekFetchError.other })
        }
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "app"))
    }

    func testAppRunningSuppressesAnUnknownKey() async {
        let (peek, state, _) = make()
        state.setAppRunning(at: Self.clock)
        let r = await peek.peek(pushKey: "nope", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "app"))
    }

    func testLockedTokenIsALockedPlaceholder() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.locked)
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "locked"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    // MARK: ruling R6: a stale but present heartbeat with a locked Mac

    /// A locked Mac whose app is alive but napping (its beat is past the 180 s window, not cleared):
    /// the app catches up after unlock, so the extension says nothing and leaves the cursor.
    func testStaleHeartbeatWithALockedTokenIsSuppressed() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.locked)
        state.setAppRunning(at: Self.clock.addingTimeInterval(-PushState.appRunningWindow - 600))
        let prepared = await peek.prepare(pushKey: "k1", historyId: "900")
        prepared.commit()
        XCTAssertEqual(prepared.result, .suppressed(reason: "app"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    /// The same with the ref listing itself refused (the other lock signal).
    func testStaleHeartbeatWithAnUnreadableRefListIsSuppressed() async {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref)
        state.setCursor("100", accountID: "a1")
        state.setAppRunning(at: Self.clock.addingTimeInterval(-PushState.appRunningWindow - 600))
        store.delete("push_keyindex")  // an install without the index: only the listing can find the ref
        store.failsListings = true
        let peek = PushPeek(state: state, now: { Self.clock }) { _ in
            PeekAPI(addedSince: { _ in ([], nil) }, message: { _ in throw PeekFetchError.other })
        }
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .suppressed(reason: "app"))
        store.failsListings = false
        XCTAssertEqual(state.cursor(accountID: "a1"), "100")
    }

    /// Unlocked, a stale beat is a crashed or hung app: show as before.
    func testStaleHeartbeatUnlockedStillShows() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")])
        state.setAppRunning(at: Self.clock.addingTimeInterval(-PushState.appRunningWindow - 600))
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
    }

    /// A cleared heartbeat (quit, window closed) never counts: locked is the placeholder.
    func testAbsentHeartbeatWithALockedTokenIsThePlaceholder() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.locked)
        state.setAppRunning(at: Self.clock.addingTimeInterval(-PushState.appRunningWindow - 600))
        state.clearAppRunning()
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "locked"))
    }

    /// Past 12 h the beat is not trusted: locked is the placeholder.
    func testHeartbeatOlderThanTwelveHoursWithALockedTokenIsThePlaceholder() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.locked)
        state.setAppRunning(at: Self.clock.addingTimeInterval(-PushState.appAliveWindow - 1))
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "locked"))
    }

    /// A beat dated more than 60 s ahead (the clock moved back) is not the app running.
    func testFutureDatedHeartbeatIsNotTheAppRunning() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")])
        state.setAppRunning(at: Self.clock.addingTimeInterval(3600))
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
    }

    /// Nor, locked, is it alive.
    func testFutureDatedHeartbeatWithALockedTokenIsThePlaceholder() async {
        let (peek, state, _) = make(cursor: "100", historyError: PeekFetchError.locked)
        state.setAppRunning(at: Self.clock.addingTimeInterval(3600))
        let r = await peek.peek(pushKey: "k1", historyId: "900")
        XCTAssertEqual(r, .placeholder(reason: "locked"))
    }

    func testPausedAccountIsSuppressedAndMovesTheCursor() async {
        let (peek, state, calls) = make(added: ["m1"], messages: ["m1": msg("m1")])
        state.setPaused(["a1"])
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(prepared.result, .suppressed(reason: "focus"))
        // Moved at once, without commit().
        XCTAssertEqual(state.cursor(accountID: "a1"), "200")
        XCTAssertTrue(calls.since.isEmpty)
    }

    func testPausedAccountOnALockedMacIsFocusNotLocked() async {
        // The live defect: locked, app quit, listing fails whole. The index finds the ref by get.
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref)
        state.setCursor("100", accountID: "a1")
        state.setPaused(["a1"])
        store.failsListings = true
        let peek = PushPeek(state: state, now: { Self.clock }) { _ in
            PeekAPI(addedSince: { _ in throw PeekFetchError.locked }, message: { _ in throw PeekFetchError.locked })
        }
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "focus"))
    }

    func testAnotherAccountPausedStillShows() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")])
        state.setPaused(["a2"])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertEqual(state.cursor(accountID: "a1"), "200")
    }

    func testBanneredIdsAreNotShownAgain() async {
        let (peek, state, _) = make(added: ["m1", "m2"], messages: [
            "m1": msg("m1", from: "Bo <bo@example.com>", subject: "Old", date: 2),
            "m2": msg("m2", from: "Cy <cy@example.com>", subject: "New", date: 1)])
        state.addBannered(["m1"], accountID: "a1")
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Cy", body: "New"))
    }

    func testAllBanneredIsEmptyAndAdvances() async {
        let (peek, state, _) = make(added: ["m1"], newHistoryId: "300", messages: ["m1": msg("m1")])
        state.addBannered(["m1"], accountID: "a1")
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .empty)
        XCTAssertEqual(state.cursor(accountID: "a1"), "300")
    }

    func testCommitRecordsShownIds() async {
        let (peek, state, _) = make(added: ["m1", "m2", "m3"], messages: [
            "m1": msg("m1"), "m2": msg("m2"), "m3": msg("m3", labels: ["INBOX"])])
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        prepared.commit()
        XCTAssertEqual(state.bannered(accountID: "a1").sorted(), ["m1", "m2"])
        XCTAssertEqual(state.cursor(accountID: "a1"), "200")
    }

    func testUncommittedShowRecordsNothing() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")])
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(prepared.result, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertTrue(state.bannered(accountID: "a1").isEmpty)
    }
    // MARK: the Focus filter asked at push time (ruling R8)

    func testCurrentFocusPausesEvenWhenTheSavedSetIsEmpty() async {
        let (peek, state, calls) = make(added: ["m1"], messages: ["m1": msg("m1")], currentPaused: { ["a1"] })
        let prepared = await peek.prepare(pushKey: "k1", historyId: "200")
        XCTAssertEqual(prepared.result, .suppressed(reason: "focus"))
        XCTAssertTrue(calls.since.isEmpty)
        XCTAssertEqual(state.paused(), ["a1"], "the answer is written back")
    }

    func testCurrentFocusEndedUnpausesASavedPause() async {
        // The Focus ended while the app was quit: the saved set still names a1.
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")], currentPaused: { [] })
        state.setPaused(["a1"])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertEqual(state.paused(), [], "the answer is written back")
    }

    func testCurrentFocusNamingAnotherAccountShows() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")], currentPaused: { ["a2"] })
        state.setPaused(["a1"])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .show(title: "Ana Lima", body: "Hello"))
        XCTAssertEqual(state.paused(), ["a2"])
    }

    func testNoCurrentAnswerFallsBackToTheSavedSet() async {
        let (peek, state, calls) = make(added: ["m1"], messages: ["m1": msg("m1")], currentPaused: { nil })
        state.setPaused(["a1"])
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "focus"))
        XCTAssertTrue(calls.since.isEmpty)
        XCTAssertEqual(state.paused(), ["a1"], "no answer leaves the saved set alone")
    }

    func testFocusIsNotAskedWhileTheAppRuns() async {
        let asked = Calls()
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")],
                                    currentPaused: { asked.ask("focus"); return [] })
        state.setAppRunning(at: Self.clock)
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "app"))
        XCTAssertTrue(asked.since.isEmpty)
    }

    func testFocusIsNotAskedForAnUnknownKey() async {
        let asked = Calls()
        let (peek, _, _) = make(currentPaused: { asked.ask("focus"); return [] })
        let r = await peek.peek(pushKey: "nope", historyId: "200")
        XCTAssertEqual(r, .empty)
        XCTAssertTrue(asked.since.isEmpty)
    }

    /// Never answers within any test's patience, and ignores cancellation (as `.current` may).
    private static let hang: @Sendable () async -> Set<String>? = {
        let end = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
        return ["a1"]
    }

    func testBoundedAnswerIsNilOnTimeout() async {
        let started = ContinuousClock.now
        let answer = await PushPeek.bounded(within: .milliseconds(100), Self.hang)
        XCTAssertNil(answer)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testBoundedAnswerPassesAQuickAnswer() async {
        let answer = await PushPeek.bounded(within: .seconds(1)) { ["a1"] }
        XCTAssertEqual(answer, ["a1"])
        let none = await PushPeek.bounded(within: .seconds(1)) { nil }
        XCTAssertNil(none)
    }

    func testATimedOutAnswerFallsBackToTheSavedSet() async {
        let (peek, state, _) = make(added: ["m1"], messages: ["m1": msg("m1")],
                                    currentPaused: { await PushPeek.bounded(within: .milliseconds(100), Self.hang) })
        state.setPaused(["a1"])
        let started = ContinuousClock.now
        let r = await peek.peek(pushKey: "k1", historyId: "200")
        XCTAssertEqual(r, .suppressed(reason: "focus"))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertEqual(state.paused(), ["a1"])
    }
}
