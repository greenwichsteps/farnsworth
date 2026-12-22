import Foundation
import MailStore

/// One `MailStore` per database file for the life of the process (GRE-578 review I1).
///
/// `FarnsworthApp`'s `build()` runs once per mailbox WINDOW (its state is the window's), and it opened
/// a fresh store each time: close the window and reopen it from the Dock and a second pool was writing
/// the same file. Nothing depended on that (it dates from the first app shell, 297b8f47, when there was
/// only ever one window), and it broke the Spotlight change log, whose triggers live on the FIRST
/// store's writer connection: the second store's writes went unrecorded until a relaunch. Every window
/// now gets the one store, so there is one writer, and every write is recorded.
@MainActor
public enum MailStoreRegistry {
    private static var open: [String: MailStore] = [:]

    /// The store for `url`, opened (and migrated) on the first call only. `queue` is asked for only
    /// then: the key and ledger that protect queued sends and changes (`QueueSigner`), read from
    /// the keychain once per process.
    public static func store(at url: URL, queue: () -> QueueProtection) throws -> MailStore {
        let path = url.standardizedFileURL.path
        if let existing = open[path] { return existing }
        let store = try MailStore.onDisk(at: url, queue: queue())
        open[path] = store
        return store
    }
}
