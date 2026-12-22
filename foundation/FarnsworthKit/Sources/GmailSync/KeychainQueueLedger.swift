import Foundation
import CryptoKit
import GmailAPI
import MailStore

/// The ledger of live queued rows (`MailStore.QueueSigner`), kept beside the key in the
/// data-protection keychain group, out of reach of a program that can write the mail store: a
/// row's id leaves it when the row is used, and the database cannot put it back.
///
/// One item, written whole, carrying the generation of the write that stored it, so the app can see
/// that another copy wrote it since (`QueueSigner.persist`).
public struct KeychainQueueLedger: QueueLedgerStore {
    public static let account = "queue.liveRows"
    private let store: any ProbingSecretStore
    private let account: String

    public init(store: some ProbingSecretStore = KeychainStore.shared, account: String = Self.account) {
        self.store = store; self.account = account
    }

    public func load() -> QueueLedgerLoad {
        switch store.probe(account) {
        case .present:
            guard let value = store.get(account) else { return .unavailable }
            let (rows, generation) = Self.decode(value)
            return .rows(rows, generation: generation)
        case .absent: return .absent
        case .locked, .other, .missingEntitlement: return .unavailable
        }
    }

    public func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool {
        store.set(Self.encode(rows, generation: generation), account: account)
    }

    /// The first line is `#generation`, a tab and the number. Then one line per row: id, account,
    /// message id (empty for a send), tab-separated, each percent-encoded (`field`): the message id
    /// and account come from the mail store, which a program can write, so a tab, newline, "#" or
    /// "@" in one must never read back as a delimiter, a generation line or a reserved row (security
    /// review of the merge, 2026-12-21). UUIDs, account ids and Gmail message ids need no escaping, so
    /// a ledger written before the encoding reads the same. A reserved id (`QueueLedgerRow.reserved`)
    /// has no account and a literal "@" plus the seconds it was reserved at in the third field; no
    /// account id is empty, and an encoded field never starts with "@", so the two cannot be confused.
    static let generationTag = "#generation"

    private static let plain = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")

    static func field(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    }

    static func encode(_ rows: [String: QueueLedgerRow], generation: Int) -> String {
        (["\(generationTag)\t\(generation)"] + rows.sorted { $0.key < $1.key }
            .map { id, row in
                if let at = row.reservedAt { return "\(field(id))\t\t@\(Int64(at.timeIntervalSince1970))" }
                return "\(field(id))\t\(field(row.accountId))\t\(field(row.messageId ?? ""))"
            })
            .joined(separator: "\n")
    }

    /// A value with no generation line reads as generation 0.
    static func decode(_ value: String) -> ([String: QueueLedgerRow], Int) {
        var rows: [String: QueueLedgerRow] = [:]
        var generation = 0
        for line in value.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if f.count == 2, f[0] == generationTag, let g = Int(f[1]) { generation = g; continue }
            guard f.count == 3, !f[0].isEmpty, !f[0].hasPrefix("#"), let id = f[0].removingPercentEncoding else { continue }
            if f[1].isEmpty, f[2].hasPrefix("@"), let seconds = Int64(f[2].dropFirst()) {
                rows[id] = .reserved(at: Date(timeIntervalSince1970: TimeInterval(seconds)))
                continue
            }
            guard let account = f[1].removingPercentEncoding, let message = f[2].removingPercentEncoding else { continue }
            rows[id] = QueueLedgerRow(accountId: account, messageId: message.isEmpty ? nil : message)
        }
        return (rows, generation)
    }
}

extension QueueProtection {
    /// The key and ledger from the shared keychain group (`QueueSigningKey`), and how protected this
    /// launch is (design table, `app/signed-queue-design.md` section 4):
    /// - a key read: `.protected`;
    /// - no key: `.protected` with the key still to make (`makeKey`), which `MailStore` does at open
    ///   only if no queued row is signed; with signed rows it is `.keyUnreadable` and none is made;
    /// - no entitlement for the group (an outside build): `.unprotected`, the queue as before signing;
    /// - a stored key that is not a key: `.keyUnreadable`, a stand-in key for this process, rows from
    ///   earlier launches waiting (the key is never replaced);
    /// - a keychain that could not be read this launch: `.temporary`, a stand-in key, rows from earlier
    ///   launches waiting for a later one.
    /// The login keychain is never a fallback (it can be planted).
    public static func fromKeychain(store: some ProbingSecretStore = KeychainStore.shared,
                                    random: @escaping @Sendable () -> Data = QueueSigningKey.randomKey)
        -> (QueueProtection, QueueSigningKey.Outcome) {
        let outcome = QueueSigningKey.load(shared: store)
        let ledger = KeychainQueueLedger(store: store)
        switch outcome {
        case .read(let data):
            return (QueueProtection(key: SymmetricKey(data: data), ledger: ledger, mode: .protected), outcome)
        case .absent:
            return (.keyToMake(ledger: ledger) {
                QueueSigningKey.create(shared: store, random: random).map { SymmetricKey(data: $0) }
            }, outcome)
        case .noEntitlement:
            return (.unprotected, outcome)
        case .corrupt:
            return (.ephemeral(mode: .keyUnreadable, holding: ledger), outcome)
        case .unavailable:
            return (.ephemeral(mode: .temporary, holding: ledger), outcome)
        }
    }
}
