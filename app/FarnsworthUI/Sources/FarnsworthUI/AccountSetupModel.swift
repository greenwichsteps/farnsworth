import Foundation
import MailStore

/// One account's Description, Categorized Inbox and notification choices, as a draft the sheet edits
/// (GRE-384; notifications founder, 2026-09-29).
///
/// Serves the Account Added sheet (after every add, the first sign-in included) and the selected
/// account's controls in Settings > Accounts, which edit in place and save as they change (founder,
/// 2026-11-04). The draft and the store write are the same for both.
@MainActor
@Observable
public final class AccountSetupModel {
    public enum Purpose: Sendable, Equatable {
        /// The Account Added sheet: Continue only. Its defaults are the decline.
        case added
        /// Settings > Accounts, edited in place: each change saves through `saveEdits`.
        case editing
    }

    public let accountID: String
    /// The address; the id only before it resolves, which is never shown in practice because an
    /// account with no address is never offered the sheet (`MailStore.accountsAwaitingSetup`).
    public let address: String
    /// The Google-side name when something has recorded it. Nothing does yet (spec 6.4).
    public let name: String?
    public let purpose: Purpose
    /// Prefilled with the nickname, else the address. Saved through `Account.normalizedNickname`, so
    /// leaving the address here stores no nickname at all.
    public var nickname: String
    public var categorizedInbox: Bool
    /// Changed only through `setSplit`, which refuses `.primary`.
    public private(set) var splitCategories: Set<MailCategory>
    /// Which of this account's new mail notifies. Kept on this Mac (`NotificationDefaults`), not in the
    /// store: Gmail has no such setting, so it is not account data.
    public var notifications: NotificationSetting
    /// The choice last read or written, so only a change is written (see `save`). Moved on each write,
    /// or an inline edit back to the first value would compare equal and never be written.
    private var loadedNotifications: NotificationSetting
    /// The nickname as stored, so a switch to another account can tell an uncommitted Description.
    private var savedNickname: String?
    /// Set by a save asked for while one is in flight; the save in flight then writes again.
    private var saveAgain = false
    private let notificationDefaults: NotificationDefaults
    public private(set) var isSaving = false
    public private(set) var errorMessage: String?

    public init(account: Account, purpose: Purpose, notificationDefaults: NotificationDefaults = .standard) {
        let address = account.email ?? account.id
        self.accountID = account.id
        self.address = address
        self.name = account.displayName
        self.purpose = purpose
        self.nickname = account.nickname ?? address
        self.savedNickname = account.nickname
        self.categorizedInbox = account.categorizedInbox
        self.splitCategories = account.splitCategories
        self.notificationDefaults = notificationDefaults
        let notifications = notificationDefaults.setting(for: account.id)
        self.notifications = notifications
        self.loadedNotifications = notifications
    }

    public var title: String { purpose == .added ? "Account Added" : "Account Settings" }
    public var confirmTitle: String { purpose == .added ? "Continue" : "Done" }

    /// Primary is what remains of the Inbox, not a tab that can be split out, so it is ignored.
    public func setSplit(_ category: MailCategory, _ on: Bool) {
        guard category != .primary else { return }
        if on { splitCategories.insert(category) } else { splitCategories.remove(category) }
    }

    /// Writes the draft. True when it landed; on failure the sheet stays up and says why. A second
    /// press while a save is in flight does nothing.
    public func save(to store: MailStore, now: Date = Date()) async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.saveAccountSetup(id: accountID, nickname: nickname,
                                             categorizedInbox: categorizedInbox,
                                             splitCategories: splitCategories, completedAt: now)
            // Written only when changed, so confirming an untouched sheet records no choice and a
            // later change to the default still reaches this account.
            if notifications != loadedNotifications {
                notificationDefaults.set(notifications, for: accountID)
                loadedNotifications = notifications
            }
            savedNickname = Account.normalizedNickname(nickname, address: address)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

extension AccountSetupModel {
    /// The Description field differs from what is stored, by the store's own rule.
    public var nicknameChanged: Bool {
        Account.normalizedNickname(nickname, address: address) != savedNickname
    }

    /// The field as the store will keep it: trimmed, and the address when it means "no nickname".
    public func normalizeNickname() {
        nickname = Account.normalizedNickname(nickname, address: address) ?? address
    }

    /// An inline edit's save. Unlike `save`, a call while a save is in flight is not dropped: the save
    /// in flight writes again once it lands, so the store ends with the latest draft.
    public func saveEdits(to store: MailStore, now: Date = Date()) async -> Bool {
        if isSaving { saveAgain = true; return true }
        var ok: Bool
        repeat {
            saveAgain = false
            ok = await save(to: store, now: now)
        } while ok && saveAgain
        return ok
    }
}

/// Identified by ACCOUNT (GRE-384 final review M3), because `RootView` presents the mailbox's sheet
/// with `.sheet(item:)`. Continue on one account then offers the next, and a change of identity is
/// what makes SwiftUI dismiss the one sheet and present the other. The earlier
/// `.sheet(isPresented:)` saw that handoff as false-then-true on one modifier, which can drop the
/// re-present and leave `accountSetup` set with no sheet on screen, so `isModalPresented` held every
/// menu accelerator dead.
extension AccountSetupModel: Identifiable {
    public nonisolated var id: String { accountID }
}
