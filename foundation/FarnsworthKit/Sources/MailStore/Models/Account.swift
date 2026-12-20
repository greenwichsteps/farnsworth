import Foundation
import GRDB

/// A Google account whose mail this store holds (GRE-205).
///
/// Every message, thread, label and queued mutation belongs to exactly one. Until this existed the
/// store held one account's mail implicitly, which was correct and is why the migration can simply
/// assign everything already on disk to a single row.
///
/// **One store, not one store per account.** Unified views are a requirement of the shape the founder
/// chose (see `evidence/2026-09-23-multi-account-ux.md`): mailboxes unify across the accounts in a
/// profile, and an optional All profile spans every account. A store per account would turn every one
/// of those into an N-way merge in Swift, throwing away the SQL thread aggregation that GRE-182 built
/// to make a 200k mailbox usable. With one store, a unified view is the absence of a predicate and a
/// separated view is the presence of one.
public struct Account: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "account"

    /// Opaque and stable, NOT the email address.
    ///
    /// The migration has no network, so it cannot learn the existing account's address; and an address
    /// is a poor key regardless, because Google lets one change. `email` is filled in once a sync
    /// knows it, and Gmail push (which identifies an account by `emailAddress`) resolves through that
    /// column rather than through this one.
    public var id: String
    /// Nil until a sync has resolved it. See `id`.
    public var email: String?
    /// The Google-side name of the account's owner. Written only through `setAccountEmail`'s optional
    /// parameter, which the sync path owns, and nothing passes it yet. NOT the user's own name for the
    /// account: that is `nickname`, kept apart so the sync can never overwrite it (GRE-384).
    public var displayName: String?
    public var addedAt: Date
    /// The order accounts appear in, so the sidebar is not at the mercy of insertion order.
    public var sortIndex: Int
    /// The user's own name for this account, the Account Added sheet's "Description" (GRE-384). Shown
    /// in place of the address in the sidebar's account picker and in Settings > Accounts. Nil means
    /// "use the address"; `normalizedNickname` is how a typed value becomes this.
    public var nickname: String?
    /// Whether this account's Inbox is split into Gmail's tabs (GRE-384). Off by default and off for
    /// every account that existed before the column did. Client-local presentation (A-001): the Gmail
    /// API does not expose the inbox type, so there is nothing server-side to mirror.
    public var categorizedInbox: Bool
    /// Comma-separated `MailCategory` raw values: the tabs split out of the Inbox while
    /// `categorizedInbox` is on. Text in the house style of `PendingMutation.addLabels`. Read and write
    /// it through `splitCategories`. Kept while the toggle is off, so turning it back on restores the
    /// choice.
    public var inboxCategories: String
    /// When the user confirmed the Account Added sheet (GRE-384). Nil means it is still owed; see
    /// `MailStore.accountsAwaitingSetup`.
    public var setupCompletedAt: Date?
    /// Comma-separated `GoogleService` raw values the user switched on (GRE-383). Client
    /// configuration (A-001). Read and write through `services`.
    public var enabledServices: String
    /// Space-separated scopes Google last reported granting, from the token reply's `scope` field.
    /// Empty until a sign-in or refresh reports it. Read through `grantedScopeSet`.
    public var grantedScopes: String

    /// The account every row already on disk belongs to.
    ///
    /// A fixed id rather than a generated one so the migration is deterministic and a fixture can name
    /// it. It is an ordinary account in every other respect: nothing special-cases it, and once a
    /// second account exists this one is not "the real" one.
    public static let migratedID = "primary"

    /// Every tab, which is what turning a Categorized Inbox on starts from (spec §6.2). The migration
    /// writes the same literal as its column default; `AccountSetupStoreTests` pins that they agree.
    public static let defaultInboxCategories = "social,promotions,updates,forums"

    public init(id: String, email: String? = nil, displayName: String? = nil,
                addedAt: Date = Date(), sortIndex: Int = 0,
                nickname: String? = nil, categorizedInbox: Bool = false,
                inboxCategories: String = Account.defaultInboxCategories,
                setupCompletedAt: Date? = nil,
                enabledServices: String = "", grantedScopes: String = "") {
        self.id = id; self.email = email; self.displayName = displayName
        self.addedAt = addedAt; self.sortIndex = sortIndex
        self.nickname = nickname; self.categorizedInbox = categorizedInbox
        self.inboxCategories = inboxCategories; self.setupCompletedAt = setupCompletedAt
        self.enabledServices = enabledServices; self.grantedScopes = grantedScopes
    }

    public var services: Set<GoogleService> {
        get { Set(enabledServices.split(separator: ",").compactMap { GoogleService(rawValue: String($0)) }) }
        set { enabledServices = GoogleService.allCases.filter(newValue.contains).map(\.rawValue).joined(separator: ",") }
    }

    public var grantedScopeSet: Set<String> {
        Set(grantedScopes.split(separator: " ").map(String.init))
    }

    /// The tabs split out of the Inbox while `categorizedInbox` is on. Never contains `.primary`: the
    /// setter drops it and orders the rest in Gmail's tab order, so the stored text is canonical.
    public var splitCategories: Set<MailCategory> {
        get {
            Set(inboxCategories.split(separator: ",").compactMap { MailCategory(rawValue: String($0)) })
                .subtracting([.primary])
        }
        set {
            inboxCategories = MailCategory.splittable.filter(newValue.contains)
                .map(\.rawValue).joined(separator: ",")
        }
    }

    /// The one caption for an account: its nickname, else its address, else its id.
    public var title: String { nickname ?? email ?? id }

    /// A typed Description, as stored. Trimmed; blank, or the address itself (ignoring case), means no
    /// nickname, so the field can be prefilled with the address without that default being stored and
    /// later masking an address change.
    public static func normalizedNickname(_ raw: String?, address: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if let address, trimmed.caseInsensitiveCompare(address) == .orderedSame { return nil }
        return trimmed
    }
}
