import Foundation

/// What the status bar says about accounts that failed (GRE-205). Pure, because the sentence is the
/// feature: "Sync failed" was untrue the moment a second account synced fine, and it sends the user to
/// fix the wrong thing.
public enum SyncFailureStatus {
    /// Nil for an empty batch, the overwhelmingly common case: every sync attempt reaches here, and
    /// nothing must appear on the status line unless something is actually wrong right now.
    public static func message(for failures: [AccountSyncFailure]) -> String? {
        // An expired sign-in outranks every other failure on the line, because it is the one the
        // user can act on, with the button beside it (founder, 2026-09-29).
        let expired = failures.filter(\.needsSignIn)
        switch expired.count {
        case 0: break
        case 1: return "Sign in again to \(expired[0].accountLabel)."
        default: return "\(expired.count) accounts need you to sign in again."
        }
        // Offline needs no address and no count: with no connection nothing syncs, and that is
        // obvious (founder, 2026-11-26). Only when EVERY failure is offline; a mix says the count.
        if !failures.isEmpty, failures.allSatisfy(\.offline) { return "Offline." }
        switch failures.count {
        case 0:
            return nil
        case 1:
            let failure = failures[0]
            // A nil accountId means the account LIST itself could not be read -- nothing synced, and
            // there is no one account to name. That is a different, truer sentence than "could not
            // sync an account", which would send the user looking for the one account at fault when
            // the real problem is that Farnsworth could not find out what its accounts even are.
            guard failure.accountId != nil else {
                return "Farnsworth could not read its list of accounts."
            }
            return "Could not sync \(failure.accountLabel)."
        default:
            return "Could not sync \(failures.count) accounts."
        }
    }

    /// The account the status bar's Sign In button signs in to: the first that needs it, in the
    /// failures' own (account id) order, so the button and the line name the same account.
    public static func signInFailure(in failures: [AccountSyncFailure]) -> AccountSyncFailure? {
        failures.first(where: \.needsSignIn)
    }
}
