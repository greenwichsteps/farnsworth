// GRE-284 step 2: code compiled into BOTH the app and the notification service extension.
// It adapts GmailAPI to the small FarnsworthUI-side shapes the push code takes, since the
// FarnsworthUI package depends on MailStore only. `livePeekAPI` is how the extension fetches a
// push's message headers (the history walk and the metadata call).

import FarnsworthUI
import GmailAPI
import UserNotifications

/// `PushState`'s store: the shared keychain group, beside the refresh tokens and, like them, readable after first unlock (a locked Mac's extension needs it).
struct SharedPushStore: PushSecretStore {
    func get(_ account: String) -> String? { KeychainStore.sharedState.get(account) }
    @discardableResult func set(_ value: String, account: String) -> Bool {
        KeychainStore.sharedState.set(value, account: account)
    }
    func delete(_ account: String) { KeychainStore.sharedState.delete(account) }
    func listAccounts(withPrefix prefix: String) -> [String]? { KeychainStore.sharedState.listAccounts(withPrefix: prefix) }
}

extension NewMailSound.Choice {
    /// The chosen new-mail sound (GRE-552), for the app's banners and the extension's. A named one is asked
    /// for by its system file name; macOS documents only the app's own bundle for this, so whether it finds
    /// /System/Library/Sounds is confirmed live (it falls back to the default sound if not).
    var notificationSound: UNNotificationSound? {
        switch self {
        case .none: nil
        case .systemDefault: .default
        case .named(let name): UNNotificationSound(named: UNNotificationSoundName("\(name).aiff"))
        }
    }
}

/// The two Gmail calls a peek makes, for one account, over that account's silent token: the
/// extension never opens a browser or prompts. `history.list` from the cursor, and
/// `messages.get?format=metadata` for From and Subject only (never a body).
func livePeekAPI(_ ref: PushAccountRef) -> PeekAPI {
    let oauth = GoogleOAuth(accountID: ref.accountID, legacyAccountID: ref.legacyAccountID)
    // About 30 s in all: a Gmail "Retry after" past a few seconds is a placeholder, not a wait.
    let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: ref.accountID,
                           retryBudget: peekRetryBudget)
    return PeekAPI(
        addedSince: { cursor in
            do {
                let (records, newHistoryId) = try await api.history(startHistoryId: cursor, addedOnly: true)
                let added = records.flatMap { ($0.messagesAdded ?? []).map(\.message.id) }
                return (added, newHistoryId)
            } catch GmailError.historyTooOld {
                throw PeekFetchError.historyExpired
            } catch let error where isSignInFailure(error) {
                throw tokenStoreLocked(ref) ? PeekFetchError.locked : PeekFetchError.signInExpired
            } catch {
                throw tokenStoreLocked(ref) ? PeekFetchError.locked : PeekFetchError.other
            }
        },
        message: { id in
            do {
                let meta = try await api.messageHeaders(id: id, headers: ["From", "Subject"])
                let headers = meta.payload?.headers ?? []
                func header(_ name: String) -> String? {
                    headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
                }
                return PeekMessage(id: meta.id, labelIds: meta.labelIds ?? [], from: header("From"),
                                   subject: header("Subject"), internalDate: meta.internalDate.flatMap { Int64($0) })
            } catch GmailError.http(let status, _) where status == 404 {
                // Deleted before the peek reached it: no labels, so it never qualifies.
                return PeekMessage(id: id, labelIds: [], from: nil, subject: nil, internalDate: nil)
            } catch let error where isSignInFailure(error) {
                throw PeekFetchError.signInExpired
            } catch {
                throw PeekFetchError.other
            }
        },
        // The same topic and labels the app armed (founder, 2026-12-17): a Mac closed a week keeps its pushes.
        rewatch: { labels in
            let watch = try await api.watch(topicName: PushRegistrar.topicName, labelIds: labels)
            guard let expiresAt = Int64(watch.expiration) else { throw PeekFetchError.other }
            return expiresAt
        })
}

/// Seconds a peek's Gmail client may wait between retries, in all.
let peekRetryBudget: Double = 5

/// This ref's own token item cannot be read because the Mac has not been unlocked since boot (an
/// after-first-unlock item answers `errSecInteractionNotAllowed` until then; so does a token an
/// older build wrote WhenUnlocked, on a locked Mac, until a launch moves it). Probed by the item's
/// name, never by a listing. Asked only after a failure.
private func tokenStoreLocked(_ ref: PushAccountRef) -> Bool {
    let account = Keychain.refreshTokenAccount(forAccountID: ref.accountID, legacyID: ref.legacyAccountID)
    return KeychainStore.shared.probe(account) == .locked
}

/// No usable sign-in: the token could not be refreshed, or Gmail refused the one sent (401).
private func isSignInFailure(_ error: any Error) -> Bool {
    if error is SignInExpired { return true }
    if case GmailError.http(let status, _) = error, status == 401 { return true }
    return false
}
