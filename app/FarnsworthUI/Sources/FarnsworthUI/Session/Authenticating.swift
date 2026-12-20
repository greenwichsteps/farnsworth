import MailStore

public protocol Authenticating: Sendable {
    /// Opens the browser; explicit user action. Asks Google for Gmail plus `services` (GRE-383).
    func signInInteractively(services: Set<GoogleService>) async throws
    /// The same, through the user's own Google client when `client` is set (`app/own-client-design.md`);
    /// nil signs in through ours.
    func signInInteractively(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws
    /// Reads and checks a client the user brings, and says whether this build has one of ours.
    var clientReader: any GoogleClientReading { get }
    /// Per account, NOT a bare "is anyone signed in?" (GRE-205). The loop belongs in `SessionModel`,
    /// where a fake reaches it; `LiveAuth` lives in the app target, which has no test bundle, so a rule
    /// written there as a loop over every account would be invisible to both suites.
    func hasSilentCredentials(accountID: String) async -> Bool
}

public extension Authenticating {
    /// Fakes that predate own clients sign in through ours whatever is asked.
    func signInInteractively(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws {
        try await signInInteractively(services: services)
    }
    var clientReader: any GoogleClientReading { NoGoogleClientReading() }
}
