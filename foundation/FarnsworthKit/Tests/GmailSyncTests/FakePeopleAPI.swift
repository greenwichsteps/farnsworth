import Foundation
import GmailAPI

/// Scripted People API: one entry per (source, syncToken, pageToken), a call log, and an optional
/// hook run before every page (to model a switch-off landing mid-refresh).
final class FakePeopleAPI: PeopleAPIClient, @unchecked Sendable {
    struct Call: Equatable {
        let source: PeopleSource
        let pageToken: String?
        let syncToken: String?
    }
    private struct Key: Hashable {
        let source: PeopleSource
        let syncToken: String?
        let pageToken: String?
    }
    private let lock = NSLock()
    private var pages: [Key: PeoplePage] = [:]
    private var errors: [Key: Error] = [:]
    private var log: [Call] = []
    var beforePage: (@Sendable () async -> Void)?

    var calls: [Call] { lock.withLock { log } }

    func script(_ source: PeopleSource, syncToken: String? = nil, pageToken: String? = nil, _ page: PeoplePage) {
        lock.withLock { pages[Key(source: source, syncToken: syncToken, pageToken: pageToken)] = page }
    }

    func script(_ source: PeopleSource, syncToken: String? = nil, pageToken: String? = nil, error: Error) {
        lock.withLock { errors[Key(source: source, syncToken: syncToken, pageToken: pageToken)] = error }
    }

    func page(_ source: PeopleSource, pageToken: String?, syncToken: String?) async throws -> PeoplePage {
        lock.withLock { log.append(Call(source: source, pageToken: pageToken, syncToken: syncToken)) }
        await beforePage?()
        let key = Key(source: source, syncToken: syncToken, pageToken: pageToken)
        let (page, error) = lock.withLock { (pages[key], errors[key]) }
        if let error { throw error }
        guard let page else { throw PeopleError.http(status: 404, body: "unscripted \(key)") }
        return page
    }
}
