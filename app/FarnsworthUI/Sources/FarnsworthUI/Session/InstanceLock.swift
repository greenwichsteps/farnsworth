import Foundation

/// One running copy of Farnsworth per mail store (decision 3, second design, 2026-12-21;
/// `app/signed-queue-design.md`). The signed queue's ledger is safe only with one writer, and only the
/// app opens the store (the notification extension and the `farnsworth` tool never do), so one app
/// process per store is one writer.
///
/// An exclusive `flock` on a file beside the store, taken without blocking and held for the life of
/// the process. The kernel drops it when the process exits or crashes, so it never goes stale, and
/// two copies started at once cannot both win. A program that deletes the file can let a second copy
/// in; the ledger's generation check catches that one (`QueueSigner`).
public enum InstanceLock: Equatable, Sendable {
    public static let fileName = "instance.lock"

    case acquired(Held)
    /// Another copy holds it.
    case heldElsewhere
    /// The file could not be opened or locked (not contention): `errno`.
    case failed(Int32)

    /// The open descriptor. Kept for the life of the process; `release` is for tests.
    public struct Held: Equatable, Sendable {
        public let fd: Int32
        public func release() { flock(fd, LOCK_UN); close(fd) }
    }

    /// `O_NOFOLLOW` refuses a link planted in the file's place; `O_CLOEXEC` keeps the descriptor out of
    /// anything the app launches.
    public static func acquire(in directory: URL) -> InstanceLock {
        let path = directory.appendingPathComponent(fileName).path
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed(errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = errno
            close(fd)
            return err == EWOULDBLOCK ? .heldElsewhere : .failed(err)
        }
        return .acquired(Held(fd: fd))
    }
}
