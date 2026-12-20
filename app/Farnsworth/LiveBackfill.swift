import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// `Backfilling` over one `SyncEngine` per pass, built from that account's own credentials, the way
/// `LiveSync` builds its engines.
struct LiveBackfill: Backfilling {
    let auth: AccountAuth
    let store: MailStore

    func pass(accountId: String,
              onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> BackfillPassResult {
        try await pass(accountId: accountId, onProgress: onProgress, onUpdating: { _ in })
    }

    func pass(accountId: String,
              onProgress: @escaping @Sendable (Int, Int) -> Void,
              onUpdating: @escaping @Sendable (Bool) -> Void) async throws -> BackfillPassResult {
        let oauth = await auth.oauth(for: accountId)
        let engine = SyncEngine(api: LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId),
                                store: store, accountId: accountId, listings: .shared)
        do {
            switch try await engine.backfillPass(onProgress: onProgress, onUpdating: onUpdating) {
            case .complete: return .complete
            case .incomplete(let fetched, let refused):
                LiveSync.log.info("backfill pass for \(accountId, privacy: .public) left messages unfetched (fetched \(fetched), refused \(refused) chunks)")
                return .incomplete(fetched: fetched, refused: refused)
            }
        } catch {
            LiveSync.log.error("backfill failed for \(accountId, privacy: .public): \(LogSummary.failure(error), privacy: .public); \(String(describing: error), privacy: .private)")
            throw error
        }
    }
}
