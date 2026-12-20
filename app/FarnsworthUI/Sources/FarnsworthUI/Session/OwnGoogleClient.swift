import Foundation
import Observation

/// A Google OAuth client the user brought (`app/own-client-design.md`): the ID and secret of a
/// Personal-mode Desktop client they made for one account. This package cannot see `GmailAPI`'s
/// `OAuthClient`; the app converts between the two.
public struct GoogleClientCredentials: Equatable, Sendable {
    public let id: String
    public let secret: String
    public init(id: String, secret: String) { self.id = id; self.secret = secret }
}

/// The app's side of the client step: reading Google Cloud's downloaded file and checking pasted
/// fields need `GmailAPI`, which this package does not link.
public protocol GoogleClientReading: Sendable {
    /// Whether this build carries a client of ours. False in a build from the public source, where
    /// every account must bring its own.
    var hasBuiltInClient: Bool { get }
    /// From the JSON file Google Cloud downloads for a client. Throws with user-facing text.
    func read(file: Data) throws -> GoogleClientCredentials
    /// From the two pasted fields. Throws with user-facing text.
    func check(id: String, secret: String) throws -> GoogleClientCredentials
}

/// For tests and previews: a build with a client of ours, where the own-client step is never needed.
public struct NoGoogleClientReading: GoogleClientReading {
    struct Unavailable: Error, LocalizedError {
        var errorDescription: String? { "Signing in through your personal Google Cloud project is not available in this build." }
    }
    public init() {}
    public var hasBuiltInClient: Bool { true }
    public func read(file: Data) throws -> GoogleClientCredentials { throw Unavailable() }
    public func check(id: String, secret: String) throws -> GoogleClientCredentials { throw Unavailable() }
}

/// The client step, shown before Google's page opens when adding an account (first run or Settings)
/// or moving one to its own client. Always on in a build with no client of ours; otherwise off until
/// the user asks for it.
@MainActor @Observable
public final class OwnClientStepModel {
    private let reader: any GoogleClientReading
    /// Signing in through the user's own client rather than ours.
    public var isOn: Bool
    public var clientID = ""
    public var clientSecret = ""
    /// Why the last file or fields could not be taken, shown under the fields.
    public private(set) var problem: String?

    public init(reader: any GoogleClientReading, startOn: Bool = false) {
        self.reader = reader
        self.isOn = startOn || !reader.hasBuiltInClient
    }

    /// Whether the user may go back to our client: only in a build that has one.
    public var canUseBuiltIn: Bool { reader.hasBuiltInClient }

    /// Whether the button that opens Google may be pressed (founder, 2026-12-11: greyed out until the client is
    /// filled in). Through ours, at once; through the user's own, once both fields hold something, which a
    /// client file does by filling both. Filled in, not checked: the press still runs `choice()`, so a
    /// malformed ID gets its explanation under the fields instead of a grey button with no reason.
    public var isReady: Bool {
        guard isOn else { return true }
        return !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A dropped or chosen client file fills both fields.
    public func load(file data: Data) {
        do {
            let client = try reader.read(file: data)
            clientID = client.id
            clientSecret = client.secret
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    public func load(fileAt url: URL) {
        guard let data = try? Data(contentsOf: url) else {
            problem = "That file could not be read."
            return
        }
        load(file: data)
    }

    /// What to sign in with: `.builtIn` when the step is off, the user's client when it is on and
    /// checks out, else `nil` with `problem` saying why (the caller does not open Google).
    public enum Choice: Equatable { case builtIn, own(GoogleClientCredentials) }

    public func choice() -> Choice? {
        guard isOn else { return .builtIn }
        do {
            let client = try reader.check(id: clientID, secret: clientSecret)
            problem = nil
            return .own(client)
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// Starts over, as each new add should.
    public func reset() {
        isOn = !reader.hasBuiltInClient
        clientID = ""
        clientSecret = ""
        problem = nil
    }
}
