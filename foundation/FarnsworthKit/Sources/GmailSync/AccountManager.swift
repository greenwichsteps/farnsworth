import Foundation
import GmailAPI
import MailStore

/// Adding a Google account to the store, and the one guard that makes it safe (GRE-205).
///
/// Synchronous and unqueued, like `LabelManager`: there is nothing to retry offline, because the
/// thing being recorded is a sign-in that just succeeded.
///
/// **The account id is opaque, so nothing except the ADDRESS can tell two sign-ins apart.** A user
/// who adds the same mailbox twice would otherwise get two account rows over one Gmail account:
/// every message ingested twice under two owners, every mailbox showing each conversation twice, two
/// sync cursors fighting over the same history id, and a triage action queued against whichever copy
/// the user happened to click. Nothing downstream can detect that, because from the store's side two
/// accounts holding identical mail is indistinguishable from two people who were cc'd on everything.
/// This is the only place it can be caught.
public struct AccountManager: Sendable {
    private let store: MailStore
    public init(store: MailStore) { self.store = store }

    /// What adopting a freshly signed-in account did, and what the sign-in turned out to be.
    ///
    /// A struct rather than a bare enum for two reasons, both of them defects this shape removes.
    /// `signedInAs` is carried rather than read back off a row, because a row's stored spelling can
    /// differ in case from what Gmail just returned (the compare below is case-insensitive) and
    /// because the refusals have no row holding it at all. And `mustForgetCredentials` gives the
    /// caller ONE thing to check: the alternative is remembering which cases mean "throw the token
    /// away", which is exactly the kind of per-case rule a caller gets wrong once and never notices.
    public struct Adoption: Sendable, Equatable {
        /// The address this sign-in actually turned out to be, exactly as Gmail returned it.
        public let signedInAs: String
        public let outcome: Outcome

        public enum Outcome: Sendable, Equatable {
            /// A new row.
            case added(Account)
            /// The id already existed and its address was resolved, or re-confirmed unchanged. This
            /// is how the account the migration created learns its own address.
            case updated(Account)
            /// A DIFFERENT account already holds this mailbox. Nothing was written.
            case alreadyPresent(Account)
            /// This account already knew a DIFFERENT address, so the sign-in landed on the wrong
            /// mailbox. Nothing was written. `knownAddress` is carried rather than read back off the
            /// account, because it is non-nil exactly when this case is produced and a caller reading
            /// `account.email` would need a fallback that can never happen — the kind of dead branch
            /// that later gets "simplified" into the reachable one.
            case mailboxChanged(Account, knownAddress: String)
        }

        /// True when nothing was written and the credentials just obtained must be discarded.
        ///
        /// They are already in the Keychain under `accountID`'s entry, filed against a mailbox that
        /// is not this account's. Leaving them there means the next silent refresh signs this account
        /// in as someone else, and every sync after it ingests the wrong mailbox's mail under this
        /// account's id — which nothing downstream can detect or undo.
        public var mustForgetCredentials: Bool {
            switch outcome {
            case .added, .updated: return false
            case .alreadyPresent, .mailboxChanged: return true
            }
        }

        /// The account this outcome is about: the row written, the row that already holds the
        /// mailbox, or the row a wrong sign-in was expected to be.
        public var account: Account {
            switch outcome {
            case .added(let a), .updated(let a), .alreadyPresent(let a), .mailboxChanged(let a, _):
                return a
            }
        }
    }

    public enum AccountError: Error, LocalizedError, Equatable {
        /// Some existing account's address is unknown, so a mailbox being ADDED cannot be compared
        /// against it. Refusing is the safe direction: see the type's own note on what a duplicate
        /// costs, and note that it is silent and unrecoverable once the mail is ingested. Only
        /// adding a new account can hit this; resolving an existing account's address never does.
        case addressesUnresolved([String])
        /// A sign-in landed on a mailbox that is not the account being signed in, and that mailbox is
        /// not one this app has.
        case signedInAsAnotherMailbox(expected: String, signedInAs: String)
        /// A sign-in landed on a mailbox this app ALREADY has open as a different account.
        case mailboxAlreadyOpen(signedInAs: String)
        /// Google's consent screen came back without every Gmail box ticked (GRE-383). They start unticked.
        case gmailAccessNotGranted

        public var errorDescription: String? {
            // Every message names the addresses. The whole failure is that the wrong row was picked
            // in Google's account chooser, and a message that does not say which is which leaves the
            // user with no way to tell what went wrong.
            switch self {
            case .addressesUnresolved:
                return "Farnsworth could not check whether this mailbox is already open, because it"
                    + " has not been able to reach one of your other accounts. Sign in to that"
                    + " account, or remove it, and then try again."
            case .signedInAsAnotherMailbox(let expected, let signedInAs):
                return "This account is \(expected), but you signed in as \(signedInAs)."
                    + " Farnsworth has not changed anything. Try again and choose \(expected)."
            case .mailboxAlreadyOpen(let signedInAs):
                return "You signed in as \(signedInAs), which Farnsworth already has open as a"
                    + " different account. Try again and choose the account you meant to add."
            case .gmailAccessNotGranted:
                return "Farnsworth needs access to your Gmail to work. Sign in again"
                    + " and tick every Gmail box on Google's page."
            }
        }
    }

    /// Whether a sign-in's grant says Gmail access was refused (GRE-383). Asked BEFORE the mailbox is
    /// confirmed, so the user hears why rather than seeing Gmail's 403 when the check reads their
    /// profile. True only when Google said what it granted and Gmail is not all of it: nil means the
    /// reply did not say, which is not a refusal.
    public static func refusesGmail(_ granted: [String]?) -> Bool {
        guard let granted else { return false }
        return !AccountServices.grantsGmail(Set(granted))
    }

    /// What a completed Connect's grant means (GRE-383). Gmail missing: refuse, write nothing (the
    /// caller discards the credentials). Otherwise record the grant and switch on `enabling` in
    /// addition to what was on: Connect asks for one or two services and leaves the rest alone. A
    /// full sign-in uses `recordSignIn`, which sets the services instead. A service Google refused stays switched on and reads as not granted
    /// (`AccountServices.isUsable`), so Settings can say so. A nil `granted` (the reply did not say)
    /// records no grant and refuses nothing, and `enabling` still switches on.
    public func recordGrant(accountID: String, granted: [String]?, enabling: Set<GoogleService>) async throws {
        if Self.refusesGmail(granted) { throw AccountError.gmailAccessNotGranted }
        if let granted { try await store.setGrantedScopes(id: accountID, granted) }
        let current = try await store.account(id: accountID)?.services ?? []
        try await store.setEnabledServices(id: accountID, current.union(enabling))
    }

    /// What a completed full sign-in (onboarding, Add Account) means. The same refusal and grant as
    /// `recordGrant`, but the services become exactly `chosen`: the screen before Google showed every
    /// switch, seeded from the account's own (`AccountServices.initialChoices`), so a service left off
    /// there is off. Adding to what was on instead turned a service the user had switched off back on,
    /// and kept on one switched off there, reading "not granted". Choosing also answers the Connect
    /// banner, so a sign-in with both off is not asked again (`MailStore.setServicesChosen`).
    public func recordSignIn(accountID: String, granted: [String]?, chosen: Set<GoogleService>) async throws {
        if Self.refusesGmail(granted) { throw AccountError.gmailAccessNotGranted }
        if let granted { try await store.setGrantedScopes(id: accountID, granted) }
        try await store.setServicesChosen(id: accountID, chosen, at: Date())
    }

    /// The id Add Account signs its mailbox in under, or nil for a new one (review 4-accounts-signin
    /// #3): the migration's placeholder when it is the store's only row, so an add before any sign-in
    /// is the first sign-in. A new id there was refused by `adopt`'s unresolved-address guard, after
    /// the whole trip through Google.
    public func idForNewAccount() async throws -> String? {
        let all = try await store.accounts()
        guard all.count == 1, let only = all.first, only.id == Account.migratedID,
              try await store.placeholderAccountIDs().contains(only.id) else { return nil }
        return only.id
    }

    /// Gmail's scopes plus the account's switched-on services: what any full sign-in for this account
    /// asks for, so signing in again never drops a service (Review Focus 3).
    public func scopesForSignIn(accountID: String) async throws -> [String] {
        AccountServices.requestedScopes(try await store.account(id: accountID)?.services ?? [])
    }

    /// Record the account whose credentials `api` carries.
    ///
    /// `api` MUST be built from the credentials just obtained for `accountID` and nothing else: the
    /// whole method turns on `selfAddress()` describing that sign-in. Handing it a shared, primary
    /// account api would compare the new mailbox against itself and report it as already present.
    public func adopt(accountID: String, api: any GmailAPIClient) async throws -> Adoption {
        let address = try await api.selfAddress()
        // Fetched, scanned and compared in Swift rather than asked of SQLite. A person has a handful
        // of accounts; a WHERE clause here would be an index-less scan of five rows dressed up as a
        // query, and the normalisation below has to happen in Swift regardless.
        let existing = try await store.accounts()
        func adoption(_ outcome: Adoption.Outcome) -> Adoption {
            Adoption(signedInAs: address, outcome: outcome)
        }

        // Applies whether or not `accountID` is new, because signing an EXISTING account back in can
        // land on the wrong Google account just as easily: the chooser is the user's, not ours.
        if let duplicate = existing.first(where: { $0.id != accountID && Self.sameMailbox($0.email, address) }) {
            return adoption(.alreadyPresent(duplicate))
        }

        if var current = existing.first(where: { $0.id == accountID }) {
            // **The row's own address is a check, not just a value to overwrite.** A row that already
            // knows an address owns that mailbox's mail, its sync cursor and its queued triage, so
            // writing a different address here does not rename an account — it records, as fact, that
            // one mailbox's data belongs to another. The duplicate scan above cannot catch it,
            // because the mailbox just signed into is not yet a row at all. Nothing downstream can
            // detect it afterwards, which is the same reason the duplicate guard exists.
            //
            // **Known trade, deliberately not solved here:** Google lets an address change, and
            // `Account`'s own doc says so — a Workspace admin renaming the primary address turns
            // every later sign-in into a permanent refusal with no in-app way to say "this is still
            // the same account". Refusing is the right default, because the alternative is accepting
            // the one input that distinguishes a rename from a wrong mailbox being indistinguishable
            // from it. Recovery today means deleting the store, which also discards queued mutations,
            // so a "this account changed address" confirmation belongs in the Accounts pane.
            if let known = current.email, !Self.sameMailbox(known, address) {
                return adoption(.mailboxChanged(current, knownAddress: known))
            }
            // `setAccountEmail`, not an upsert: the address is the only field a sign-in may write, and
            // a full upsert from here would reset `addedAt` and `sortIndex`, which are the user's.
            try await store.setAccountEmail(id: accountID, email: address)
            current.email = address
            return adoption(.updated(current))
        }

        // Only a NEW row can duplicate a mailbox, so only a new row waits on the blind spot above
        // being empty. An id that already exists owns its mail either way, and blocking it here would
        // stop an account resolving its OWN address whenever a sibling account's credentials were
        // broken — which is exactly the launch path, and would be a spreading failure rather than a
        // contained one.
        let unresolved = existing.filter { $0.email == nil }
        guard unresolved.isEmpty else { throw AccountError.addressesUnresolved(unresolved.map(\.id)) }

        // `sortIndex` is the user's ordering, so a new account goes last rather than into a gap.
        let next = (existing.map(\.sortIndex).max() ?? -1) + 1
        let account = Account(id: accountID, email: address, sortIndex: next)
        try await store.upsertAccount(account)
        return adoption(.added(account))
    }

    /// The sign-in half of the guard: adopt, and discard the credentials unless the outcome is clean.
    ///
    /// **It lives here rather than in the app target because the app target has no test bundle.** The
    /// first version of this rule was written in `LiveAuth`, where nothing in either suite could see
    /// it, and it shipped asserting a mitigation that did not exist — the token was kept when the
    /// CHECK failed, on the reasoning that the check would run again next time, when the retry path
    /// does not come back through it. A rule no test can reach is a rule that gets to be wrong.
    ///
    /// `forgetCredentials` is a closure because `GmailSync` cannot see the Keychain and should not:
    /// the caller owns where a token lives, and this owns when it stops being one worth keeping.
    public func confirmSignedIn(accountID: String,
                                api: any GmailAPIClient,
                                forgetCredentials: () async -> Void) async throws {
        _ = try await confirmWelcomeSignIn(accountID: accountID, api: api, isSignedOut: { _ in false },
                                           forgetCredentials: forgetCredentials)
    }

    /// `confirmSignedIn` for the welcome screen, which always signs in under one id
    /// (`Account.migratedID`), and returns the account the sign-in belongs to (review
    /// 4-accounts-signin #1). When that id has no mailbox of its own (its account was removed, or it is
    /// the migration's placeholder) and the mailbox chosen is another account's that `isSignedOut`,
    /// this is that account signing back in: its id is returned and the credentials are kept, for the
    /// caller to hand to it (`GoogleOAuth.handOver`). Otherwise exactly `confirmSignedIn`, returning
    /// `accountID`. It used to refuse that case as "already open as a different account", and with
    /// every account signed out the welcome screen was then the only way in, so it had no way in.
    public func confirmWelcomeSignIn(accountID: String,
                                     api: any GmailAPIClient,
                                     isSignedOut: (String) async -> Bool,
                                     forgetCredentials: () async -> Void) async throws -> String {
        let adoption: Adoption
        do {
            adoption = try await adopt(accountID: accountID, api: api)
        } catch {
            // A token we could not verify is treated as one we verified and rejected. Nothing else
            // will ever check it, and the cost of being wrong in this direction is one more trip
            // through the browser for a user who is already in front of it.
            await forgetCredentials()
            throw error
        }
        if case .alreadyPresent(let owner) = adoption.outcome,
           (try await store.account(id: accountID))?.email == nil,
           await isSignedOut(owner.id) {
            return owner.id
        }
        guard adoption.mustForgetCredentials else { return accountID }
        await forgetCredentials()
        switch adoption.outcome {
        case .alreadyPresent:
            throw AccountError.mailboxAlreadyOpen(signedInAs: adoption.signedInAs)
        case .mailboxChanged(_, let knownAddress):
            throw AccountError.signedInAsAnotherMailbox(expected: knownAddress,
                                                        signedInAs: adoption.signedInAs)
        case .added, .updated:
            return accountID   // `mustForgetCredentials` is false for both, so this is unreachable by construction
        }
    }

    /// Signing in AGAIN to an existing account whose sign-in expired (founder, 2026-09-29): does the
    /// mailbox the new sign-in opens belong to this account? Asked BEFORE the new tokens are stored
    /// (`GoogleOAuth.reauthorize(confirm:)`), so a wrong pick in Google's chooser changes nothing.
    ///
    /// Throws `.signedInAsAnotherMailbox` when the account's known address differs. An account whose
    /// address was never resolved cannot be compared, and refusing would leave it with no way back, so
    /// it is accepted unless the address is ANOTHER account's (`.mailboxAlreadyOpen`): filing one
    /// mailbox's token under a second account is the merge this type exists to prevent.
    public func confirmSameMailbox(accountID: String, signedInAs address: String) async throws {
        let all = try await store.accounts()
        if let known = all.first(where: { $0.id == accountID })?.email {
            guard Self.sameMailbox(known, address) else {
                throw AccountError.signedInAsAnotherMailbox(expected: known, signedInAs: address)
            }
            return
        }
        if all.contains(where: { $0.id != accountID && Self.sameMailbox($0.email, address) }) {
            throw AccountError.mailboxAlreadyOpen(signedInAs: address)
        }
    }

    /// Case-insensitively, and by nothing else.
    ///
    /// Gmail's own `emailAddress` from `/profile` is canonical and is what both sides of this
    /// comparison are, so two sign-ins to one account return the identical string and case is the
    /// only variation worth absorbing. Deliberately NOT dot-stripped: Gmail ignores dots when routing
    /// to a consumer address, but applying that here would merge two genuinely separate Workspace
    /// accounts whose domain does not, and merging two accounts is the failure this guard exists to
    /// prevent rather than one it may cause.
    static func sameMailbox(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return a.lowercased() == b.lowercased()
    }
}
