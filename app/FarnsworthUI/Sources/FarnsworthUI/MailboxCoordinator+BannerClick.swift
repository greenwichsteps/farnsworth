import Foundation
import MailStore

/// Opening what a clicked new-mail banner names (review 2026-12-18, 5 #2).
extension MailboxCoordinator {
    /// How long a click waits for a sync already running before it asks for one itself.
    private static let bannerWait: Duration = .seconds(30)

    /// The message, or failing that its account's Inbox. The click's ids are data, not facts: an account
    /// this Mac no longer has changes nothing, and a message that no sync brings (deleted, offline, the
    /// sign-in expired) falls back to the Inbox.
    ///
    /// A closed-app banner names mail the extension saw and this Mac has not synced, so a missing message
    /// waits for the sync the launch started, then asks for one more. Someone who opened something else
    /// during that wait, or clicked another banner (which cancels this task), is left where they are.
    public func openBanner(_ click: BannerClick) async {
        switch click {
        case .app:
            return
        case .inbox(let accountId):
            await openInbox(ofAccount: accountId)
        case .message(let ref):
            guard knownAccounts.contains(where: { $0.id == ref.accountId }) else { return }
            if await !holds(ref) {
                let mailbox = selection, open = selectedTarget
                await waitForRunningSync()
                if await !holds(ref) {
                    // Its own task: this one may be canceled by a later click, which must not cancel a sync.
                    await Task { await self.syncNow(reconcilingLabels: false) }.value
                }
                guard !Task.isCancelled, selection == mailbox,
                      selectedTarget == nil || selectedTarget == open else { return }
                guard await holds(ref) else {
                    await openInbox(ofAccount: ref.accountId)
                    return
                }
            }
            await openFromNotification(messageID: ref.id, accountId: ref.accountId)
        }
    }

    private func holds(_ ref: MessageRef) async -> Bool {
        (try? await store.message(id: ref.id, accountId: ref.accountId)) != nil
    }

    private func waitForRunningSync() async {
        let deadline = ContinuousClock.now + Self.bannerWait
        while isSyncing, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The account's own Inbox. The scope is left alone when it already shows just this account, so with one
    /// account nothing is saved. A paused account asks first (GRE-635), through `setScope`.
    private func openInbox(ofAccount accountId: String) async {
        guard knownAccounts.contains(where: { $0.id == accountId }) else { return }
        if scopedAccounts != [accountId] {
            await setScope(.account(accountId))
            guard scopedAccounts == [accountId] else { return }
        }
        await select(item: .systemLabel(id: "INBOX", name: "Inbox"))
    }
}
