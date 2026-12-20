import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// `ContactsRefreshing` over one `ContactsSync` per refresh, built from that account's own silent
/// credentials, the way `LiveBackfill` builds its engines (GRE-381). A source that failed is logged
/// and retried next cycle; the user is never told. When every source failed the refresh throws
/// (`refreshOrThrow`), so the loop retries it in 15 minutes and leaves the photos alone.
struct LiveContactsRefresh: ContactsRefreshing {
    let auth: AccountAuth
    let store: MailStore

    func refresh(accountId: String) async throws {
        let oauth = await auth.oauth(for: accountId)
        let sync = ContactsSync(store: store,
                                api: LivePeopleAPI(tokenProvider: SilentTokenProvider(oauth: oauth)))
        do {
            log(try await sync.refreshOrThrow(accountId: accountId).failures, accountId)
        } catch let failed as ContactsSync.EverySourceFailed {
            log(failed.failures, accountId)
            throw failed
        }
    }

    private func log(_ failures: [String: String], _ accountId: String) {
        // `reason` is ContactsSync.describe: a status or type name, never a body, so it is public.
        for (source, reason) in failures.sorted(by: { $0.key < $1.key }) {
            LiveSync.log.error("contacts \(source, privacy: .public) failed for \(accountId, privacy: .public): \(reason, privacy: .public)")
        }
    }
}
