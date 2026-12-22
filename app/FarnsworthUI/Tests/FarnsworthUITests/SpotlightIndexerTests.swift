import XCTest
import GRDB
import MailStore
@testable import FarnsworthUI

/// A Spotlight index that lives in memory, so no test writes to the real one (GRE-578).
actor FakeSpotlightIndex: SpotlightIndexing {
    private(set) var items: [String: SpotlightItem] = [:]
    private(set) var deleteAllCount = 0
    private(set) var deletedDomains: [String] = []
    private(set) var indexCalls = 0
    var failing = false
    /// Run inside the next `index` call before it stores anything, so a test can act while that write is
    /// in flight (another actor's call is suspended there, as Spotlight's real write is).
    private var hold: (@Sendable () async -> Void)?

    struct Refused: Error {}

    func setFailing(_ on: Bool) { failing = on }
    func holdNextWrite(_ body: @escaping @Sendable () async -> Void) { hold = body }

    func index(_ items: [SpotlightItem]) async throws {
        if failing { throw Refused() }
        if let body = hold { hold = nil; await body() }
        indexCalls += 1
        for item in items { self.items[item.identifier] = item }
    }

    func delete(identifiers: [String]) async throws {
        if failing { throw Refused() }
        for id in identifiers { items[id] = nil }
    }

    func deleteAccount(_ accountId: String) async throws {
        if failing { throw Refused() }
        let domain = SpotlightIdentity.domain(for: accountId)
        deletedDomains.append(domain)
        items = items.filter { $0.value.domain != domain && !$0.value.domain.hasPrefix(domain + ".") }
    }

    func deleteAll() async throws {
        if failing { throw Refused() }
        deleteAllCount += 1
        items = [:]
    }

    var refs: Set<MessageRef> { Set(items.keys.compactMap(SpotlightIdentity.ref(fromIdentifier:))) }
}

final class SpotlightIndexerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "spotlight-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func ref(_ account: String, _ id: String) -> MessageRef { MessageRef(accountId: account, id: id) }

    /// Two accounts, each with three messages: one in the Inbox, one in Trash, one in Spam; and a draft
    /// in A.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        for (i, acct) in ["a", "b"].enumerated() {
            try await s.upsertAccount(Account(id: acct, email: "\(acct)@x.com", sortIndex: i + 1))
            try await s.upsertLabels(["INBOX", "TRASH", "SPAM", "DRAFT", "UNREAD"].map {
                Label(id: $0, name: $0, type: "system", accountId: acct)
            })
            try await s.upsertThreads([Thread(id: "t", accountId: acct)])
            try await s.upsertMessages(["inbox", "trash", "spam"].enumerated().map { j, id in
                Message(id: id, threadId: "t", sender: "Ada <ada@x.com>", subject: "s \(id)", snippet: "p",
                        internalDate: Date(timeIntervalSince1970: Double(10 * j)), accountId: acct)
            })
            try await s.upsertMessageLabels([MessageLabel(messageId: "inbox", labelId: "INBOX", accountId: acct),
                                             MessageLabel(messageId: "trash", labelId: "TRASH", accountId: acct),
                                             MessageLabel(messageId: "spam", labelId: "SPAM", accountId: acct)])
        }
        try await s.upsertMessages([Message(id: "draft", threadId: "t", internalDate: Date(), accountId: "a")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "draft", labelId: "DRAFT", accountId: "a")])
        return s
    }

    private func indexer(_ store: MailStore, _ index: FakeSpotlightIndex, enabled: Bool = true,
                         batchSize: Int = 500, now: Date = Date(timeIntervalSince1970: 1_000_000)) -> SpotlightIndexer {
        let flag = SpotlightSwitch(enabled)
        flags.append(flag)
        return SpotlightIndexer(store: store, index: index, defaults: SpotlightStateStorage(defaults), isEnabled: { flag.value },
                                batchSize: batchSize, now: { now })
    }

    private var flags: [SpotlightSwitch] = []

    /// Steps until the indexer says it is idle (bounded, so a loop that never settles fails).
    @discardableResult
    private func settle(_ indexer: SpotlightIndexer, file: StaticString = #filePath, line: UInt = #line) async -> Int {
        for n in 1...200 {
            if await indexer.step() == .idle { return n }
        }
        XCTFail("never idle", file: file, line: line)
        return 0
    }

    func testTheBackfillIndexesEveryAccountsMailButSpamTrashAndDrafts() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        await settle(indexer(s, index))
        let got = await index.refs
        XCTAssertEqual(got, [ref("a", "inbox"), ref("b", "inbox")])
    }

    func testTheBackfillPagesAndRemembersWhereItGotTo() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let steps = await settle(indexer(s, index, batchSize: 2))
        XCTAssertGreaterThan(steps, 2, "seven messages at two a page take several steps")
        let state = SpotlightIndexState.load(SpotlightStateStorage(defaults))
        XCTAssertTrue(state.backfillDone)
        XCTAssertTrue(state.mayHoldItems)
        XCTAssertEqual(state.accounts, ["a", "b"])
        // A second indexer (a relaunch) does not walk the store again.
        let again = FakeSpotlightIndex()
        await settle(indexer(s, again))
        let calls = await again.indexCalls
        XCTAssertEqual(calls, 0)
    }

    /// An index written by a build that typed items as email (format 1, opened Apple Mail on a click)
    /// is written again on the next launch, with the new type; a current one is left alone.
    func testItemsWrittenInAnOlderFormatAreWrittenAgain() async throws {
        let s = try await store()
        await settle(indexer(s, FakeSpotlightIndex()))
        var state = SpotlightIndexState.load(SpotlightStateStorage(defaults))
        XCTAssertEqual(state.itemFormat, SpotlightIndexState.currentItemFormat)
        state.itemFormat = nil   // as an older build saved it
        state.save(SpotlightStateStorage(defaults))
        let relaunch = FakeSpotlightIndex()
        await settle(indexer(s, relaunch))
        let rewritten = await relaunch.refs
        XCTAssertEqual(rewritten, [ref("a", "inbox"), ref("b", "inbox")], "every item written again")
        let after = SpotlightIndexState.load(SpotlightStateStorage(defaults))
        XCTAssertEqual(after.itemFormat, SpotlightIndexState.currentItemFormat)
        XCTAssertTrue(after.backfillDone)
        let current = FakeSpotlightIndex()
        await settle(indexer(s, current))
        let calls = await current.indexCalls
        XCTAssertEqual(calls, 0, "a current index is not walked again")
    }

    /// GRE-594: the change log lives only while the app runs. A message trashed just before a quit
    /// (its change never drained) leaves Spotlight on the next launch.
    func testALaunchRemovesWhatTheLastRunQuitBeforeDraining() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        await settle(indexer(s, index))
        try await s.stopTrackingIndexChanges()   // the app quits: nothing records the next change
        _ = try await s.applyLabelChange(messageID: "inbox", accountId: "a", add: ["TRASH"], remove: ["INBOX"])
        let before = await index.refs
        XCTAssertTrue(before.contains(ref("a", "inbox")), "the fixture must leave the item behind")
        await settle(indexer(s, index))          // the next launch
        let after = await index.refs
        XCTAssertEqual(after, [ref("b", "inbox")], "a trashed message kept its Spotlight item")
    }

    func testTrashingRemovesAMessageAndRestoringBringsItBack() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        _ = try await s.applyLabelChange(messageID: "inbox", accountId: "a", add: ["TRASH"], remove: ["INBOX"])
        await settle(x)
        var got = await index.refs
        XCTAssertEqual(got, [ref("b", "inbox")])
        _ = try await s.applyLabelChange(messageID: "inbox", accountId: "a", add: ["INBOX"], remove: ["TRASH"])
        await settle(x)
        got = await index.refs
        XCTAssertEqual(got, [ref("a", "inbox"), ref("b", "inbox")])
    }

    func testMarkingSpamRemovesAndNotSpamRestores() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        _ = try await s.applyLabelChange(messageID: "spam", accountId: "b", add: ["INBOX"], remove: ["SPAM"])
        await settle(x)
        var got = await index.refs
        XCTAssertTrue(got.contains(ref("b", "spam")))
        _ = try await s.applyLabelChange(messageID: "spam", accountId: "b", add: ["SPAM"], remove: ["INBOX"])
        await settle(x)
        got = await index.refs
        XCTAssertFalse(got.contains(ref("b", "spam")))
    }

    func testNewMailIsIndexedAndDeletedMailLeaves() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        try await s.ingestSynced(threads: [Thread(id: "t", accountId: "b")],
                                 messages: [Message(id: "new", threadId: "t", subject: "fresh", internalDate: Date(), accountId: "b")],
                                 labels: [MessageLabel(messageId: "new", labelId: "INBOX", accountId: "b")], accountId: "b")
        await settle(x)
        let item = await index.items[SpotlightIdentity.identifier(for: ref("b", "new"))]
        XCTAssertEqual(item?.title, "fresh")
        try await s.deleteMessages(ids: ["new", "inbox"], accountId: "b")
        await settle(x)
        let got = await index.refs
        XCTAssertEqual(got, [ref("a", "inbox")])
    }

    func testAChangedSubjectIsReindexed() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        var m = try await s.message(id: "inbox", accountId: "a")!
        m.subject = "renamed"
        try await s.upsertMessages([m])
        await settle(x)
        let item = await index.items[SpotlightIdentity.identifier(for: ref("a", "inbox"))]
        XCTAssertEqual(item?.title, "renamed")
    }

    /// Second-account fixture shaped like the defect: removing B must delete B's domain and leave A's
    /// items exactly as they were.
    func testRemovingAnAccountDeletesExactlyItsItems() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        try await s.removeAccount(id: "b")
        await settle(x)
        let got = await index.refs
        XCTAssertEqual(got, [ref("a", "inbox")])
        let domains = await index.deletedDomains
        XCTAssertEqual(domains, [SpotlightIdentity.domain(for: "b")])
        XCTAssertEqual(SpotlightIndexState.load(SpotlightStateStorage(defaults)).accounts, ["a"])
    }

    /// An account removed while the app was not running (no change log then) still loses its items at
    /// the next launch, because the indexed accounts are remembered.
    func testAnAccountRemovedBeforeThisLaunchIsDeletedToo() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        await settle(indexer(s, index))
        try await s.removeAccount(id: "a")   // nobody tracking
        let relaunch = indexer(s, index)
        await settle(relaunch)
        let got = await index.refs
        XCTAssertEqual(got, [ref("b", "inbox")])
    }

    func testTurningTheSwitchOffDeletesEverythingAndStopsTracking() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let flag = SpotlightSwitch(true)
        let x = SpotlightIndexer(store: s, index: index, defaults: SpotlightStateStorage(defaults), isEnabled: { flag.value })
        await settle(x)
        flag.value = false
        await settle(x)
        let count = await index.deleteAllCount
        XCTAssertEqual(count, 1)
        let empty = await index.items.isEmpty
        XCTAssertTrue(empty)
        XCTAssertEqual(SpotlightIndexState.load(SpotlightStateStorage(defaults)), SpotlightIndexState())
        // Off: changes are not recorded, and settling again deletes nothing more.
        try await s.deleteMessages(ids: ["inbox"], accountId: "b")
        let pending = try await s.pendingIndexChanges(limit: 10)
        XCTAssertEqual(pending, [])
        await settle(x)
        let again = await index.deleteAllCount
        XCTAssertEqual(again, 1)
        // On again: the whole store comes back.
        flag.value = true
        await settle(x)
        let got = await index.refs
        XCTAssertEqual(got, [ref("a", "inbox")])
    }

    /// Off at launch with items left from before (the switch was turned off while the app was not
    /// running its loop): they are deleted.
    func testOffAtLaunchWithItemsLeftDeletesThem() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        await settle(indexer(s, index))
        await settle(indexer(s, index, enabled: false))
        let count = await index.deleteAllCount
        XCTAssertEqual(count, 1)
    }

    func testAFailedIndexWriteIsRetriedNotLost() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        await index.setFailing(true)
        _ = try await s.applyLabelChange(messageID: "inbox", accountId: "a", add: ["TRASH"], remove: ["INBOX"])
        let outcome = await x.step()
        XCTAssertEqual(outcome, .failed)
        await index.setFailing(false)
        await settle(x)
        let got = await index.refs
        XCTAssertEqual(got, [ref("b", "inbox")])
    }

    func testPrepareStartsTrackingOnlyWhenOn() async throws {
        let s = try await store()
        await indexer(s, FakeSpotlightIndex(), enabled: false).prepare()
        try await s.deleteMessages(ids: ["inbox"], accountId: "a")
        var pending = try await s.pendingIndexChanges(limit: 10)
        XCTAssertEqual(pending, [])
        await indexer(s, FakeSpotlightIndex()).prepare()
        try await s.deleteMessages(ids: ["inbox"], accountId: "b")
        pending = try await s.pendingIndexChanges(limit: 10)
        XCTAssertEqual(pending.map(\.ref), [ref("b", "inbox")])
    }

    /// Review M3: a read that FAILS is not evidence the message is gone; the item stays.
    func testAFailedReadOnOpeningOpensNothingAndDeletesNothing() async throws {
        let queue = try DatabaseQueue()
        let s = try MailStore(queue)
        try await s.upsertThreads([Thread(id: "t")])
        try await s.upsertMessages([Message(id: "m", threadId: "t", subject: "x", internalDate: Date())])
        let index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        let before = await index.refs
        XCTAssertEqual(before, [ref(Account.migratedID, "m")])
        try await queue.write { db in try db.execute(sql: "DROP TABLE message_label") }   // every summary read now throws
        let opens = await x.resultOpened(ref(Account.migratedID, "m"))
        XCTAssertFalse(opens)
        let after = await index.refs
        XCTAssertEqual(after, before, "a failed read must not delete the item")
    }

    func testOpeningAResultWhoseMessageIsGoneOrTrashedDeletesIt() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let x = indexer(s, index)
        await settle(x)
        let opens = await x.resultOpened(ref("a", "inbox"))
        XCTAssertTrue(opens)
        try await s.removeAccount(id: "b")   // B's item is now stale until the next step
        let stale = await x.resultOpened(ref("b", "inbox"))
        XCTAssertFalse(stale)
        let got = await index.refs
        XCTAssertFalse(got.contains(ref("b", "inbox")))
        let trashed = await x.resultOpened(ref("a", "trash"))
        XCTAssertFalse(trashed)
    }

    // MARK: - Opened mail ranks higher (GRE-784)

    private func lastUsed(_ index: FakeSpotlightIndex, _ account: String, _ id: String) async -> Date? {
        await index.items[SpotlightIdentity.identifier(for: ref(account, id))]?.lastUsed
    }

    /// Spotlight ranks an app's results partly by when each was last used; opening a message says so.
    func testOpeningAMessageTellsSpotlightWhenItWasUsed() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let t = Date(timeIntervalSince1970: 2_000_000)
        let x = indexer(s, index, now: t)
        await settle(x)
        let before = await lastUsed(index, "a", "inbox")
        XCTAssertNil(before, "nothing has been opened yet")
        await x.opened(.message(account: "a", id: "inbox"))
        let after = await lastUsed(index, "a", "inbox")
        XCTAssertEqual(after, t)
        let other = await lastUsed(index, "b", "inbox")
        XCTAssertNil(other, "the same id in another account was not opened")
    }

    /// A conversation is opened as a whole, so each of its messages Spotlight holds is marked; the ones
    /// it leaves out (Trash, Spam, drafts) are never written for it.
    func testOpeningAConversationMarksEachOfItsMessagesSpotlightHolds() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let t = Date(timeIntervalSince1970: 2_000_000)
        let x = indexer(s, index, now: t)
        await settle(x)
        await x.opened(.thread(account: "a", id: "t"))
        let marked = await lastUsed(index, "a", "inbox")
        XCTAssertEqual(marked, t)
        let got = await index.refs
        XCTAssertEqual(got, [ref("a", "inbox"), ref("b", "inbox")], "Trash, Spam and the draft stay out")
        let other = await lastUsed(index, "b", "inbox")
        XCTAssertNil(other)
    }

    /// Opening marks mail read, and that change rewrites the item in full; the use must survive it, as it
    /// must survive a relaunch's rewrite.
    func testTheUseSurvivesTheRewriteThatFollowsOpening() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let t = Date(timeIntervalSince1970: 2_000_000)
        let x = indexer(s, index, now: t)
        await settle(x)
        await x.opened(.message(account: "a", id: "inbox"))
        try await s.upsertMessageLabels([MessageLabel(messageId: "inbox", labelId: "UNREAD", accountId: "a")])
        var m = try await s.message(id: "inbox", accountId: "a")!
        m.subject = "renamed"
        try await s.upsertMessages([m])
        await settle(x)
        let item = await index.items[SpotlightIdentity.identifier(for: ref("a", "inbox"))]
        XCTAssertEqual(item?.title, "renamed", "the rewrite happened")
        XCTAssertEqual(item?.lastUsed, t)
        // A later launch's backfill (a format rewrite) keeps it too.
        var state = SpotlightIndexState.load(SpotlightStateStorage(defaults))
        state.backfillDone = false; state.cursor = nil
        state.save(SpotlightStateStorage(defaults))
        let fresh = FakeSpotlightIndex()
        await settle(indexer(s, fresh))
        let kept = await lastUsed(fresh, "a", "inbox")
        XCTAssertEqual(kept, t)
    }

    /// With "Show mail in Spotlight" off, opening writes nothing and remembers nothing.
    func testOpeningWithTheSwitchOffWritesAndRemembersNothing() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let flag = SpotlightSwitch(false)
        let x = SpotlightIndexer(store: s, index: index, defaults: SpotlightStateStorage(defaults),
                                 isEnabled: { flag.value }, now: { Date(timeIntervalSince1970: 2_000_000) })
        await settle(x)
        await x.opened(.message(account: "a", id: "inbox"))
        let calls = await index.indexCalls
        XCTAssertEqual(calls, 0)
        flag.value = true
        await settle(x)
        let used = await lastUsed(index, "a", "inbox")
        XCTAssertNil(used, "an open while off is not replayed later")
    }

    /// Turning the switch off forgets which mail was opened, with the items it deletes.
    func testTurningTheSwitchOffForgetsWhatWasOpened() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let flag = SpotlightSwitch(true)
        let x = SpotlightIndexer(store: s, index: index, defaults: SpotlightStateStorage(defaults),
                                 isEnabled: { flag.value }, now: { Date(timeIntervalSince1970: 2_000_000) })
        await settle(x)
        await x.opened(.message(account: "a", id: "inbox"))
        flag.value = false
        await settle(x)
        flag.value = true
        await settle(x)
        let used = await lastUsed(index, "a", "inbox")
        XCTAssertNil(used)
    }

    /// The switch going off while an open is being written (the indexer is an actor, and its off path
    /// runs while `opened` waits on Spotlight): the late write must not leave mail in Spotlight, nor the
    /// record of what was opened, with the switch off (security review of 861c2d54).
    func testTurningOffWhileAnOpenIsBeingWrittenLeavesNothingBehind() async throws {
        let s = try await store(), index = FakeSpotlightIndex()
        let flag = SpotlightSwitch(true)
        let x = SpotlightIndexer(store: s, index: index, defaults: SpotlightStateStorage(defaults),
                                 isEnabled: { flag.value }, now: { Date(timeIntervalSince1970: 2_000_000) })
        await settle(x)
        let (entered, enteredGo) = AsyncStream<Void>.makeStream()
        let (release, releaseGo) = AsyncStream<Void>.makeStream()
        await index.holdNextWrite {
            enteredGo.yield()
            for await _ in release { break }
        }
        let opening = Task { await x.opened(.message(account: "a", id: "inbox")) }
        for await _ in entered { break }
        flag.value = false
        await settle(x)   // the off path runs while the open's write is in flight
        releaseGo.yield()
        await opening.value
        let got = await index.refs
        XCTAssertEqual(got, [], "nothing may stay in Spotlight with the switch off")
        let usage = SpotlightUsage.load(SpotlightStateStorage(defaults))
        XCTAssertEqual(usage.count, 0, "nor the record of what was opened")
    }

    /// The record is capped: only the most recently opened messages are kept.
    func testTheUsageRecordKeepsOnlyTheNewest() {
        var usage = SpotlightUsage()
        for n in 0...SpotlightUsage.limit {
            usage.record("id\(n)", at: Date(timeIntervalSince1970: Double(n)))
        }
        XCTAssertEqual(usage.count, SpotlightUsage.limit)
        XCTAssertNil(usage.lastUsed("id0"), "the oldest went")
        XCTAssertEqual(usage.lastUsed("id\(SpotlightUsage.limit)"), Date(timeIntervalSince1970: Double(SpotlightUsage.limit)))
        // Opening again moves a message to the newest, so it is not the next to go.
        usage.record("id1", at: Date(timeIntervalSince1970: 99_999))
        usage.record("new", at: Date(timeIntervalSince1970: 100_000))
        XCTAssertNotNil(usage.lastUsed("id1"))
        XCTAssertNil(usage.lastUsed("id2"))
    }
}

/// A switch the test can flip while the indexer reads it.
final class SpotlightSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
