import Foundation

/// How far an account's background backfill has got (progressive sync, 2026-09-25).
public struct BackfillProgress: Sendable, Equatable {
    public let done: Int
    public let total: Int
    /// True while the pass re-checks mail already here after Gmail lost the account's history (the
    /// sidebar's "Updating mail"), false while it downloads mail not here yet ("Downloading mail").
    public let updating: Bool
    public init(done: Int, total: Int, updating: Bool = false) {
        self.done = done; self.total = total; self.updating = updating
    }
}

public enum BackfillPassResult: Sendable, Equatable {
    case complete
    /// `refused`: chunks Gmail turned away; a pass with any is not a stall (review L3, 2026-11-11).
    case incomplete(fetched: Int, refused: Int = 0)
}

/// One backfill pass for one account. `FarnsworthUI` links MailStore only, so the engine lives behind
/// this seam, exactly as `MailSyncing` keeps `SyncEngine` out.
public protocol Backfilling: Sendable {
    func pass(accountId: String,
              onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> BackfillPassResult
    /// The same pass, also saying which kind of work its progress counts (true: re-checking stored
    /// mail's labels after Gmail lost the history; false: downloading). The loop calls this one.
    func pass(accountId: String,
              onProgress: @escaping @Sendable (Int, Int) -> Void,
              onUpdating: @escaping @Sendable (Bool) -> Void) async throws -> BackfillPassResult
}

extension Backfilling {
    /// A pass that never re-checks (a test script, `NoBackfill`) reports nothing about it.
    public func pass(accountId: String,
                     onProgress: @escaping @Sendable (Int, Int) -> Void,
                     onUpdating: @escaping @Sendable (Bool) -> Void) async throws -> BackfillPassResult {
        try await pass(accountId: accountId, onProgress: onProgress)
    }
}

public struct NoBackfill: Backfilling {
    public init() {}
    public func pass(accountId: String,
                     onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> BackfillPassResult { .complete }
}
