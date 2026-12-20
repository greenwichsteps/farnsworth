import Foundation
import FarnsworthUI
import GmailAPI

/// The client step's reader (`app/own-client-design.md`): `GmailAPI.OAuthClient` does the reading and
/// checking, so the rules live in one place, tested there (`OwnClientTests`).
struct LiveGoogleClientReader: GoogleClientReading {
    var hasBuiltInClient: Bool { OAuthClient.hasBuiltIn }

    func read(file: Data) throws -> GoogleClientCredentials {
        Self.credentials(try OAuthClient.parse(downloadedFile: file))
    }

    func check(id: String, secret: String) throws -> GoogleClientCredentials {
        Self.credentials(try OAuthClient.validated(id: id, secret: secret))
    }

    static func credentials(_ c: OAuthClient) -> GoogleClientCredentials {
        GoogleClientCredentials(id: c.clientId, secret: c.clientSecret)
    }

    static func client(_ c: GoogleClientCredentials) -> OAuthClient {
        OAuthClient(clientId: c.id, clientSecret: c.secret)
    }
}
