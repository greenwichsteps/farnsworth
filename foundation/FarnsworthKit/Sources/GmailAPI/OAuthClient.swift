import Foundation

/// A Google OAuth client: the ID and secret every token request names (`app/own-client-design.md`).
///
/// An account uses either the built-in client (`Secrets`, ours) or its own, made by its owner in
/// Personal mode, which Google exempts from verification and the 7-day sign-in expiry but which signs
/// in only the account that created it (decision-log 2026-12-08). Google says a desktop client's secret
/// "is obviously not treated as a secret"; it is still kept in the Keychain, never the store.
public struct OAuthClient: Codable, Equatable, Sendable {
    public let clientId: String
    public let clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId
        self.clientSecret = clientSecret
    }

    /// Ours, from `Secrets`. In a build from the public source both are empty: token requests would
    /// name them (Google refuses them), and `hasBuiltIn` says not to offer it.
    public static let builtIn = OAuthClient(clientId: Secrets.clientID, clientSecret: Secrets.clientSecret)

    /// Whether this build carries a client of ours, so adding an account can use it. False in a build
    /// from the public source.
    public static let hasBuiltIn = isReal(id: Secrets.clientID, secret: Secrets.clientSecret)

    /// Empty is a build without our client; `REPLACE_ME` is the old template's placeholder.
    static func isReal(id: String, secret: String) -> Bool {
        !id.isEmpty && !secret.isEmpty && !id.hasPrefix("REPLACE_ME") && secret != "REPLACE_ME"
    }

    /// Why a client could not be taken. The text is shown under the client step.
    public enum Problem: Error, Equatable, LocalizedError {
        case notAClientID, emptySecret, webClient, unreadableFile

        public var errorDescription: String? {
            switch self {
            case .notAClientID: return "That is not a client ID. It ends in .apps.googleusercontent.com."
            case .emptySecret: return "Paste the client secret too."
            case .webClient: return "That file is for a web app. Make a Desktop app client."
            case .unreadableFile: return "That is not a client file from Google Cloud."
            }
        }
    }

    /// From the two fields of the client step, trimmed.
    public static func validated(id: String, secret: String) throws -> OAuthClient {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasSuffix(".apps.googleusercontent.com"), id.count > ".apps.googleusercontent.com".count else {
            throw Problem.notAClientID
        }
        guard !secret.isEmpty else { throw Problem.emptySecret }
        return OAuthClient(clientId: id, clientSecret: secret)
    }

    /// From the JSON file Google Cloud's console downloads for a client. Only a Desktop ("installed")
    /// client can use the loopback redirect; a web client's file says `web` and Google would refuse it
    /// later with a page that does not say why.
    public static func parse(downloadedFile data: Data) throws -> OAuthClient {
        struct Fields: Decodable { let client_id: String; let client_secret: String? }
        struct File: Decodable { let installed: Fields?; let web: Fields? }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { throw Problem.unreadableFile }
        if let installed = file.installed {
            return try validated(id: installed.client_id, secret: installed.client_secret ?? "")
        }
        throw file.web != nil ? Problem.webClient : Problem.unreadableFile
    }
}

extension Keychain {
    /// Where one account's own client lives, beside its refresh token. The prefix differs from
    /// `refreshTokenPrefix`, so the token reclass and migration never touch it.
    static func ownClientAccount(forAccountID id: String) -> String { "oauth_client_\(id)" }
}
