import Foundation

/// A Google service beyond Gmail that an account can switch on (GRE-383). Gmail and Gmail Settings
/// are not here: they are always on (filters and vacation depend on Gmail Settings).
public enum GoogleService: String, CaseIterable, Sendable {
    case contacts, calendar
}

/// What each service asks Google for, and the one predicate every feature asks before using one
/// (spec `app/contacts-calendar-design.md`, Part 1). One owner: nothing else spells a scope.
public enum AccountServices {
    private static let base = "https://www.googleapis.com/auth/"

    /// The scopes every sign-in asks for. `GoogleOAuth` spells the same list (it cannot import this
    /// module); `AccountGrantTests.testServiceScopesAgree` in GmailSyncTests stops the two drifting apart.
    public static let gmailScopes = ["gmail.modify", "gmail.compose", "gmail.settings.basic"].map { base + $0 }

    /// What Google needs to issue an ID token, which proves to the push relay that the app owns the
    /// address (GRE-284). Every sign-in asks for them. `GoogleOAuth` spells the same pair, and
    /// `testServiceScopesAgree` pins that they agree.
    public static let identityScopes = ["openid", base + "userinfo.email"]

    public static func scopes(for service: GoogleService) -> [String] {
        switch service {
        case .contacts: ["contacts.readonly", "contacts.other.readonly", "directory.readonly"].map { base + $0 }
        // Narrowest scope that can answer an invite, pending live check C1 (spec, Live checks).
        case .calendar: [base + "calendar.events.owned"]
        }
    }

    /// Gmail's scopes first, then each switched-on service's, in `allCases` order, each once, then
    /// the identity scopes last.
    public static func requestedScopes(_ services: Set<GoogleService>) -> [String] {
        var out = gmailScopes
        for s in GoogleService.allCases where services.contains(s) {
            for scope in scopes(for: s) where !out.contains(scope) { out.append(scope) }
        }
        for scope in identityScopes where !out.contains(scope) { out.append(scope) }
        return out
    }

    /// Both identity scopes granted, so a refresh can return an ID token.
    public static func grantsIdentity(_ granted: Set<String>) -> Bool {
        Set(identityScopes).isSubset(of: granted)
    }

    public static func grantsGmail(_ granted: Set<String>) -> Bool {
        Set(gmailScopes).isSubset(of: granted)
    }

    public static func isGranted(_ service: GoogleService, granted: Set<String>) -> Bool {
        Set(scopes(for: service)).isSubset(of: granted)
    }

    /// Switched on AND every scope granted. The only question a feature may ask.
    public static func isUsable(_ service: GoogleService, account: Account) -> Bool {
        account.services.contains(service) && isGranted(service, granted: account.grantedScopeSet)
    }

    /// What a sign-in screen's switches start as. All on for a new account; otherwise the account's
    /// own switches, so signing in again cannot switch back on a service the user switched off.
    public static func initialChoices(for account: Account?) -> Set<GoogleService> {
        guard let account, account.email != nil else { return Set(GoogleService.allCases) }
        return account.services
    }
}
