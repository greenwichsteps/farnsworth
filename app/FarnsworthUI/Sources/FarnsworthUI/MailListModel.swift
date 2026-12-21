import Foundation
import MailStore

@MainActor
@Observable
public final class MailListModel {
    private let store: MailStore
    public private(set) var rows: [MailRow] = []
    /// `rows` by id, rebuilt with them in `assign`. Every row's context menu looks up the rows it
    /// would act on, and the list evaluates every row's menu on each update: a linear scan there made
    /// one update quadratic in the mailbox size, and an unbounded Sent pinned the main thread for
    /// minutes (founder, 2026-09-28).
    public private(set) var rowsByID: [MailTarget: MailRow] = [:]
    /// Each row's position in `rows`, rebuilt with them in `assign`: lets a selection's rows be put in
    /// list order without scanning the list (perf P7).
    private(set) var indexByID: [MailTarget: Int] = [:]
    /// Conversations or single messages (GRE-448). `MailboxCoordinator.setListMode` sets it and then
    /// reloads; nothing else writes it.
    public var mode: ListMode = .conversations
    /// Unread-only / starred-only (GRE-204). `MailboxCoordinator.setListFilter` sets it and reloads;
    /// nothing else writes it.
    public var filter: ListFilter = .all
    /// The selection the filter must keep visible whatever it says, so opening an unread conversation
    /// does not delete the row under the reader (see `ListFilter.keeps`). Pushed in by the coordinator,
    /// which owns the selection; this model deliberately holds no opinion about it.
    public var protectedSelection: Set<MailTarget> = []

    // MARK: paging (founder-approved 2026-09-28)

    /// How many rows one page of a mailbox holds. A mailbox used to load EVERY conversation, and
    /// inserting n rows into the macOS List is quadratic in AppKit (each row's hosting view registers a
    /// KVO observer on the window, and every registration copies the observer list), so opening a
    /// Spam of thousands hung the app for minutes. One constant, so the page and the trigger agree.
    public static let pageSize = 300
    /// How close to the end a row has to be for its appearance to ask for the next page.
    static let loadMoreThreshold = 20

    /// How many rows the current mailbox asks the store for. Starts at one page and grows a page at a
    /// time (`claimNextPage`); `resetPaging` puts it back. A sync reload reads it as it stands, so new
    /// mail never snaps a scrolled-down list back to its first page.
    public private(set) var limit = MailListModel.pageSize
    /// Whether the mailbox holds mail past the current limit. KNOWN, not guessed: every load asks the
    /// store for one row more than the limit, so a mailbox of exactly 300 is not "300+". Judged on what
    /// the STORE returned, before `filter` hides anything: an unread-only view of a full page can show
    /// three rows and still have more behind them. False for search results and after a reset.
    public private(set) var mayHaveMore = false
    /// A page has been claimed and its load has not landed yet. With `mayHaveMore` it is what the title
    /// reads, so the count never states a total while the next page is on its way (review M3).
    public private(set) var isLoadingMore = false
    /// How many pages may still load without the user scrolling (review I1). A filter can leave every
    /// row on screen, so each page's new rows appear at once and ask for the next page; and a filter
    /// that hides everything asks through the view's stranded trigger after every page. Neither is the
    /// user asking. One budget per reset, refilled only by a real scroll (`userScrolled`) or the
    /// explicit Load More (`refillAutoPages`); a claim is refused once it is spent.
    public private(set) var autoPagesLeft = MailListModel.maxAutoPages
    /// Pages one reset (or one scroll) may load on its own: 300 x (1 + 10) = 3,300 rows at most.
    public static let maxAutoPages = 10
    /// The list has more mail but will not fetch it until asked: the budget is spent and nothing is
    /// loading. The view offers Load More in this state.
    public var pagingStalled: Bool { mayHaveMore && autoPagesLeft == 0 && !isLoadingMore }
    /// The list has more mail and too few rows for any to ask for it (GRE-519). Every row of a list
    /// shorter than the trigger zone is a trigger row, but a row fires only when it APPEARS, and one
    /// that was already on screen (the rows a filter leaves standing) never does again; nor can so
    /// short a list be scrolled. So the view pages on its own in this state, within the budget, which
    /// is what ends it at `pagingStalled` and Load More. It used to be "no rows at all", which left a
    /// filter showing one conversation with its budget unspent and older matches unreachable.
    public var isShortOfRows: Bool { mayHaveMore && rows.count < Self.loadMoreThreshold }
    /// Short of rows AND allowed to page: what the view's automatic paging is keyed on (review
    /// 2026-09-28, L4). Keyed on `isShortOfRows` alone, a scroll that refilled a spent budget changed
    /// nothing the view watched, so Load More went away (`pagingStalled` false) and nothing loaded.
    /// This turns true again on the refill, so paging resumes.
    public var wantsAutoPage: Bool { isShortOfRows && autoPagesLeft > 0 }
    /// Rows kept listed although they lie past the loaded page (review I2, I3). Set at a reset from the
    /// selection (`resetPaging(carrying:)`), so changing mode, filter or scope while reading a row on
    /// page 3 does not strand the reader on a conversation with no row. Every mailbox load fetches the
    /// missing ones by ref and appends them, still subject to the filter's own protection rules and to
    /// the row still belonging to the mailbox (`holds`), so a triaged-away row leaves as it always did.
    /// The coordinator narrows it to the selection whenever the selection changes.
    public var carried: Set<MailTarget> = []
    /// The ids of the last `loadMoreThreshold` rows. A row in this set asks for the next page when it
    /// appears. Rebuilt in `assign` so the view's check is a set lookup, not an index search per row.
    public private(set) var loadMoreTriggerIDs: Set<MailTarget> = []
    /// Bumped by every path that produces rows. A load assigns only if no later one has started, so a
    /// load-more that lands after a mailbox switch, or a sync reload that lands after a search, cannot
    /// put stale rows on screen. Newest request wins, whatever order the answers arrive in.
    private var generation = 0
    /// Which list the rows belong to, for the view's `.id`: bumped when a load assigns rows of a
    /// DIFFERENT list (mailbox, mode or accounts) than the rows on screen, never on a reload of the same
    /// one. A new table builds views for the visible rows only; editing the old one in place removed and
    /// inserted every row in one `NSTableView` update, 670 ms leaving Important (responsiveness pass,
    /// 2026-12-04). Search results do not bump it: they replace rows as you type.
    public private(set) var listIdentity = 0
    /// The list `listIdentity` was last bumped for.
    private var identityKey: PageKey?
    /// Test seam: runs after a mailbox load has fetched its rows and before it decides whether to
    /// assign them, which is the window a superseding load has to land in. Nil in production.
    @ObservationIgnored var afterMailboxFetch: (@MainActor (SidebarItem) async -> Void)?

    /// Back to the first page. For a change of WHAT is listed (mailbox, scope, mode, filter, leaving
    /// search), never for a reload of the same list. Clears `mayHaveMore` too, so a trigger from the
    /// outgoing rows cannot raise the limit before the new list's first page has landed.
    public func resetPaging(carrying targets: Set<MailTarget> = []) {
        limit = Self.pageSize
        mayHaveMore = false
        isLoadingMore = false
        autoPagesLeft = Self.maxAutoPages
        carried = targets
        lastPage = nil   // a new list: nothing loaded before belongs to it
    }

    /// What one list IS, for `lastPage`: a mailbox, in a mode, over some accounts.
    private struct PageKey: Equatable {
        let item: SidebarItem
        let mode: ListMode
        let accounts: Set<String>
    }

    /// The store page the last load of the current list returned: its ids in order, before the filter
    /// and without carried rows (GRE-519 item 1). A reload compares against it to tell new mail
    /// pushing rows off the end (keep them) from rows leaving (backfill, as before). Forgotten by a
    /// reset, since the rows of another list say nothing about this one.
    private var lastPage: (key: PageKey, ids: [MailTarget])?

    /// The user scrolled the list: pages they reach by scrolling are theirs, so the budget refills.
    public func userScrolled() { autoPagesLeft = Self.maxAutoPages }

    /// The explicit Load More in the stalled state: the same refill, by a button instead of a scroll.
    public func refillAutoPages() { autoPagesLeft = Self.maxAutoPages }

    /// Raise the limit by one page, if the list may have more. Returns whether it did. Clears
    /// `mayHaveMore` in the same synchronous step, so a second trigger for the same page (two rows
    /// appearing at once) finds nothing to claim; the load that follows decides it afresh.
    func claimNextPage() -> Bool {
        guard mayHaveMore, autoPagesLeft > 0 else { return false }
        mayHaveMore = false
        isLoadingMore = true
        autoPagesLeft -= 1
        limit += Self.pageSize
        return true
    }

    /// Every path that produces rows ends HERE, so none of them can forget the filter. Two already
    /// existed (`load` and `loadSearchResults`) plus `setRows` for the search-during-mode-switch case,
    /// and a filter applied at two of three is a filter that intermittently does nothing.
    private func assign(_ built: [MailRow]) {
        isLoadingMore = false
        // One row per target, first copy wins, as `rowsByID` below already does. Nothing should hand
        // in a duplicate (carried rows are appended only when the page lacks them), but a List with two
        // rows of one id misbehaves badly enough that this is not left to reasoning.
        var seen = Set<MailTarget>()
        let unique = built.filter { seen.insert($0.id).inserted }
        rows = filter.apply(to: unique, keeping: protectedSelection)
        rowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        indexByID = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        loadMoreTriggerIDs = Set(rows.suffix(Self.loadMoreThreshold).map(\.id))
    }

    public init(store: MailStore) { self.store = store }

    /// Build the rows for a set of matched messages (search results) WITHOUT assigning them. With
    /// threading off each match is its own row; with it on, the matches collapse to their conversations
    /// (GRE-448 §8.1). Ordering comes from the store, newest first, not from the matcher's match order.
    ///
    /// Pure on purpose. It is what lets `MailboxCoordinator.runSearch` re-check its generation with no
    /// suspension point between the check and the assignment: fetching and assigning in one call put
    /// two `await`s inside the guarded region, so two searches could both pass the guard and race to
    /// assign, last writer wins (review I-2).
    public func searchRows(messages refs: [MessageRef], accounts: Set<String>, now: Date = Date()) async -> [MailRow] {
        let mode = self.mode
        let userLabels = await userLabels(accounts: accounts)
        let messages = (try? await store.messageSummaries(refs: refs, accounts: accounts)) ?? []
        // Nothing is suppressed: search spans every mailbox, so "which folder is this in" is exactly
        // the context a result row needs — unlike a mailbox list, where the chip would be redundant.
        switch mode {
        case .messages:
            return Self.makeRows(messages, suppress: [], userLabels: userLabels, now: now)
        case .conversations:
            // Keyed by the message's own (account, id) pair, not the bare id (GRE-205 bare-id
            // scoping): see `SearchCollapse.threadRefs` for why a bare-id key cannot be trusted here.
            let threadOf = Dictionary(messages.map { (MessageRef(accountId: $0.accountId, id: $0.id), $0.threadId) },
                                      uniquingKeysWith: { a, _ in a })
            let threadRefs = SearchCollapse.threadRefs(messages: refs, threadOf: threadOf)
            let summaries = (try? await store.threadSummaries(refs: threadRefs, accounts: accounts)) ?? []
            return Self.makeRows(summaries, suppress: [], userLabels: userLabels, now: now)
        }
    }

    /// Assign pre-built rows. Synchronous, so a caller can guard immediately before it.
    /// Search results are not paged, so they end the mailbox's paging and supersede any mailbox load
    /// still in flight (see `generation`).
    public func setRows(_ newRows: [MailRow]) {
        generation += 1
        mayHaveMore = false
        assign(newRows)
    }

    public func loadSearchResults(messages refs: [MessageRef], accounts: Set<String>, now: Date = Date()) async {
        // The same rule as `load(_:)`: rows built in one mode never land after a switch to the other.
        // `searchRows` reads the mode before its first await, so it builds in this one.
        let mode = self.mode
        generation += 1
        let generation = self.generation
        let built = await searchRows(messages: refs, accounts: accounts, now: now)
        guard mode == self.mode, generation == self.generation else { return }
        mayHaveMore = false
        assign(built)
    }

    /// `accounts` has no default (GRE-205): see `userLabels(accounts:)` below for why one mattered.
    public func load(_ item: SidebarItem, accounts scope: Set<String>, now: Date = Date()) async {
        let loadStart = ContinuousClock.now
        // A user label is ONE account's label, so its mailbox reads only that account (within the
        // scope). Narrowed here, before anything is read, so the list query AND the chip names below
        // resolve against that account alone: another account's `Label_3` is a different label.
        let accounts = item.accounts(within: scope)
        // Read once, up front. A load that began in one mode and finishes after a switch must not assign
        // its rows over the new mode's.
        let mode = self.mode
        // The page and the generation are read before the first await too, for the same reason. The
        // limit this load asks for is the one `mayHaveMore` below is judged against.
        let limit = self.limit
        let carried = self.carried
        generation += 1
        let generation = self.generation
        // GRE-391 row chips: user-label name lookup + the membership to suppress (the current view,
        // Gmail-style — no "Inbox" chip while in the Inbox, no "Mercury" chip while in Mercury).
        let userLabels = await userLabels(accounts: accounts)
        let suppress: Set<String> = {
            switch item {
            case .systemLabel(let id, _): return [id]
            case .userLabel(let label): return [label.labelID]
            case .category: return ["INBOX"]   // categories are Inbox subsets
            case .allMail, .outbox: return []
            }
        }()

        // One row past the limit is asked for, so whether more exists is known rather than guessed
        // (review M3), then dropped. One row per summary in both modes, so this counts what the store
        // returned, BEFORE `assign` applies the filter.
        func page(_ limit: Int) async -> (rows: [MailRow], more: Bool) {
            var rows: [MailRow]
            let fetchStart = ContinuousClock.now
            var buildStart = fetchStart
            // Built OFF the main thread (All Mail, founder 2026-09-29): a page's rows are pure work over
            // what the store returned, and building 600 of them on the main thread was an 83 ms stall on
            // every reload, measured, felt as the list sticking mid-scroll. `build` in the timing line
            // is now wall time, not main-thread time.
            switch mode {
            case .conversations:
                let summaries = await threadSummaries(item, accounts: accounts, limit: limit + 1)
                buildStart = .now
                rows = await Task.detached(priority: .userInitiated) {
                    Self.makeRows(summaries, suppress: suppress, userLabels: userLabels, now: now)
                }.value
            case .messages:
                let summaries = await messageSummaries(item, accounts: accounts, limit: limit + 1)
                buildStart = .now
                rows = await Task.detached(priority: .userInitiated) {
                    Self.makeRows(summaries, suppress: suppress, userLabels: userLabels, now: now)
                }.value
            }
            PerfTrace.log.notice("""
                list \(PerfTrace.kind(item), privacy: .public) \(mode == .conversations ? "threads" : "messages", privacy: .public) \
                limit \(limit) rows \(rows.count): store \(PerfTrace.ms(fetchStart, buildStart)) ms, \
                build \(PerfTrace.ms(buildStart)) ms
                """)
            let more = rows.count > limit
            if more { rows.removeLast(rows.count - limit) }
            return (rows, more)
        }
        var (built, more) = await page(limit)
        // GRE-519 item 1: a reload of the SAME list whose previous last row is gone from a full page
        // had new mail push it off the end. Someone reading the bottom watched rows vanish until the
        // next page loaded. Load once more with room for what arrived, so the loaded span is kept.
        // Rows merely LEAVING keep the old last row on the page (the page backfills below it), so they
        // grow nothing. Only a sync that brings new mail pays the second read.
        //
        // Only once the user has PAGED (limit past one page; review 2026-09-28, L6): on the first page
        // nobody is at the bottom, since reaching it pages on, so rows falling off there are unseen, and
        // growing then only made `limit` creep up with every message all session.
        //
        // Arrivals are the new rows ranked ABOVE the last old row still on the page (L5). Below it are
        // backfill from further down, which is what the page does when rows leave, the old last row
        // included; counting those grew the list with no mail arriving.
        let key = PageKey(item: item, mode: mode, accounts: accounts)
        var grownLimit: Int?
        if more, limit > Self.pageSize, let previous = lastPage, previous.key == key,
           let oldLast = previous.ids.last, !built.contains(where: { $0.id == oldLast }) {
            let old = Set(previous.ids)
            let lastSurvivor = built.lastIndex { old.contains($0.id) } ?? -1
            let arrivals = built.prefix(lastSurvivor + 1).filter { !old.contains($0.id) }.count
            if arrivals > 0 {
                grownLimit = limit + arrivals
                (built, more) = await page(limit + arrivals)
            }
        }
        let pageIDs = built.map(\.id)
        // The carried rows the page does not reach, appended at the END: they came from further down
        // the same list, so they are older than everything on it and date order holds.
        let missing = carried.subtracting(built.map(\.id))
        if !missing.isEmpty {
            built += await carriedRows(missing, in: item, mode: mode, accounts: accounts,
                                       suppress: suppress, userLabels: userLabels, now: now)
        }
        await afterMailboxFetch?(item)
        guard mode == self.mode, generation == self.generation else { return }
        if let grownLimit { self.limit = max(self.limit, grownLimit) }
        if identityKey != key {
            identityKey = key
            listIdentity += 1
        }
        lastPage = (key, pageIDs)
        mayHaveMore = more
        let assignStart = ContinuousClock.now
        assign(built)
        PerfTrace.log.notice("""
            list \(PerfTrace.kind(item), privacy: .public) assigned \(self.rows.count) rows: \
            assign \(PerfTrace.ms(assignStart)) ms, whole load \(PerfTrace.ms(loadStart)) ms
            """)
        PerfTrace.mainFree(after: assignStart, "list \(PerfTrace.kind(item)) \(self.rows.count) rows")
    }

    /// The rows for carried targets, read by ref in `mode`, keeping only those the mailbox still holds.
    /// A target of the other kind (a thread in message mode) is skipped: the coordinator maps a mode
    /// switch's target before it carries it.
    private func carriedRows(_ targets: Set<MailTarget>, in item: SidebarItem, mode: ListMode,
                             accounts: Set<String>, suppress: Set<String>,
                             userLabels: [String: ChipLabel], now: Date) async -> [MailRow] {
        switch mode {
        case .conversations:
            let refs = targets.compactMap { t -> MessageRef? in
                if case .thread(let account, let id) = t { return MessageRef(accountId: account, id: id) }
                return nil
            }
            guard !refs.isEmpty else { return [] }
            // Described as the mailbox's own query describes it: in Trash by its trashed messages, else a
            // conversation wholly in Trash (opened from Spotlight or the command line) has no summary.
            var found = (try? await store.threadSummaries(refs: refs, accounts: accounts,
                                                          showingTrash: Self.isTrash(item))) ?? []
            // The Inbox asks its own query (GRE-528): the split is per account and per message, which
            // a row's label union cannot see. A failed read falls back to the label rule rather than
            // dropping the row the user is reading.
            if Self.isInbox(item), let held = try? await store.inboxHolds(
                threads: found.map { MessageRef(accountId: $0.accountId, id: $0.id) }, accounts: accounts) {
                found = found.filter { held.contains(MessageRef(accountId: $0.accountId, id: $0.id)) }
            } else {
                found = found.filter { Self.holds(item, labelIds: Set($0.labelIds)) }
            }
            return Self.makeRows(found, suppress: suppress, userLabels: userLabels, now: now)
        case .messages:
            let refs = targets.compactMap { t -> MessageRef? in
                if case .message(let account, let id) = t { return MessageRef(accountId: account, id: id) }
                return nil
            }
            guard !refs.isEmpty else { return [] }
            var found = (try? await store.messageSummaries(refs: refs, accounts: accounts)) ?? []
            if Self.isInbox(item), let held = try? await store.inboxHolds(
                messages: found.map { MessageRef(accountId: $0.accountId, id: $0.id) }, accounts: accounts) {
                found = found.filter { held.contains(MessageRef(accountId: $0.accountId, id: $0.id)) }
            } else {
                found = found.filter { Self.holds(item, labelIds: Set($0.labelIds)) }
            }
            return Self.makeRows(found, suppress: suppress, userLabels: userLabels, now: now)
        }
    }

    /// Whether a row with these labels belongs in `item`'s list: the store's mailbox rules restated on
    /// one row's labels, for rows read by ref rather than by the mailbox query.
    ///
    /// The Inbox does NOT use this for carried rows (GRE-528): `carriedRows` asks `inboxHolds`, the
    /// Inbox query itself, because a Categorized Inbox's per-account split is invisible here. The
    /// Primary tab excludes the four split categories as its query does; judged on a thread's label
    /// union, a thread whose messages sit in DIFFERENT categories is the one approximate case left.
    /// The Inbox mailbox, whose carried rows are judged by the Inbox query itself (GRE-528).
    private static func isInbox(_ item: SidebarItem) -> Bool {
        if case .systemLabel(let id, _) = item { return id == "INBOX" }
        return false
    }

    private static func isTrash(_ item: SidebarItem) -> Bool {
        if case .systemLabel(let id, _) = item { return id == "TRASH" }
        return false
    }

    nonisolated static func holds(_ item: SidebarItem, labelIds: Set<String>) -> Bool {
        let trashed = labelIds.contains("TRASH"), spam = labelIds.contains("SPAM")
        switch item {
        case .systemLabel(let id, _):
            if id == "TRASH" { return trashed }
            if id == "SPAM" { return spam && !trashed }
            return labelIds.contains(id) && !trashed && !spam
        case .userLabel(let label):
            return labelIds.contains(label.labelID) && !trashed && !spam
        case .allMail:
            return !trashed && !spam
        case .category(let category):
            guard labelIds.contains("INBOX"), !trashed, !spam else { return false }
            // Primary is the Inbox minus the four split categories, as `threadSummaries(inCategory:)`
            // says; it used to accept ANY Inbox row, so a conversation moved to Promotions stayed listed.
            guard category == .primary else { return labelIds.contains(category.labelID) }
            return MailCategory.splittable.allSatisfy { !labelIds.contains($0.labelID) }
        case .outbox:
            return false
        }
    }

    /// Which carried targets the coordinator can hand to `load` for a mode switch: the conversation of a
    /// message is `.thread`; a conversation's message is the newest of its messages that `item` holds.
    /// Read before the switch's reset clears anything, so the pane stays on the same mail (review I2).
    func target(for previous: MailTarget, threadID: String, in item: SidebarItem,
                mode newMode: ListMode) async -> MailTarget? {
        let account = previous.accountId
        switch newMode {
        case .conversations:
            return .thread(account: account, id: threadID)
        case .messages:
            let ids = ((try? await store.messages(inThread: threadID, accountId: account)) ?? []).map(\.id)
            guard !ids.isEmpty else { return nil }
            let found = (try? await store.messageSummaries(refs: ids.map { MessageRef(accountId: account, id: $0) },
                                                           accounts: [account])) ?? []
            return found.first { Self.holds(item, labelIds: Set($0.labelIds)) }
                .map { .message(account: $0.accountId, id: $0.id) }
        }
    }

    private func threadSummaries(_ item: SidebarItem, accounts: Set<String>, limit: Int) async -> [ThreadSummary] {
        switch item {
        case .systemLabel(let id, _) where id == "INBOX":
            // GRE-384: each account's own Categorized Inbox rule, applied inside the query.
            return (try? await store.threadSummariesInInbox(accounts: accounts, limit: limit)) ?? []
        case .systemLabel(let id, _):
            return (try? await store.threadSummaries(inLabel: id, accounts: accounts, limit: limit)) ?? []
        case .userLabel(let label):
            return (try? await store.threadSummaries(inLabel: label.labelID, accounts: accounts, limit: limit)) ?? []
        case .allMail:
            return (try? await store.threadSummariesAllMail(accounts: accounts, limit: limit)) ?? []
        case .category(let category):
            // GRE-384: only accounts that split this tab out; one that keeps it in its Inbox shows
            // that mail there. A narrowed account set handed to the query, not a filter on its rows.
            let split = (try? await store.inboxSplit()) ?? .unsplit
            return (try? await store.threadSummaries(inCategory: category,
                                                     accounts: split.accounts(showing: category, in: accounts),
                                                     limit: limit)) ?? []
        case .outbox:
            // Defensive: the coordinator routes `.outbox` to `OutboxModel` before this is
            // reached (see `MailboxCoordinator.select(item:)`), so this arm is never hit in
            // practice. Kept so the switch stays exhaustive.
            return []
        }
    }

    /// Reads each mailbox's first page and drops it, so its first visit this run finds the data in
    /// memory rather than on disk (Sent's first visit was 155 to 666 ms, then 57: responsiveness
    /// follow-up, 2026-12-04). Nothing on screen changes. Returns how many it read; stops when cancelled.
    @discardableResult
    func warm(_ items: [SidebarItem], accounts scope: Set<String>) async -> Int {
        var read = 0
        for item in items {
            guard !Task.isCancelled else { break }
            let start = ContinuousClock.now
            let accounts = item.accounts(within: scope)
            switch mode {
            case .conversations: _ = await threadSummaries(item, accounts: accounts, limit: Self.pageSize + 1)
            case .messages: _ = await messageSummaries(item, accounts: accounts, limit: Self.pageSize + 1)
            }
            read += 1
            PerfTrace.log.notice("warm \(PerfTrace.kind(item), privacy: .public): \(PerfTrace.ms(start)) ms")
        }
        return read
    }

    /// The same routing with threading off: one summary per message (GRE-448 §6.2).
    private func messageSummaries(_ item: SidebarItem, accounts: Set<String>, limit: Int) async -> [MessageSummary] {
        switch item {
        case .systemLabel(let id, _) where id == "INBOX":
            return (try? await store.messageSummariesInInbox(accounts: accounts, limit: limit)) ?? []
        case .systemLabel(let id, _):
            return (try? await store.messageSummaries(inLabel: id, accounts: accounts, limit: limit)) ?? []
        case .userLabel(let label):
            return (try? await store.messageSummaries(inLabel: label.labelID, accounts: accounts, limit: limit)) ?? []
        case .allMail:
            return (try? await store.messageSummariesAllMail(accounts: accounts, limit: limit)) ?? []
        case .category(let category):
            let split = (try? await store.inboxSplit()) ?? .unsplit
            return (try? await store.messageSummaries(inCategory: category,
                                                      accounts: split.accounts(showing: category, in: accounts),
                                                      limit: limit)) ?? []
        case .outbox:
            return []   // unreachable, as in `threadSummaries(_:)`
        }
    }

    /// User-label id -> what a chip needs, for GRE-391's membership chips.
    ///
    /// The colour rides along with the name rather than costing a second read: `allLabels()` already
    /// carries `bgColor`, which GRE-217 has been syncing since August and nothing drew (GRE-407).
    ///
    /// `accounts` has no default (GRE-205). This used to call `store.allLabels()` bare, which defaulted
    /// to the migrated account, so a second account's mail listed here would carry chips resolved
    /// against the FIRST account's label set: a colour or name mismatch, or a missing chip entirely for
    /// a label id the migrated account never had.
    ///
    /// **An id that means different labels in different accounts gets NO chip.** Gmail assigns user-label
    /// ids per mailbox, so with two accounts in scope `Label_3` can be "Travel" in one and "Receipts" in
    /// the other, and a summary row does not say which account it came from. Picking either would draw
    /// the other account's name on half the rows; a missing chip is honest where a wrong one is not.
    /// It only arises with more than one account in scope: a user-label mailbox is narrowed to its own
    /// account before this runs (`SidebarItem.accounts(within:)`), and so is a single-account scope.
    /// Drawing the chip there too needs the summaries to carry their account, which is a foundation
    /// change left for its own slice.
    private func userLabels(accounts: Set<String>) async -> [String: ChipLabel] {
        let byID = Dictionary(grouping: ((try? await store.allLabels(accounts: accounts)) ?? [])
            .filter { $0.type == "user" }, by: \.id)
        return byID.compactMapValues { labels in
            let chips = Set(labels.map { ChipLabel(name: $0.name, colorHex: $0.bgColor) })
            return chips.count == 1 ? chips.first : nil
        }
    }

    /// Shared summary -> row mapping. Extracted so search results render through the IDENTICAL path as
    /// every mailbox list: same treatment, same chips, same date formatting, no second implementation
    /// to drift.
    ///
    /// `nonisolated static` so a page can build its rows off the main thread: it reads nothing but its
    /// arguments.
    nonisolated static func makeRows(_ summaries: [ThreadSummary], suppress: Set<String>,
                                     userLabels: [String: ChipLabel], now: Date) -> [MailRow] {
        let dates = RelativeDate.Batch(now: now)   // one set of formatters for the whole build
        return summaries.map { s in
            let snippet = HTMLEntities.decode(s.snippet ?? "")
            // A code email is alone in its thread; only then are the thread's labels that message's.
            let found = s.messageCount == 1
                ? Self.loginCode(subject: s.subject, snippet: snippet, sender: s.participants.last,
                                 date: s.latestDate, labels: Set(s.labelIds), now: now)
                : nil
            return MailRow(id: .thread(account: s.accountId, id: s.id), threadID: s.id,
                    participants: s.participants.map(Self.person),
                    draftCount: s.draftCount,
                    subject: Self.subject(s.subject), snippet: snippet,
                    date: s.latestDate.map(dates.format) ?? "",
                    isUnread: s.unreadCount > 0, isStarred: s.labelIds.contains("STARRED"),
                    isInInbox: s.labelIds.contains("INBOX"),
                    chips: Self.chips(Set(s.labelIds), suppress: suppress, userLabels: userLabels),
                    messageCount: s.messageCount, hasAttachments: s.hasAttachments,
                    isInSpam: s.labelIds.contains("SPAM"),
                    isInTrash: s.labelIds.contains("TRASH"),
                    isImportant: s.labelIds.contains("IMPORTANT"),
                    loginCode: found?.0, loginCodeExpires: found?.1)
        }
    }

    /// One row per message (GRE-448 §7.1). Every flag and chip comes from that message's own labels, and
    /// `messageCount` is 1, so the row never shows the conversation count capsule.
    nonisolated static func makeRows(_ summaries: [MessageSummary], suppress: Set<String>,
                                     userLabels: [String: ChipLabel], now: Date) -> [MailRow] {
        let dates = RelativeDate.Batch(now: now)
        return summaries.map { s in
            let snippet = HTMLEntities.decode(s.snippet ?? "")
            let found = Self.loginCode(subject: s.subject, snippet: snippet, sender: s.sender,
                                       date: s.date, labels: s.labelIds, now: now)
            return MailRow(id: .message(account: s.accountId, id: s.id), threadID: s.threadId,
                    participants: [Self.person(s.sender ?? "")],
                    // A message row is one message, so it is a draft or it is not (GRE-448 §7.1).
                    draftCount: s.labelIds.contains("DRAFT") ? 1 : 0,
                    subject: Self.subject(s.subject), snippet: snippet,
                    date: s.date.map(dates.format) ?? "",
                    isUnread: s.labelIds.contains("UNREAD"), isStarred: s.labelIds.contains("STARRED"),
                    isInInbox: s.labelIds.contains("INBOX"),
                    chips: Self.chips(s.labelIds, suppress: suppress, userLabels: userLabels),
                    messageCount: 1, hasAttachments: s.hasAttachments,
                    isInSpam: s.labelIds.contains("SPAM"),
                    isInTrash: s.labelIds.contains("TRASH"),
                    isImportant: s.labelIds.contains("IMPORTANT"),
                    loginCode: found?.0, loginCodeExpires: found?.1)
        }
    }

    /// The row's sign-in code, from its subject and snippet only (GRE-571). One message's own text, never
    /// the list: nothing per row may scan the list.
    nonisolated private static func loginCode(subject: String?, snippet: String, sender: String?, date: Date?,
                                              labels: Set<String>, now: Date) -> (String, Date)? {
        guard let date else { return nil }
        let context = LoginCode.Context(subject: subject ?? "", snippet: snippet,
                                        senderAddress: DisplayName.address(sender ?? ""),
                                        receivedAt: date, labels: labels)
        guard let code = LoginCode.detect(context: context, text: "", links: [], now: now)?.code else { return nil }
        return (code, LoginCode.expires(context))
    }

    /// The soonest moment a shown row's sign-in code expires (GRE-571), so the idle tick knows the list
    /// changed though the store did not.
    var nextLoginCodeExpiry: Date? { rows.lazy.compactMap(\.loginCodeExpires).min() }

    /// A raw `From` header to the pair the row needs: the name it shows, and the address it compares
    /// against `selfAddress` to decide whether to show "me" (GRE-475). An empty header yields an empty
    /// pair rather than being dropped, so a thread whose sender did not sync still occupies its place.
    nonisolated private static func person(_ header: String) -> Person {
        Person(name: DisplayName.from(header), address: DisplayName.addressAsWritten(header))
    }

    nonisolated private static func subject(_ subject: String?) -> String {
        (subject?.isEmpty == false) ? subject! : "(no subject)"
    }

    /// GRE-391 membership chips: Inbox first, then user labels in label-id order, leaving out the
    /// mailbox being viewed.
    nonisolated private static func chips(_ labelIds: Set<String>, suppress: Set<String>,
                                          userLabels: [String: ChipLabel]) -> [RowChip] {
        var chips: [RowChip] = []
        if labelIds.contains("INBOX") && !suppress.contains("INBOX") {
            chips.append(RowChip(name: "Inbox", isSystem: true))
        }
        for lid in labelIds.sorted() where !suppress.contains(lid) {
            if let label = userLabels[lid] {
                chips.append(RowChip(name: label.name, isSystem: false, colorHex: label.colorHex))
            }
        }
        return chips
    }
}
