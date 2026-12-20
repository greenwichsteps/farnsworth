import Foundation
import MailStore

/// The accounts the Pause Accounts Focus filter offers in System Settings (GRE-635), in sidebar order.
///
/// The filter's entity query reads only this, never the database: the intent can run in the
/// background before the mailbox has opened anything. `MailboxCoordinator.reloadAccounts` writes it,
/// so it follows every account added, removed or renamed.
public struct FocusAccountDirectory: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let id: String
        /// `Account.title`, the caption the scope picker shows.
        public let title: String
        public init(id: String, title: String) { self.id = id; self.title = title }
    }

    public static let key = "focusAccounts"
    private let read: @Sendable () -> Data?
    private let write: @Sendable (Data) -> Void

    public init(read: @escaping @Sendable () -> Data?, write: @escaping @Sendable (Data) -> Void) {
        self.read = read; self.write = write
    }

    public static let standard = FocusAccountDirectory(
        read: { UserDefaults.standard.data(forKey: key) },
        write: { UserDefaults.standard.set($0, forKey: key) })

    public static func transient() -> FocusAccountDirectory {
        let box = Box()
        return FocusAccountDirectory(read: { box.value }, write: { box.value = $0 })
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?
        var value: Data? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    public func load() -> [Entry] {
        guard let data = read(), let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries
    }

    public func save(_ accounts: [Account]) {
        let entries = accounts.map { Entry(id: $0.id, title: $0.title) }
        if let data = try? JSONEncoder().encode(entries) { write(data) }
    }

    /// The entries for these ids, in the order asked; an id no longer listed is dropped.
    public func entries(for ids: [String]) -> [Entry] {
        let byID = Dictionary(load().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }
}
