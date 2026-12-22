#if DEBUG
import AppKit
import Foundation
import FarnsworthUI
import MailStore

/// Opens the real app on `ShowcaseMailbox`'s sample mail for the marketing site's window screenshots
/// (www/site-redesign-design.md, 2026-11-23). DEBUG builds only, and only with the launch argument
/// `-FarnsworthShowcase <absolute directory>`: a Release build does not contain this file, and a normal
/// launch never reads it.
///
/// What it does NOT touch, by construction: the real store (it opens `mail.sqlite` in the given
/// directory instead of Application Support), the Keychain and Google (no `AccountAuth`, no `Live*`
/// service is built), and Spotlight (no indexer, so sample mail never reaches the system index).
enum ShowcaseLaunch {
    static let argument = "-FarnsworthShowcase"

    static var directory: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: argument), i + 1 < args.count, args[i + 1].hasPrefix("/") else { return nil }
        let dir = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        // Never the real store's directory (final review, 2026-11-23). Refused rather than ignored, so the
        // launch fails loudly instead of quietly opening real mail.
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: false) else { return nil }
        guard ShowcaseMailbox.isSafeDirectory(dir, realStoreDirectory: support.appendingPathComponent("Farnsworth")) else {
            fatalError("-FarnsworthShowcase must not point at the real Farnsworth store: \(dir.path)")
        }
        return dir
    }

    /// Optional arguments for a particular shot, so a capture needs no clicks or keystrokes on the screen:
    /// `-FarnsworthShowcaseOpen <message id>` opens that conversation, `-FarnsworthShowcaseSearch <query>`
    /// runs a search, `-FarnsworthShowcaseSize <w>x<h>` sizes the main window in points,
    /// `-FarnsworthShowcaseColors showcase-personal=blue,showcase-work=orange` gives the sample accounts
    /// colors, and `-FarnsworthShowcasePause showcase-work` pauses an account as a Focus would
    /// (`ShowcaseStaging`; www/site-refresh-design.md). `-FarnsworthShowcaseChoose showcase-work` chooses
    /// that account in the account menu: paused, it raises "Show it anyway?".
    static func value(after flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// Light mode always (the site's shots are light), then the requested conversation or search once
    /// the mailbox is ready.
    @MainActor static func stage(_ model: SessionModel) async {
        NSApp.appearance = NSAppearance(named: .aqua)
        for _ in 0..<200 {
            if case .ready(let coordinator) = model.phase {
                if let colors = value(after: "-FarnsworthShowcaseColors") {
                    for (account, color) in ShowcaseStaging.colors(colors) { AccountColors.shared.set(color, for: account) }
                }
                // What the Focus filter does: record the pause, then tell the mailbox. Always written, so a
                // launch without the argument clears a pause an earlier shot staged (final review,
                // 2026-12-18); the copy's own defaults domain keeps it off the real app's.
                FocusPauseDefaults.standard.save(ShowcaseStaging.pause(value(after: "-FarnsworthShowcasePause") ?? ""))
                await coordinator.focusChanged()
                if let size = value(after: "-FarnsworthShowcaseSize")?.split(separator: "x").compactMap({ Double($0) }),
                   size.count == 2, let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
                    window.setFrame(NSRect(x: 80, y: 80, width: size[0], height: size[1]), display: true)
                }
                // Choosing a paused account in the sidebar's account menu, which asks "Show it anyway?".
                if let id = value(after: "-FarnsworthShowcaseChoose"), ShowcaseMailbox.accountIDs.contains(id) {
                    await coordinator.setScope(.account(id))
                }
                if let id = value(after: "-FarnsworthShowcaseOpen") {
                    for account in ShowcaseMailbox.accountIDs {
                        await coordinator.openFromNotification(messageID: id, accountId: account)
                    }
                }
                if let query = value(after: "-FarnsworthShowcaseSearch") {
                    coordinator.updateSearchQuery(query)   // what the field shows
                    await coordinator.submitSearch(query)
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The sample store, seeded on first use (seeding is idempotent, so a reopen just refreshes dates).
    @MainActor static func store(at dir: URL) async throws -> MailStore {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // No keychain here (sample mail only): a key for this process; anything an earlier run left
        // queued is refused and dropped, which sample mail can afford.
        let store = try MailStoreRegistry.store(at: dir.appendingPathComponent("mail.sqlite"),
                                                queue: { .ephemeral() })
        try await ShowcaseMailbox.seed(into: store)
        return store
    }
}

/// Search over the sample store's own local index; no Gmail.
struct ShowcaseSearch: Searching {
    let store: MailStore
    func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
        let found = try await store.searchLocal(query, accounts: accounts)
        return SearchOutcome(messages: found.map { MessageRef(accountId: $0.accountId, id: $0.id) })
    }
}

/// Each sample account's own address as its one From address, as Gmail lists an account with no
/// aliases. Without it the compose window's From menu was empty, so it could not show the account
/// dots (GRE-742). Read from the sample store, so it follows the script's accounts.
struct ShowcaseSendAs: SendAsListing {
    let store: MailStore
    func addresses(accountId: String) async throws -> [SendAsIdentity] {
        guard let account = try await store.accounts().first(where: { $0.id == accountId }),
              let email = account.email else { return [] }
        return [SendAsIdentity(email: email, displayName: account.displayName, signatureHTML: nil,
                               isPrimary: true, isVerified: true, isDefault: true)]
    }
}

/// Every sample account counts as signed in; nothing can start a real sign-in.
struct ShowcaseAuth: Authenticating {
    struct NoSignIn: Error {}
    func hasSilentCredentials(accountID: String) async -> Bool { true }
    func signInInteractively(services: Set<GoogleService>) async throws { throw NoSignIn() }
}
#endif
