// Decision 3, second design (2026-12-21; app/signed-queue-design.md): what must happen before the mail
// store opens or anything reads the keychain. Wiring only; the lock and the move are tested in their
// packages (`InstanceLock`, `Keychain.moveFromRetiredGroup`).

import AppKit
import FarnsworthUI
import GmailAPI
import os

@MainActor
enum LaunchGuard {
    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "security")

    /// The lock, held for the life of the process. Never released: the kernel drops it at exit.
    private static var held: InstanceLock.Held?

    /// 1. One copy per store. Another copy running: bring it forward and exit before this one opens
    ///    anything. When macOS opens a link or a mail with the app it sends it to the copy already
    ///    running, so a second copy only starts from `open -n` or from another copy of the app on disk;
    ///    links it was opened with are not handed over (decided 2026-12-21: they arrive only
    ///    after launch, and waiting for them would mean running a window without a store).
    /// 2. The keychain move, so a published older build finds no sign-in.
    static func run() {
        guard let dir = storeDirectory() else { refuse(errno: ENOENT) }
        switch InstanceLock.acquire(in: dir) {
        case .acquired(let lock):
            held = lock
        case .heldElsewhere:
            log.notice("launch: another copy is running; handing over")
            let me = ProcessInfo.processInfo.processIdentifier
            NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .first { $0.processIdentifier != me }?
                .activate()
            exit(0)
        case .failed(let err):
            refuse(errno: err)
        }
        let move = Keychain.moveFromRetiredGroup(login: KeychainStore.login)
        switch move {
        case .moved(let n): log.notice("keychain group move moved=\(n, privacy: .public)")
        case .emptied(let n) where n > 0: log.notice("keychain group move emptied=\(n, privacy: .public)")
        case .emptied: break
        case .incomplete: log.error("keychain group move incomplete; retried at next launch")
        case .partial(let n): log.notice("keychain group move partial copied=\(n, privacy: .public); the Mac is locked, finished at a later launch")
        case .unreadable: log.notice("keychain group move skipped: old group not readable")
        }
    }

    /// The folder `mail.sqlite` lives in (the same path the mailbox window's startup opens).
    static func storeDirectory() -> URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        let dir = support.appendingPathComponent("Farnsworth")
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        return dir
    }

    /// The lock file could not be opened (not another copy): the store could not be written either.
    private static func refuse(errno err: Int32) -> Never {
        log.error("launch: instance lock failed errno=\(err, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = "Farnsworth can't open"
        alert.informativeText = "It couldn't write to its folder in Application Support (\(String(cString: strerror(err)))). Check the disk and its permissions, then open Farnsworth again."
        alert.runModal()
        exit(1)
    }
}
