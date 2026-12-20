/// What one flush attempt found (GRE-205).
///
/// A struct, never a tuple: a tuple return on this exact seam has already produced a non-compiling
/// merge twice in this repo, because a test double written against the old shape stops conforming and
/// `swift test` then reports ZERO tests rather than a failure -- a test target that fails to build
/// reads as success to anything only counting failures. A struct lets a later field cost no call sites.
public struct FlushOutcome: Sendable, Equatable {
    /// The changes Gmail refused for good, which the store has already undone (GRE-415). Empty is the
    /// ordinary answer, and covers a TRANSIENT failure too: that mutation is still queued and will be
    /// retried, so there is nothing to tell the user yet.
    public let reverted: [RevertedChange]
    /// Accounts the flush itself could not reach (GRE-205): an account whose queue could not be read
    /// or whose credentials would not refresh. Distinct from `reverted`, which is Gmail actively
    /// REFUSING a change on the wire; this is Farnsworth never getting to ask.
    public let failures: [AccountSyncFailure]

    public init(reverted: [RevertedChange] = [], failures: [AccountSyncFailure] = []) {
        self.reverted = reverted
        self.failures = failures
    }
}

/// The app injects a live implementation (wrapping MutationFlusher over the Gmail API);
/// FarnsworthUI stays MailStore-only and never imports GmailSync.
public protocol MutationFlushing: Sendable {
    func flush() async -> FlushOutcome
}

/// No-op default for tests and previews.
public struct NoFlush: MutationFlushing {
    public init() {}
    public func flush() async -> FlushOutcome { FlushOutcome() }
}
