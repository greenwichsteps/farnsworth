import Foundation

/// Each account's From addresses and signatures, remembered for the session (founder, 2026-09-30:
/// "opening compose takes a solid 1 second"). Measured live: 1.7-2.4 s per compose, all of it Gmail's
/// `sendAs` list read before the window could show anything, once for the sending account and again
/// for every other one.
///
/// A remembered answer is returned at once and a fresh read is started behind it, so a signature
/// changed on Gmail's website reaches the SECOND compose after the change, not the first. A cache, so
/// A-001 is untouched: Gmail still owns the addresses and signatures; nothing here is written back.
///
/// A failed read is never remembered (the caller sees the failure, as before), and a failed refresh
/// keeps the last good answer. Concurrent reads of a cold account share one request.
public actor CachedSendAs: SendAsListing {
    private let base: any SendAsListing
    private var remembered: [String: [SendAsIdentity]] = [:]
    private var inFlight: [String: Task<[SendAsIdentity], Error>] = [:]

    public init(_ base: any SendAsListing) { self.base = base }

    public func addresses(accountId: String) async throws -> [SendAsIdentity] {
        if let hit = remembered[accountId] {
            refreshBehind(accountId)
            return hit
        }
        return try await read(accountId)
    }

    /// Reads every account now, so the first compose of the session waits for nothing. Returns once
    /// all have answered or failed; a failure is left for the next compose to retry.
    public func warm(accountIds: [String]) async {
        await withTaskGroup(of: Void.self) { group in
            for id in accountIds { group.addTask { _ = try? await self.read(id) } }
        }
    }

    /// A read from Gmail, not the cache, whose answer then becomes the cached one (Settings >
    /// Signatures: a signature just changed on Gmail's website shows at once; review, 2026-10-02).
    public func freshAddresses(accountId: String) async throws -> [SendAsIdentity] {
        try await read(accountId)
    }

    /// Reads only the accounts not held yet: an account added mid-session, so its first compose does
    /// not wait (review, 2026-10-02).
    public func warmMissing(accountIds: [String]) async {
        await warm(accountIds: accountIds.filter { remembered[$0] == nil })
    }

    /// For tests: a read of the account is on the wire, so a test can wait for a refresh behind to land.
    func isReading(_ accountId: String) -> Bool { inFlight[accountId] != nil }

    private func refreshBehind(_ accountId: String) {
        guard inFlight[accountId] == nil else { return }
        Task { _ = try? await self.read(accountId) }
    }

    private func read(_ accountId: String) async throws -> [SendAsIdentity] {
        if let running = inFlight[accountId] { return try await running.value }
        let base = base
        let task = Task { try await base.addresses(accountId: accountId) }
        inFlight[accountId] = task
        defer { inFlight[accountId] = nil }
        let answer = try await task.value
        remembered[accountId] = answer
        return answer
    }
}
