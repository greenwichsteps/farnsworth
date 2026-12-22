import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

/// Paging the message list (founder-approved 2026-09-28): a mailbox shows its newest
/// `MailListModel.pageSize` rows and loads the next page when a row near the end appears, so opening a
/// Spam or Sent of thousands no longer inserts thousands of rows into the List at once.
@MainActor
final class ListPagingTests: XCTestCase {
    private let sent = SidebarItem.systemLabel(id: "SENT", name: "Sent")
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
    private static let big = 1_000
    private static let small = 500

    /// `big` one-message threads in Sent (`s1` oldest ... `s1000` newest, every 50th unread) and
    /// `small` DIFFERENT threads in the Inbox, so a wrong mailbox's rows are recognisable by id.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SENT", name: "SENT", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        var threadIDs: [String] = [], messages: [Message] = [], links: [MessageLabel] = []
        for i in 1...Self.big {
            threadIDs.append("s\(i)")
            messages.append(Message(id: "sm\(i)", threadId: "s\(i)", sender: "a@b.com", subject: "S\(i)",
                                    internalDate: Date(timeIntervalSince1970: TimeInterval(i))))
            links.append(MessageLabel(messageId: "sm\(i)", labelId: "SENT"))
            if i % 50 == 0 { links.append(MessageLabel(messageId: "sm\(i)", labelId: "UNREAD")) }
        }
        for i in 1...Self.small {
            threadIDs.append("i\(i)")
            messages.append(Message(id: "im\(i)", threadId: "i\(i)", sender: "c@d.com", subject: "I\(i)",
                                    internalDate: Date(timeIntervalSince1970: TimeInterval(i))))
            links.append(MessageLabel(messageId: "im\(i)", labelId: "INBOX"))
        }
        // Built by `map`: in TYPE position `Thread` is ambiguous with Foundation's.
        try await s.upsertThreads(threadIDs.map { Thread(id: $0) })
        try await s.upsertMessages(messages)
        try await s.upsertMessageLabels(links)
        return s
    }

    private func coordinator(in item: SidebarItem? = nil) async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try await store(), scopeDefaults: .transient())
        await c.start()
        await c.select(item: item ?? sent)
        return c
    }

    private func ids(_ c: MailboxCoordinator) -> [String] { c.list.rows.map(\.threadID) }

    func testAMailboxOpensOnItsNewestPage() async throws {
        let c = try await coordinator()
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertEqual(ids(c).first, "s1000", "newest first")
        XCTAssertEqual(ids(c).last, "s701")
        XCTAssertTrue(c.list.mayHaveMore)
    }

    // MARK: - GRE-519 item 1: a sync does not push loaded rows off the end

    /// `count` new one-message threads in Sent, newer than every fixture row.
    private func arrive(_ count: Int, in s: MailStore) async throws {
        let ids = (1...count).map { "n\($0)" }
        try await s.upsertThreads(ids.map { Thread(id: $0) })
        try await s.upsertMessages(ids.enumerated().map { i, id in
            Message(id: "m-\(id)", threadId: id, sender: "a@b.com", subject: id,
                    internalDate: Date(timeIntervalSince1970: TimeInterval(10_000 + i)))
        })
        try await s.upsertMessageLabels(ids.map { MessageLabel(messageId: "m-\($0)", labelId: "SENT") })
    }

    /// Five new messages on a sync used to push the five oldest loaded rows past the end, so someone
    /// reading the bottom of the list watched it shrink under them. Only once the user has PAGED
    /// (review 2026-09-28, L6): see the first-page test below.
    func testNewMailOnASyncKeepsEveryLoadedRow() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        await c.loadMore()
        XCTAssertEqual(ids(c).last, "s401", "fixture premise: two pages loaded")

        try await arrive(5, in: s)
        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.list.rows.count, 2 * MailListModel.pageSize + 5)
        XCTAssertEqual(ids(c).first, "n5", "the new mail is on top")
        XCTAssertEqual(ids(c).last, "s401", "and the bottom of the list did not move")
        XCTAssertTrue(c.list.mayHaveMore, "and the paging below it still knows there is more")
    }

    /// Review 2026-09-28 (L6): on the first page nobody is at the bottom (reaching it pages on), so new
    /// mail pushes the oldest rows off as it always did, and `limit` does not creep up all session.
    func testOnTheFirstPageNewMailDoesNotGrowTheList() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)

        try await arrive(5, in: s)
        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertEqual(c.list.limit, MailListModel.pageSize)
        XCTAssertEqual(ids(c).first, "n5")
    }

    /// Review 2026-09-28 (L5): the old LAST row itself leaving is not new mail. Its backfill used to be
    /// counted as an arrival, so archiving the bottom row grew the list with nothing arriving.
    func testTheLastRowLeavingDoesNotGrowTheList() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        await c.loadMore()
        XCTAssertEqual(ids(c).last, "s401", "fixture premise")

        try await s.removeLabel("SENT", fromMessage: "sm401", accountId: Account.migratedID)
        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.list.limit, 2 * MailListModel.pageSize)
        XCTAssertEqual(c.list.rows.count, 2 * MailListModel.pageSize)
        XCTAssertEqual(ids(c).last, "s400", "backfilled from below, as any page is")
    }

    /// Rows only LEAVING (archived elsewhere) is not new mail: the page backfills from below, as before,
    /// and the list does not grow.
    func testASyncThatOnlyRemovesRowsDoesNotGrowTheList() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        for i in 996...1000 {
            try await s.removeLabel("SENT", fromMessage: "sm\(i)", accountId: Account.migratedID)
        }
        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertEqual(ids(c).first, "s995")
        XCTAssertEqual(c.list.limit, MailListModel.pageSize)
    }

    /// Changing what is listed still starts over at one page: the kept span belongs to one list.
    func testANewMailboxStillOpensOnOnePage() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        try await arrive(5, in: s)
        await c.syncNow(reconcilingLabels: false)
        await c.select(item: inbox)
        await c.select(item: sent)

        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertEqual(c.list.limit, MailListModel.pageSize)
    }

    func testEachLoadMoreAddsAPageUntilTheMailboxRunsOut() async throws {
        let c = try await coordinator()
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, 600)
        XCTAssertEqual(ids(c).last, "s401")
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, 900)
        XCTAssertTrue(c.list.mayHaveMore)
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, Self.big)
        XCTAssertEqual(ids(c).last, "s1")
        XCTAssertFalse(c.list.mayHaveMore, "a short page is the end")
        let limit = c.list.limit
        await c.loadMore()
        XCTAssertEqual(c.list.limit, limit, "nothing more is attempted past the end")
        XCTAssertEqual(c.list.rows.count, Self.big)
    }

    /// Six unread rows in a page of 300: the filter must not make the page look like the end.
    func testAFilteredPageStillReportsMoreFromTheUnfilteredCount() async throws {
        let c = try await coordinator()
        await c.setListFilter(.unread)
        XCTAssertEqual(c.list.rows.count, 6)
        XCTAssertTrue(c.list.mayHaveMore)
        await c.loadMore()
        XCTAssertEqual(c.list.limit, 600)
        XCTAssertEqual(c.list.rows.count, 12)
    }

    /// A filter over mail it hides entirely leaves no row to appear, so `loadMore` pages on while each
    /// page adds nothing, within its bound.
    func testAFilterThatHidesAWholePageKeepsPagingWhileNothingShows() async throws {
        let s = try await store()
        // Starred mail only in the oldest 100 threads: pages one to three show nothing.
        try await s.upsertMessageLabels((1...100).map { MessageLabel(messageId: "sm\($0)", labelId: "STARRED") })
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        await c.setListFilter(.starred)
        XCTAssertEqual(c.list.rows.count, 0)
        XCTAssertTrue(c.list.mayHaveMore)
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, 100)
        XCTAssertEqual(c.list.limit, 1_200)
    }

    func testChangingWhatIsListedGoesBackToTheFirstPage() async throws {
        let c = try await coordinator()

        await c.loadMore()
        XCTAssertEqual(c.list.limit, 600)
        await c.select(item: inbox)
        XCTAssertEqual(c.list.limit, MailListModel.pageSize, "mailbox switch")
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)

        await c.select(item: sent)
        await c.loadMore()
        await c.setScope(.account(Account.migratedID))
        XCTAssertEqual(c.list.limit, MailListModel.pageSize, "scope change")
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)

        await c.loadMore()
        await c.setListMode(.messages)
        XCTAssertEqual(c.list.limit, MailListModel.pageSize, "mode change")
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)

        await c.loadMore()
        await c.setListFilter(.unread)
        XCTAssertEqual(c.list.limit, MailListModel.pageSize, "filter change")
        await c.setListFilter(.all)

        await c.loadMore()
        XCTAssertEqual(c.list.limit, 600)
        await c.searchAsYouType("anything")
        XCTAssertTrue(c.isSearching)
        XCTAssertFalse(c.list.mayHaveMore, "search results are not paged")
        await c.clearSearch()
        XCTAssertEqual(c.list.limit, MailListModel.pageSize, "leaving search")
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
    }

    /// New mail must not snap a scrolled-down list back to its first page.
    func testASyncReloadKeepsTheCurrentPage() async throws {
        let c = try await coordinator()
        await c.loadMore()
        await c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(c.list.limit, 600)
        XCTAssertEqual(c.list.rows.count, 600)
        XCTAssertTrue(c.list.mayHaveMore)
    }

    /// The load-more's rows are fetched, then the user picks the Inbox, and only THEN does the
    /// load-more try to assign. It must drop them: Sent's 600 rows under the Inbox is the defect.
    func testALoadMoreThatLandsAfterAMailboxSwitchIsDropped() async throws {
        let c = try await coordinator()
        let (gate, open) = AsyncStream<Void>.makeStream()
        var held = false
        c.list.afterMailboxFetch = { [sent] item in
            guard item == sent, !held else { return }
            held = true
            for await _ in gate { break }
        }
        let loadMore = Task { await c.loadMore() }
        // Bounded: wait for the load-more to be parked inside its fetch.
        for _ in 0..<2000 where !held { await Task.yield(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(held, "the load-more never reached its fetch, so this proves nothing")
        await c.select(item: inbox)
        open.yield()
        open.finish()
        await loadMore.value
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertEqual(ids(c).first, "i500", "the Inbox's first page, not Sent's stale rows")
        XCTAssertEqual(c.list.limit, MailListModel.pageSize)
        XCTAssertTrue(c.list.mayHaveMore)
    }

    /// Two rows near the end appear together and both ask. One page, not two.
    func testRepeatedTriggersForOnePageRaiseTheLimitOnce() async throws {
        let c = try await coordinator()
        async let a: Void = c.loadMore()
        async let b: Void = c.loadMore()
        async let d: Void = c.loadMore()
        _ = await (a, b, d)
        XCTAssertEqual(c.list.limit, 600)
        XCTAssertEqual(c.list.rows.count, 600)
    }

    func testMessagesModePagesTheSameWay() async throws {
        let c = try await coordinator()
        await c.setListMode(.messages)
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertEqual(c.list.rows.first?.id, .message("sm1000"))
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, 600)
        await c.loadMore()
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, Self.big)
        XCTAssertFalse(c.list.mayHaveMore)
    }

    /// Every sidebar route that reads the store pages, not just labels.
    func testInboxAndAllMailPageToo() async throws {
        let c = try await coordinator(in: inbox)
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        await c.select(item: .allMail)
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertTrue(c.list.mayHaveMore)
    }

    /// The trigger itself, in the real `MailListView`. The List builds hosting views for rows it has
    /// not shown, so this pins that the near-end rows do NOT fire merely by being inserted (which
    /// would load the whole mailbox a page at a time on open) and DO fire once scrolled to.
    func testTheListAsksForTheNextPageOnlyWhenScrolledToTheEnd() async throws {
        let c = try await coordinator()
        let host = NSHostingView(rootView: Host(coordinator: c))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(c.list.limit, MailListModel.pageSize, "opening the mailbox must not page on its own")

        let table = try XCTUnwrap(Self.firstTableView(in: host))
        XCTAssertEqual(table.numberOfRows, MailListModel.pageSize)
        table.scrollRowToVisible(table.numberOfRows - 1)
        host.layoutSubtreeIfNeeded()
        for _ in 0..<500 where c.list.rows.count < 600 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(c.list.limit, 600)
        XCTAssertEqual(c.list.rows.count, 600)
        window.close()
    }

    // MARK: fix round 1 (review I1-I3, M1-M5)

    /// `count` read one-message threads in Sent, `u1` oldest; every `unreadEvery`th one unread.
    private func sentStore(_ count: Int, unreadEvery: Int? = nil) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        var messages: [Message] = [], links: [MessageLabel] = []
        for i in 1...count {
            messages.append(Message(id: "um\(i)", threadId: "u\(i)", sender: "a@b.com", subject: "U\(i)",
                                    internalDate: Date(timeIntervalSince1970: TimeInterval(i))))
            links.append(MessageLabel(messageId: "um\(i)", labelId: "SENT"))
            if let n = unreadEvery, i % n == 0 { links.append(MessageLabel(messageId: "um\(i)", labelId: "UNREAD")) }
        }
        try await s.upsertThreads((1...count).map { Thread(id: "u\($0)") })
        try await s.upsertMessages(messages)
        try await s.upsertMessageLabels(links)
        return s
    }

    /// The real `MailListView` in a window, as the reviewer's probe hosted it.
    private func host(_ c: MailboxCoordinator, height: CGFloat = 500) -> NSWindow {
        let view = NSHostingView(rootView: Host(coordinator: c))
        view.frame = NSRect(x: 0, y: 0, width: 420, height: height)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    /// Bounded: until the limit has held still, with nothing loading, for a second (or 20 s). Half a
    /// second could end it in a pause between pages on a slow runner.
    private func settle(_ c: MailboxCoordinator) async throws {
        var last = -1, still = 0
        for _ in 0..<400 {
            try await Task.sleep(for: .milliseconds(50))
            if c.list.limit == last && !c.list.isLoadingMore { still += 1 } else { still = 0 }
            last = c.list.limit
            if still >= 20 { return }
        }
    }

    /// Found while rendering GRE-519 item 4: a sparse filter that leaves a FEW rows (not none) stopped
    /// paging after its first page with its budget unspent. The visible row was already on screen
    /// before the filter, so its appear-trigger never fired again, and the stranded rule only covered an
    /// EMPTY list: one unread conversation showed, older unread mail was unreachable, and no Load More
    /// was offered. A list shorter than the trigger zone now pages on, within the budget, and ends at
    /// Load More.
    func testASparseFilterWithAFewRowsKeepsPagingToItsBudgetInTheRealView() async throws {
        let c = MailboxCoordinator(store: try await sentStore(6_000, unreadEvery: 1_000), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        let window = host(c)
        try await settle(c)
        await c.setListFilter(.unread)
        try await settle(c)
        let cap = MailListModel.pageSize * (1 + MailListModel.maxAutoPages)
        XCTAssertEqual(c.list.limit, cap, "paging stopped short of its budget with more mail behind it")
        XCTAssertEqual(c.list.rows.map(\.threadID), ["u6000", "u5000", "u4000", "u3000"])
        XCTAssertTrue(c.list.pagingStalled, "and at the budget it must offer Load More")
        window.close()
    }

    /// Review 2026-09-28 (L4): stalled at the budget with a short list, a scroll (a bounce is enough)
    /// refilled the budget, so Load More went away, but the auto-page trigger was keyed on
    /// `isShortOfRows`, which had not changed, so nothing loaded either: no button, no paging. Keyed on
    /// `wantsAutoPage` (short of rows AND budget left), a refill resumes paging.
    func testAScrollThatRefillsTheBudgetResumesPagingAShortList() async throws {
        let c = MailboxCoordinator(store: try await sentStore(12_000, unreadEvery: 1_000), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        let window = host(c)
        try await settle(c)
        await c.setListFilter(.unread)
        try await settle(c)
        let cap = MailListModel.pageSize * (1 + MailListModel.maxAutoPages)
        XCTAssertTrue(c.list.pagingStalled, "fixture premise: stalled at the budget")

        c.listScrolled()
        try await settle(c)

        XCTAssertGreaterThan(c.list.limit, cap, "the refill neither paged nor left Load More")
        window.close()
    }

    /// GRE-519 item 4, rendered to look at: a sparse filter leaves three rows and paging stalls, in a
    /// list short enough that they fill it, which is when the old bottom overlay sat on the last row.
    ///
    ///     FARNSWORTH_PREVIEW=1 FARNSWORTH_PREVIEW_OUT=<png> swift test --package-path app/FarnsworthUI \
    ///         --filter testWriteTheStalledListWithRows
    func testWriteTheStalledListWithRows() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW"] == "1",
                          "set FARNSWORTH_PREVIEW=1 to write the render")
        let c = MailboxCoordinator(store: try await sentStore(6_000, unreadEvery: 1_000), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        let window = host(c, height: 200)
        try await settle(c)
        await c.setListFilter(.unread)
        try await settle(c)
        XCTAssertTrue(c.list.pagingStalled, "fixture premise")
        XCTAssertFalse(c.list.rows.isEmpty, "fixture premise: some rows show")
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW_OUT"]
                      ?? NSTemporaryDirectory() + "stalled-list.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out)
        print("wrote \(out.path), rows: \(c.list.rows.count)")
    }

    /// I1: a filter hiding everything, in the real view, with nobody scrolling. The stranded trigger
    /// fires after every page; the budget must hold across all of them.
    func testAnAllHidingFilterStopsAtItsBudgetInTheRealView() async throws {
        let c = MailboxCoordinator(store: try await sentStore(6_000), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        let window = host(c)
        try await settle(c)
        await c.setListFilter(.starred)
        try await settle(c)
        let cap = MailListModel.pageSize * (1 + MailListModel.maxAutoPages)
        XCTAssertLessThanOrEqual(c.list.limit, cap, "automatic paging ran past its one budget")
        XCTAssertEqual(c.list.rows.count, 0)
        XCTAssertTrue(c.list.pagingStalled, "the list must say it stopped, and offer Load More")
        // Load More goes on, with a fresh budget.
        await c.loadMoreRequested()
        try await settle(c)
        XCTAssertGreaterThan(c.list.limit, cap)
        window.close()
    }

    /// M1: a sparse filter pages on its own while its rows do not fill the window, but within the same
    /// budget.
    func testASparseFilterPagesOnItsOwnOnlyWithinTheBudget() async throws {
        let c = MailboxCoordinator(store: try await sentStore(6_000, unreadEvery: 50), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        let window = host(c)
        try await settle(c)
        await c.setListFilter(.unread)
        try await settle(c)
        XCTAssertLessThanOrEqual(c.list.limit, MailListModel.pageSize * (1 + MailListModel.maxAutoPages))
        window.close()
    }

    /// A real scroll refills the budget, so scrolling keeps paging however far the user goes.
    // Each claim is followed by a list load, as `loadMore` does. This used `syncNow` as that load, which
    // since P5 no longer reloads anything when the store has not changed.
    func testScrollingRefillsTheBudget() async throws {
        let c = MailboxCoordinator(store: try await sentStore(6_000), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        XCTAssertEqual(c.list.autoPagesLeft, MailListModel.maxAutoPages)
        for _ in 0..<MailListModel.maxAutoPages { _ = c.list.claimNextPage(); await c.refresh() }
        XCTAssertTrue(c.list.mayHaveMore, "the mailbox is not exhausted, so a refusal is the budget")
        XCTAssertFalse(c.list.claimNextPage(), "spent")
        c.list.userScrolled()
        XCTAssertTrue(c.list.claimNextPage(), "a scroll refills it")
        await c.refresh()
        for _ in 0..<3 { _ = c.list.claimNextPage(); await c.refresh() }
        await c.setListFilter(.unread)
        XCTAssertEqual(c.list.autoPagesLeft, MailListModel.maxAutoPages, "a reset starts a new budget")
    }

    /// The observer in the real view: pages landing are not a scroll, a scroll is.
    func testOnlyARealScrollRefillsTheBudgetInTheRealView() async throws {
        let c = try await coordinator()
        let window = host(c)
        try await settle(c)
        await c.loadMore()
        await c.loadMore()
        try await settle(c)
        XCTAssertEqual(c.list.rows.count, 900)
        XCTAssertEqual(c.list.autoPagesLeft, MailListModel.maxAutoPages - 2, "rows landing refilled the budget")
        let table = try XCTUnwrap(Self.firstTableView(in: try XCTUnwrap(window.contentView)))
        table.scrollRowToVisible(100)
        for _ in 0..<500 where c.list.autoPagesLeft != MailListModel.maxAutoPages {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(c.list.autoPagesLeft, MailListModel.maxAutoPages, "a scroll must refill it")
        window.close()
    }

    /// Opens `target` the way a click does.
    private func open(_ c: MailboxCoordinator, _ target: MailTarget) async {
        c.selectFromList(target)
        await c.loadOpened(target)
    }

    /// I2: reading a conversation from page 2 and switching to messages keeps the reader on it.
    func testAModeSwitchKeepsASelectionFromPastPageOne() async throws {
        let c = try await coordinator()
        await c.loadMore()
        await open(c, .thread("s550"))
        await c.setListMode(.messages)
        XCTAssertEqual(c.selectedTargets, [.message("sm550")])
        XCTAssertNotNil(c.list.rowsByID[.message("sm550")], "the row stays listed")
        XCTAssertEqual(c.list.rows.last?.id, .message("sm550"), "appended at the end, past page 1")
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize + 1)
        XCTAssertEqual(c.reading.target, .message("sm550"))
        // And back again.
        await c.setListMode(.conversations)
        XCTAssertEqual(c.selectedTargets, [.thread("s550")])
        XCTAssertNotNil(c.list.rowsByID[.thread("s550")])
        XCTAssertEqual(c.reading.target, .thread("s550"))
    }

    /// I3, filter: the row being read survives the reset (the filter's own protection keeps it).
    func testAFilterChangeKeepsASelectionFromPastPageOne() async throws {
        let c = try await coordinator()
        await c.loadMore()
        await open(c, .thread("s550"))
        await c.setListFilter(.unread)
        XCTAssertEqual(c.selectedTargets, [.thread("s550")])
        XCTAssertNotNil(c.list.rowsByID[.thread("s550")], "a selection with no row is the review's I3")
        XCTAssertNotNil(c.reading.accountID)
    }

    /// I3, scope; and the carried row is never listed twice once paging reaches it naturally.
    func testAScopeChangeKeepsASelectionAndLaterPagesDoNotDuplicateIt() async throws {
        let c = try await coordinator()
        await c.loadMore()
        await open(c, .thread("s550"))
        await c.setScope(.account(Account.migratedID))
        XCTAssertEqual(c.selectedTargets, [.thread("s550")])
        XCTAssertEqual(c.list.rows.last?.id, .thread("s550"))
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize + 1)
        // A sync reload keeps it listed.
        await c.syncNow(reconcilingLabels: false)
        XCTAssertNotNil(c.list.rowsByID[.thread("s550")])
        // The next page reaches it: one copy, in its own place.
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, 600)
        XCTAssertEqual(Set(c.list.rows.map(\.id)).count, 600)
        XCTAssertEqual(c.list.rows.firstIndex { $0.id == .thread("s550") }, 450)
    }

    // MARK: opened from outside the list (review 2026-12-18, 2 #2)

    /// Mail opened from Spotlight, the command line or a Shortcut is usually older than the first page.
    /// It stays open through later syncs, listed past the page, without loading the mailbox up to it.
    private func assertStaysOpen(_ target: MailTarget, _ c: MailboxCoordinator, _ what: String,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        for pass in ["opened", "first sync", "second sync"] {
            if pass != "opened" {
                await c.syncNow(reconcilingLabels: false)
                await c.refresh()
            }
            XCTAssertEqual(c.selectedTargets, [target], "\(what), \(pass)", file: file, line: line)
            XCTAssertEqual(c.reading.target, target, "\(what), \(pass)", file: file, line: line)
            XCTAssertNotNil(c.list.rowsByID[target], "\(what), \(pass): no row", file: file, line: line)
            XCTAssertEqual(c.list.limit, MailListModel.pageSize, "\(what), \(pass): loaded more", file: file, line: line)
        }
    }

    func testOldMailOpenedFromOutsideTheListStaysOpen() async throws {
        for mode in [ListMode.conversations, .messages] {
            for (mailbox, message, thread) in [("Inbox", "im20", "i20"), ("All Mail", "sm20", "s20")] {
                for start in [sent, inbox, .allMail] {
                    let c = try await coordinator(in: start)
                    await c.setListMode(mode)
                    await c.openFromNotification(messageID: message, accountId: Account.migratedID)
                    XCTAssertEqual(c.selection, mailbox == "Inbox" ? inbox : .allMail)
                    await assertStaysOpen(mode == .conversations ? .thread(thread) : .message(message), c,
                                          "\(mailbox) from \(start.displayName), \(mode)")
                }
            }
        }
    }

    /// Mail in Trash or Spam opened from Spotlight or the command line (review 2026-12-18, display
    /// settings): All Mail lists neither, so opened there its row was dropped at the next reload and the
    /// conversation closed. It opens in its own mailbox instead. Old enough to lie past page 1 there too.
    func testTrashAndSpamOpenedFromOutsideTheListStayOpen() async throws {
        let trash = SidebarItem.systemLabel(id: "TRASH", name: "Trash")
        let spam = SidebarItem.systemLabel(id: "SPAM", name: "Spam")
        for mode in [ListMode.conversations, .messages] {
            for (mailbox, label, message, thread) in [(trash, "TRASH", "sm20", "s20"), (spam, "SPAM", "sm21", "s21")] {
                for start in [sent, inbox, SidebarItem.allMail] {
                    let s = try await store()
                    try await s.upsertLabels([Label(id: "TRASH", name: "TRASH", type: "system"),
                                              Label(id: "SPAM", name: "SPAM", type: "system")])
                    // Every Sent message in Trash (even) or Spam (odd): 500 in each, so the opened one lies
                    // past the first page there as well.
                    try await s.upsertMessageLabels((1...Self.big).map {
                        MessageLabel(messageId: "sm\($0)", labelId: $0 % 2 == 0 ? "TRASH" : "SPAM")
                    })
                    let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
                    await c.start()
                    await c.select(item: start)
                    await c.setListMode(mode)
                    await c.openFromNotification(messageID: message, accountId: Account.migratedID)
                    XCTAssertEqual(c.selection, mailbox, "\(label) from \(start.displayName), \(mode)")
                    await assertStaysOpen(mode == .conversations ? .thread(thread) : .message(message), c,
                                          "\(label) from \(start.displayName), \(mode)")
                }
            }
        }
    }

    /// With a search on screen the rows are its results, so the mailbox has to come back first, even
    /// when it is the one the mail is in.
    func testOldMailOpenedOverASearchLeavesTheSearch() async throws {
        let c = try await coordinator(in: inbox)
        await c.searchAsYouType("S4")
        XCTAssertTrue(c.isSearching, "fixture premise")
        await c.openFromNotification(messageID: "im20", accountId: Account.migratedID)
        XCTAssertFalse(c.isSearching)
        await assertStaysOpen(.thread("i20"), c, "over a search")
    }

    /// Opening the next mail lets the last one go.
    func testOnlyTheOpenMailIsCarried() async throws {
        let c = try await coordinator(in: inbox)
        await c.openFromNotification(messageID: "im20", accountId: Account.migratedID)
        await c.openFromNotification(messageID: "im30", accountId: Account.migratedID)
        await assertStaysOpen(.thread("i30"), c, "the second")
        XCTAssertNil(c.list.rowsByID[.thread("i20")])
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize + 1)
    }

    /// A carried row still leaves when triage takes it out of the mailbox; carrying is not a pin.
    func testACarriedRowStillLeavesWhenArchived() async throws {
        let c = try await coordinator(in: inbox)
        await c.loadMore()
        await open(c, .thread("i150"))
        await c.setListFilter(.unread)
        XCTAssertNotNil(c.list.rowsByID[.thread("i150")])
        await c.archive([.thread("i150")])
        XCTAssertNil(c.list.rowsByID[.thread("i150")])
        XCTAssertTrue(c.selectedTargets.isEmpty)
        XCTAssertTrue(c.list.carried.isEmpty)
    }

    /// Carrying keeps parity with a page-1 row, no more: when the mail leaves the mailbox while still
    /// selected (a label removed on another device, then a sync), the row goes, as a page-1 row would.
    ///
    /// The row is still selected WHILE the sync's reload runs, so only `holds` can drop it; the
    /// selection is pruned only afterwards. This test used to assert the selection survived the sync,
    /// which was the GRE-517 defect itself (a pane left on mail the list no longer holds); since that
    /// fix the selection goes with the row.
    func testACarriedRowThatLeavesTheMailboxIsNotListed() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        await c.loadMore()
        await open(c, .thread("s550"))
        await c.setListFilter(.unread)
        XCTAssertNotNil(c.list.rowsByID[.thread("s550")])
        try await s.removeLabel("SENT", fromMessage: "sm550", accountId: Account.migratedID)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertNil(c.list.rowsByID[.thread("s550")])
        XCTAssertTrue(c.selectedTargets.isEmpty, "the selection leaves with its row (GRE-517)")
    }

    /// GRE-528: the same, in a Categorized Inbox, where leaving is a CATEGORY change. Another client
    /// moves the carried conversation to Promotions, which the account splits out: the Inbox no longer
    /// lists it, so neither may the carried row. Judged from its labels it stayed (INBOX is still on
    /// it); the Inbox query itself says otherwise.
    func testACarriedInboxRowRecategorisedIntoASplitTabLeaves() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "CATEGORY_PROMOTIONS", name: "Promotions", type: "system")])
        try await s.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: true,
                                     splitCategories: [.promotions], completedAt: Date())
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: inbox)
        await c.loadMore()
        await open(c, .thread("i150"))
        await c.setListFilter(.unread)
        XCTAssertNotNil(c.list.rowsByID[.thread("i150")], "fixture premise: carried past page 1")

        try await s.addLabel("CATEGORY_PROMOTIONS", toMessage: "im150", accountId: Account.migratedID)
        await c.syncNow(reconcilingLabels: false)

        XCTAssertNil(c.list.rowsByID[.thread("i150")], "a conversation the Inbox no longer lists stayed listed")
    }

    /// Selecting something else stops carrying the old row.
    func testMovingTheSelectionStopsCarrying() async throws {
        let c = try await coordinator()
        await c.loadMore()
        await open(c, .thread("s550"))
        // Scope, not a filter: with no filter nothing else would hide the row once it is not carried.
        await c.setScope(.account(Account.migratedID))
        XCTAssertNotNil(c.list.rowsByID[.thread("s550")])
        c.selectFromList(.thread("s1000"))
        await c.syncNow(reconcilingLabels: false)
        XCTAssertNil(c.list.rowsByID[.thread("s550")])
    }

    /// M3: a mailbox of exactly one page is not "300+", and the title keeps "+" while a page loads.
    func testMoreIsKnownNotGuessed() async throws {
        let c = MailboxCoordinator(store: try await sentStore(MailListModel.pageSize), scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        XCTAssertEqual(c.list.rows.count, MailListModel.pageSize)
        XCTAssertFalse(c.list.mayHaveMore, "exactly one page: nothing is left")

        let big = try await coordinator()
        var loadingSeen = false
        big.list.afterMailboxFetch = { _ in loadingSeen = big.list.isLoadingMore }
        await big.loadMore()
        XCTAssertTrue(loadingSeen, "a claimed page is still 'more' while it loads")
        XCTAssertFalse(big.list.isLoadingMore)
    }

    /// M2: an account added under All Accounts is a scope change, so paging resets.
    func testAnAccountArrivingUnderAllAccountsResetsPaging() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.select(item: sent)
        await c.loadMore()
        XCTAssertEqual(c.list.limit, 600)
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        await c.accountSettingsChanged()
        XCTAssertEqual(c.list.limit, MailListModel.pageSize)
    }

    /// M5: the routes the first round left unmutated: user label and category, both modes; and the
    /// Inbox and All Mail in message mode.
    func testUserLabelAndCategoryAndMessageModeRoutesPage() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "CATEGORY_SOCIAL", name: "CATEGORY_SOCIAL", type: "system"),
                                  Label(id: "Label_1", name: "Travel", type: "user")])
        var messages: [Message] = [], links: [MessageLabel] = []
        for i in 1...400 {
            messages.append(Message(id: "cm\(i)", threadId: "c\(i)", sender: "a@b.com", subject: "C\(i)",
                                    internalDate: Date(timeIntervalSince1970: TimeInterval(i))))
            for l in ["INBOX", "CATEGORY_SOCIAL", "Label_1"] { links.append(MessageLabel(messageId: "cm\(i)", labelId: l)) }
        }
        try await s.upsertThreads((1...400).map { Thread(id: "c\($0)") })
        try await s.upsertMessages(messages)
        try await s.upsertMessageLabels(links)
        try await s.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: true,
                                     splitCategories: Set(MailCategory.splittable), completedAt: Date())
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        let label = SidebarItem.userLabel(UserLabel(account: Account.migratedID, labelID: "Label_1", name: "Travel"))
        for mode in [ListMode.conversations, .messages] {
            await c.setListMode(mode)
            for item in [label, .category(.social)] {
                await c.select(item: item)
                XCTAssertEqual(c.list.rows.count, MailListModel.pageSize, "\(item) in \(mode)")
                XCTAssertTrue(c.list.mayHaveMore)
            }
        }
        let main = try await coordinator(in: inbox)
        await main.setListMode(.messages)
        XCTAssertEqual(main.list.rows.count, MailListModel.pageSize, "Inbox, messages")
        await main.select(item: .allMail)
        XCTAssertEqual(main.list.rows.count, MailListModel.pageSize, "All Mail, messages")
    }

    private struct Host: View {
        let coordinator: MailboxCoordinator
        @FocusState private var pane: MailboxPane?
        var body: some View {
            MailListView(coordinator: coordinator, focusedPane: $pane)
                .environment(\.palette, .light)
        }
    }

    private static func firstTableView(in view: NSView) -> NSTableView? {
        if let t = view as? NSTableView { return t }
        for sub in view.subviews {
            if let found = firstTableView(in: sub) { return found }
        }
        return nil
    }
}
