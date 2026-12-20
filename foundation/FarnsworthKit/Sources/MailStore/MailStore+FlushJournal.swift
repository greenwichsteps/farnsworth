import Foundation
import Synchronization

/// Which messages had a queued change leave the queue (sent, or refused and reverted), and when, per
/// account, until a delta has fetched them again (review 1-sync-store #4 and #5). In memory: a quit
/// loses it, which costs only the refetch it would have bought.
///
/// Why it exists. While a change is queued, a sync ingest leaves the message's labels alone, so any
/// change made elsewhere meanwhile is skipped, and Gmail writes no history for a change that turned
/// out to be a no-op there, so no later delta would bring it back. And a delta whose fetch started
/// before a change was queued and sent would write the older labels over it. So a delta fetches every
/// message noted here, and leaves alone the labels of any noted at or after it began.
final class FlushJournal: Sendable {
    private let entries = Mutex<[String: [String: Date]]>([:])

    func note(_ ids: [String], accountId: String, at date: Date) {
        guard !ids.isEmpty else { return }
        entries.withLock { all in for id in ids { all[accountId, default: [:]][id] = date } }
    }

    func noted(accountId: String) -> Set<String> {
        entries.withLock { Set(($0[accountId] ?? [:]).keys) }
    }

    func noted(accountId: String, since date: Date) -> Set<String> {
        entries.withLock { Set(($0[accountId] ?? [:]).filter { $0.value >= date }.keys) }
    }

    func forget(accountId: String, notedBefore date: Date) {
        entries.withLock { all in all[accountId] = all[accountId]?.filter { $0.value >= date } }
    }
}

extension MailStore {
    /// Note that these messages' queued changes have left the queue (`MutationFlusher`).
    public func noteFlushed(_ messageIDs: [String], accountId: String, at date: Date = Date()) {
        flushJournal.note(messageIDs, accountId: accountId, at: date)
    }

    /// Every message noted for the account and not yet forgotten: the next delta fetches them.
    public func flushedMessageIDs(accountId: String) -> Set<String> {
        flushJournal.noted(accountId: accountId)
    }

    /// Forget what was noted before `date`, once a delta that began at `date` has fetched it.
    public func forgetFlushed(accountId: String, notedBefore date: Date) {
        flushJournal.forget(accountId: accountId, notedBefore: date)
    }
}
