import FarnsworthUI
import GmailAPI
import UserNotifications
import os

/// GRE-284 step 2: turns the relay's "New mail" push into "Sender: Subject", nothing, or the original
/// placeholder, by asking `PushPeek`. The push's `userInfo` carries `k` (the push key) and `h` (Gmail's
/// history id). Logs one line per push: the first six characters of `k`, the result, a reason and the
/// time taken. Never a title, body, sender, subject, address or history id.
final class NotificationService: UNNotificationServiceExtension {
    fileprivate static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "push")

    private var delivery: Delivery?

    override init() {
        super.init()
        // The extension never reads the app's login keychain (it could ask the user to allow it).
        Keychain.useSharedKeychainOnly()
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let userInfo = request.content.userInfo
        let k = (userInfo["k"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let h = (userInfo["h"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let delivery = Delivery(original: request.content, handler: contentHandler,
                                key: k.map { String($0.prefix(6)) })
        self.delivery = delivery
        guard let k, let h else {
            delivery.finish(.placeholder(reason: "nopayload"))
            return
        }
        let state = PushState(store: SharedPushStore())
        let peek = PushPeek(state: state,
                            currentPaused: { await Self.currentFocusPaused() }, api: livePeekAPI)
        Task {
            let prepared = await peek.prepare(pushKey: k, historyId: h)
            delivery.finish(prepared.result, userInfo: prepared.userInfo, commit: prepared.commit,
                            sound: { state.claimSound(at: Date()).notificationSound })
        }
    }

    /// What the Focus filter pauses now, asked of macOS here because its `perform()` runs only in a
    /// running app (ruling R8). Bounded to 1 s; nil (no answer, an error, the bound) makes `PushPeek`
    /// use the saved set. Asked at most once per push, and only for a known key while the app is not
    /// running, so this logs at most one line per push: the source and a count, never an id.
    private static func currentFocusPaused() async -> Set<String>? {
        let answer = await PushPeek.bounded(within: .seconds(1)) {
            (try? await PauseAccountsFocusFilter.current)?.pausedIDs
        }
        if let answer {
            log.notice("focus source=current paused=\(answer.count, privacy: .public)")
        } else {
            log.notice("focus source=saved")
        }
        return answer
    }

    override func serviceExtensionTimeWillExpire() {
        delivery?.finish(.placeholder(reason: "timeout"))
    }
}

/// The content handler, called exactly once: whichever of the peek and the expiry answers first
/// delivers, and the other finds the handler gone. The winner's `commit` (the peek's cursor move)
/// runs under the lock BEFORE the handler, since the system may end the extension once it has the
/// content; a peek that lost to the expiry never commits, so its mail is named by the next push.
/// An `NSLock` guards it, since the peek's task and the system's expiry call arrive on different
/// threads; the handler and the original content are only touched under that lock, which is what
/// the `@unchecked Sendable` promises.
private final class Delivery: @unchecked Sendable {
    private let lock = NSLock()
    private let original: UNNotificationContent
    private var handler: ((UNNotificationContent) -> Void)?
    private let started = ContinuousClock.now
    /// The first six characters of the push key, or nil when the push carried none.
    private let key: String?

    init(original: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void, key: String?) {
        self.original = original
        self.handler = handler
        self.key = key
    }

    /// `sound` is asked only for a banner that names mail, so the placeholder, which also answers changes
    /// that are not new mail, stays silent (review 2026-12-18, 5 #3). The push itself carries none.
    /// `userInfo` is what a click opens, added to the push's own keys (5 #2).
    func finish(_ result: PeekResult, userInfo: [String: String] = [:], commit: () -> Void = {},
                sound: () -> UNNotificationSound? = { nil }) {
        lock.lock()
        defer { lock.unlock() }
        guard let handler else { return }
        self.handler = nil
        commit()

        let content: UNNotificationContent
        let name: String
        var reason = "-"
        switch result {
        case let .show(title, body):
            name = "show"
            if let copy = original.mutableCopy() as? UNMutableNotificationContent {
                copy.title = title
                copy.body = body
                copy.sound = sound()
                copy.userInfo.merge(userInfo) { _, new in new }
                content = copy
            } else {
                content = original
            }
        case .empty:
            name = "empty"
            content = UNNotificationContent()
        case let .suppressed(r):
            name = "empty"
            reason = r
            content = UNNotificationContent()
        case let .placeholder(r):
            name = "placeholder"
            reason = r
            content = original
        }

        let elapsed = ContinuousClock.now - started
        let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        if let k = self.key {
            NotificationService.log.notice("push peek k=\(k, privacy: .public) result=\(name, privacy: .public) reason=\(reason, privacy: .public) ms=\(ms, privacy: .public)")
        } else {
            NotificationService.log.notice("push peek result=\(name, privacy: .public) reason=\(reason, privacy: .public) ms=\(ms, privacy: .public)")
        }
        handler(content)
    }
}
