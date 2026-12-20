import Foundation
import GmailAPI
import MailStore

public struct ContactsRefreshResult: Equatable, Sendable {
    /// Raw values of the sources whose read was applied.
    public var sourcesRead: [String]
    /// Source raw value to a short reason, for a source whose read failed. Its existing rows are kept.
    public var failures: [String: String]

    public init(sourcesRead: [String] = [], failures: [String: String] = [:]) {
        self.sourcesRead = sourcesRead
        self.failures = failures
    }

    /// Every source tried failed and none was read: a failure of the whole refresh (final review).
    /// Nothing tried (Contacts not usable) is not one.
    public var everySourceFailed: Bool { sourcesRead.isEmpty && !failures.isEmpty }
}

/// Refreshes one account's Google address books into the store (GRE-381).
public struct ContactsSync: Sendable {
    private let store: MailStore
    private let api: any PeopleAPIClient
    private let now: @Sendable () -> Date

    public init(store: MailStore, api: any PeopleAPIClient, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.api = api
        self.now = now
    }

    /// Refresh every source for one account, if Contacts is usable for it. Each source independently:
    /// incremental with the stored sync token, else full; on `.syncTokenExpired` (or any 400 to a request
    /// that carried a token), one full read that replaces.
    /// A refused 403 (no directory, consumer account, scope revoked) empties that source and is not a failure. Any other error keeps the source's rows and is recorded; the next cycle retries.
    public func refresh(accountId: String) async throws -> ContactsRefreshResult {
        var result = ContactsRefreshResult()
        guard let account = try await store.account(id: accountId),
              AccountServices.isUsable(.contacts, account: account) else { return result }
        for source in PeopleSource.allCases {
            try Task.checkCancellation()
            do {
                let stored = try await store.contactSyncState(accountId: accountId, source: source.rawValue)
                let read: Read
                do {
                    read = try await readAll(source, syncToken: stored?.syncToken)
                } catch PeopleError.syncTokenExpired where stored?.syncToken != nil {
                    read = try await readAll(source, syncToken: nil)
                } catch PeopleError.http(status: 400, body: _) where stored?.syncToken != nil {
                    // Any 400 on a request that carried a token is read as the token expiring (final
                    // review): otherwise a source whose token Google stopped accepting, under a message
                    // `classify` does not know, would fail the same way every cycle and never recover.
                    read = try await readAll(source, syncToken: nil)
                }
                // applyContacts re-checks usability inside its transaction: false means switched off.
                let applied = try await store.applyContacts(
                    accountId: accountId, source: source.rawValue, people: read.people,
                    full: read.full, syncToken: read.syncToken, at: now())
                if applied { result.sourcesRead.append(source.rawValue) } else { return result }
            } catch is CancellationError {
                throw CancellationError()
            } catch PeopleError.http(let status, let body)
                        where Self.isRefused(status: status, body: body)
                            || Self.hasNoDirectory(source, status: status, body: body) {
                // Google refuses (no directory, scope revoked): the source is empty, and not a failure.
                let applied = try await store.applyContacts(
                    accountId: accountId, source: source.rawValue, people: [], full: true,
                    syncToken: nil, at: now())
                if applied { result.sourcesRead.append(source.rawValue) } else { return result }
            } catch {
                result.failures[source.rawValue] = Self.describe(error)
            }
        }
        return result
    }

    /// Thrown by `refreshOrThrow` when every source failed. Carries the short reasons, never a body.
    public struct EverySourceFailed: Error, Equatable {
        public let failures: [String: String]
    }

    /// `refresh`, but a refresh in which every source failed throws, so the caller treats it as a
    /// failure of the whole refresh (retried soon, photos not reloaded) rather than a success.
    public func refreshOrThrow(accountId: String) async throws -> ContactsRefreshResult {
        let result = try await refresh(accountId: accountId)
        if result.everySourceFailed { throw EverySourceFailed(failures: result.failures) }
        return result
    }

    static let maxPages = 1000

    enum PagingError: Error { case runaway }

    private struct Read {
        var people: [ContactPerson]
        var syncToken: String?
        var full: Bool
    }

    /// Every page, accumulated, so a full read replaces atomically and a mid-paging failure writes nothing.
    private func readAll(_ source: PeopleSource, syncToken: String?) async throws -> Read {
        var people: [ContactPerson] = []
        var pageToken: String?
        var finalToken: String?
        var seen: Set<String> = []
        repeat {
            if let pageToken {
                // A server that repeats a token (or never ends) must not grow `people` without bound.
                guard seen.insert(pageToken).inserted, seen.count <= Self.maxPages else {
                    throw PagingError.runaway
                }
            }
            let page = try await api.page(source, pageToken: pageToken, syncToken: syncToken)
            people += page.people.map {
                ContactPerson(resourceName: $0.resourceName, name: $0.name, emails: $0.emails,
                              photoURL: $0.photoURL, deleted: $0.deleted)
            }
            pageToken = page.nextPageToken
            if let t = page.nextSyncToken { finalToken = t }
        } while pageToken != nil
        return Read(people: people, syncToken: finalToken, full: syncToken == nil)
    }

    /// 403 means "refused" only when the body says so; a rate limit is transient.
    static func isRefused(status: Int, body: String) -> Bool {
        guard status == 403 else { return false }
        let lower = body.lowercased()
        for transient in ["rate_limit_exceeded", "ratelimitexceeded", "quota"] where lower.contains(transient) {
            return false
        }
        return body.contains("PERMISSION_DENIED") || lower.contains("insufficient")
    }

    /// A personal account has no directory: Google answers listDirectoryPeople with 400
    /// FAILED_PRECONDITION ("Must be a G Suite domain user"; live, 2026-11-05). An expired sync token is
    /// also a 400 FAILED_PRECONDITION, but `classify` makes that `.syncTokenExpired` before it gets here.
    static func hasNoDirectory(_ source: PeopleSource, status: Int, body: String) -> Bool {
        source == .directory && status == 400 && body.contains("FAILED_PRECONDITION")
    }

    /// Never the body: it can quote personal data.
    private static func describe(_ error: Error) -> String {
        if case PeopleError.http(let status, _) = error { return "HTTP \(status)" }
        if error is PagingError { return "paging did not end" }
        if error is DecodingError { return "unreadable response" }
        return String(describing: type(of: error))
    }
}
