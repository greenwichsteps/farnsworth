import Foundation

/// The three Google address books the People API exposes (GRE-381).
public enum PeopleSource: String, CaseIterable, Sendable { case contacts, otherContacts, directory }

/// One person as the People API returned them, reduced to what the recipient cache keeps.
public struct PersonEntry: Equatable, Sendable {
    public let resourceName: String
    /// The primary display name.
    public let name: String?
    /// As Google gives them, in order.
    public let emails: [String]
    /// The primary photo; nil when Google's is a generated default (`default: true`).
    public let photoURL: String?
    /// `metadata.deleted` in an incremental read.
    public let deleted: Bool

    public init(resourceName: String, name: String?, emails: [String], photoURL: String?, deleted: Bool) {
        self.resourceName = resourceName
        self.name = name
        self.emails = emails
        self.photoURL = photoURL
        self.deleted = deleted
    }
}

public struct PeoplePage: Sendable {
    public let people: [PersonEntry]
    public let nextPageToken: String?
    public let nextSyncToken: String?

    public init(people: [PersonEntry], nextPageToken: String?, nextSyncToken: String?) {
        self.people = people
        self.nextPageToken = nextPageToken
        self.nextSyncToken = nextSyncToken
    }
}

public enum PeopleError: Error, Equatable {
    /// 400 FAILED_PRECONDITION "Sync token is expired" (or reason `EXPIRED_SYNC_TOKEN`), or 410: read
    /// the whole book again.
    case syncTokenExpired
    case http(status: Int, body: String)
}

public protocol PeopleAPIClient: Sendable {
    /// One page of `source`. `syncToken` nil means a full read; Google returns `nextSyncToken` on the last page.
    func page(_ source: PeopleSource, pageToken: String?, syncToken: String?) async throws -> PeoplePage
}

public struct LivePeopleAPI: PeopleAPIClient {
    private let tokenProvider: any GmailTokenProvider
    private static let base = "https://people.googleapis.com/v1"

    public init(tokenProvider: any GmailTokenProvider) {
        self.tokenProvider = tokenProvider
    }

    public func page(_ source: PeopleSource, pageToken: String?, syncToken: String?) async throws -> PeoplePage {
        let path = Self.path(source, pageToken: pageToken, syncToken: syncToken)
        guard let url = URL(string: Self.base + path) else {
            throw PeopleError.http(status: 0, body: "bad URL")
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(try await tokenProvider.accessToken())", forHTTPHeaderField: "Authorization")
        let data = try await withBackoff {
            let (data, resp) = try await Self.session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                throw Self.classify(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
            }
            return data
        }
        return try Self.parse(data, source: source)
    }

    // MARK: request

    /// Contacts are personal data. `reloadIgnoringLocalCacheData` alone only skips cache READS;
    /// `URLSession.shared` could still WRITE a `Cache-Control: private` response to `URLCache.shared`
    /// (Cache.db on disk). An ephemeral configuration with no `urlCache` stores nothing.
    static let sessionConfiguration: URLSessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }()

    private static let session = URLSession(configuration: sessionConfiguration)

    static func path(_ source: PeopleSource, pageToken: String?, syncToken: String?) -> String {
        let fields = "names,emailAddresses,photos,metadata"
        var path: String
        switch source {
        case .contacts:
            path = "/people/me/connections?personFields=\(fields)"
        case .otherContacts:
            path = "/otherContacts?readMask=\(fields)"
        case .directory:
            path = "/people:listDirectoryPeople?readMask=\(fields)&sources=DIRECTORY_SOURCE_TYPE_DOMAIN_PROFILE"
        }
        path += "&pageSize=1000&requestSyncToken=true"
        if let syncToken { path += "&syncToken=" + GmailPaging.queryValue(syncToken) }
        if let pageToken { path += "&pageToken=" + GmailPaging.queryValue(pageToken) }
        return path
    }

    private func withBackoff(_ op: () async throws -> Data) async throws -> Data {
        var attempt = 0
        while true {
            do { return try await op() }
            catch PeopleError.http(let status, _) where Self.retryable(status) && attempt < 5 {
                let delay = min(pow(2.0, Double(attempt)), 30) + Double.random(in: 0...0.5)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                attempt += 1
            }
        }
    }

    private static func retryable(_ status: Int) -> Bool {
        status == 429 || status == 500 || status == 502 || status == 503
    }

    // MARK: response

    static func classify(status: Int, body: String) -> PeopleError {
        // The English message, or the reason code Google puts in the error details.
        if status == 410 || (status == 400 && (body.contains("Sync token is expired")
                                                || body.contains("EXPIRED_SYNC_TOKEN"))) {
            return .syncTokenExpired
        }
        return .http(status: status, body: body)
    }

    static func parse(_ data: Data, source: PeopleSource) throws -> PeoplePage {
        let wire = try JSONDecoder().decode(WirePage.self, from: data)
        let persons: [WirePerson]
        switch source {
        case .contacts: persons = wire.connections ?? []
        case .otherContacts: persons = wire.otherContacts ?? []
        case .directory: persons = wire.people ?? []
        }
        let entries = persons.map { p in
            PersonEntry(
                resourceName: p.resourceName,
                name: (p.names?.first { $0.metadata?.primary == true } ?? p.names?.first)?.displayName,
                emails: (p.emailAddresses ?? []).compactMap(\.value),
                photoURL: Self.photoURL(p.photos),
                deleted: p.metadata?.deleted ?? false)
        }
        return PeoplePage(people: entries, nextPageToken: wire.nextPageToken, nextSyncToken: wire.nextSyncToken)
    }

    /// The primary photo (else the first), unless it is Google's generated placeholder.
    private static func photoURL(_ photos: [WirePerson.Photo]?) -> String? {
        guard let photo = photos?.first(where: { $0.metadata?.primary == true }) ?? photos?.first,
              photo.default != true else { return nil }
        return photo.url
    }

    private struct WirePage: Decodable {
        let connections: [WirePerson]?
        let otherContacts: [WirePerson]?
        let people: [WirePerson]?
        let nextPageToken: String?
        let nextSyncToken: String?
    }

    private struct WirePerson: Decodable {
        struct Meta: Decodable { let primary: Bool?; let deleted: Bool? }
        struct Name: Decodable { let displayName: String?; let metadata: Meta? }
        struct Email: Decodable { let value: String? }
        struct Photo: Decodable { let url: String?; let `default`: Bool?; let metadata: Meta? }
        let resourceName: String
        let metadata: Meta?
        let names: [Name]?
        let emailAddresses: [Email]?
        let photos: [Photo]?
    }
}
