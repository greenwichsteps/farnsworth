import Foundation

/// Waits for work, but never longer than a limit (review 2026-12-18, compose #2 and sync #1).
///
/// A task group cannot do this: it returns only once every child has finished, and canceling a child does
/// not end its wait on an unstructured `Task` (a compose save, `LiveFlush`'s serial queue). So the work
/// runs in a task of its own that is simply left behind when time is up. It is NOT canceled: if the app
/// stays open after all, a save or a send already on its way should land, not fail.
@MainActor
enum Deadline {
    /// Returns when `work` ends or after `limit`, whichever is first: true when the work ended.
    @discardableResult
    static func wait(_ limit: Duration, for work: @escaping @MainActor () async -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            let race = Race(continuation)
            let timer = Task {
                try? await Task.sleep(for: limit)
                race.finish(false)
            }
            Task {
                await work()
                race.finish(true)
                timer.cancel()
            }
        }
    }

    /// Resumes once, for whichever ends first.
    @MainActor
    private final class Race {
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func finish(_ done: Bool) {
            continuation?.resume(returning: done)
            continuation = nil
        }
    }
}
