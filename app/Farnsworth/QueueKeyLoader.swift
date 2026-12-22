// Security review 2026-12-18 #7.4: the key and ledger that protect queued sends and changes in the
// mail store.

import GmailAPI
import GmailSync
import MailStore
import os

enum QueueKeyLoader {
    /// From the shared keychain group (`QueueProtection.fromKeychain`). Without it the protection lasts
    /// this process only (a locked keychain, or a key that cannot be read), or there is none (a build
    /// with no keychain group), and the log says which. With no key yet, the store makes one at open
    /// only if no queued row is signed (`MailStore.init`), and logs that. Counts and states only.
    static func load() -> QueueProtection {
        let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "security")
        let (protection, outcome) = QueueProtection.fromKeychain()
        switch outcome {
        case .read: break
        case .absent: log.notice("queue key absent; the store decides at open whether to make one")
        case .unavailable: log.error("queue key unavailable; queued work waits, and new work is protected for this run only")
        case .corrupt: log.error("queue key unreadable; it is kept, and queued work waits for the user's OK")
        case .noEntitlement: log.error("queue key: no keychain group in this build; the queue is unprotected")
        }
        return protection
    }

    /// Whether this build can protect its queue at all: false only for a build signed without the
    /// shared keychain group (Settings > General > Other apps then says so, fix round M5).
    static var buildCanProtectQueue: Bool {
        KeychainStore.shared.probe(QueueSigningKey.account) != .missingEntitlement
    }
}
