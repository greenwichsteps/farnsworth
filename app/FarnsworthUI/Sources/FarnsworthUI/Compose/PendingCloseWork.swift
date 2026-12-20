import Foundation

/// Work a compose window leaves running after it has closed (review, 2026-10-02): Don't Save closes the
/// window first and reverts the draft behind it, so quitting must wait for that revert, as it already
/// waits for the outbox (`TerminationFlush`). Without it, ⌘Q within the 1-2 s Gmail round trip left an
/// orphan draft, or the edits the user had thrown away, in Gmail.
@MainActor
public final class PendingCloseWork {
    public static let shared = PendingCloseWork()

    private var running: [UUID: Task<Void, Never>] = [:]

    public init() {}

    public var isEmpty: Bool { running.isEmpty }

    /// Starts `work` and keeps it until it finishes.
    public func run(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        running[id] = Task { @MainActor in
            await work()
            self.running[id] = nil
        }
    }

    /// Returns once everything started so far has finished. The caller bounds the wait.
    public func drain() async {
        for task in Array(running.values) { await task.value }
    }
}
