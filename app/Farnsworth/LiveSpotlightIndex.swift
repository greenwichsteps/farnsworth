import AppKit
import CoreSpotlight
import FarnsworthUI
import MailStore

/// The only thing in the app that writes to Spotlight (GRE-578). `FarnsworthUI.SpotlightIndexer`
/// decides what goes in and when; this delivers it to the default index, which belongs to this app.
///
/// The index is fetched at each call rather than stored, as `LiveNotifications` does with its centre:
/// `CSSearchableIndex` is not `Sendable`, and the process-wide default is safe to call from anywhere.
struct LiveSpotlightIndex: SpotlightIndexing {
    func index(_ items: [SpotlightItem]) async throws {
        guard !items.isEmpty else { return }
        try await CSSearchableIndex.default().indexSearchableItems(items.map { $0.searchableItem() })
    }

    func delete(identifiers: [String]) async throws {
        guard !identifiers.isEmpty else { return }
        try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers)
    }

    func deleteAccount(_ accountId: String) async throws {
        try await CSSearchableIndex.default()
            .deleteSearchableItems(withDomainIdentifiers: [SpotlightIdentity.domain(for: accountId)])
    }

    /// Everything this app put in Spotlight: the default index is per app, so this cannot touch any
    /// other app's items (Apple Mail's included).
    func deleteAll() async throws {
        try await CSSearchableIndex.default().deleteAllSearchableItems()
    }
}

/// Where a clicked Spotlight result goes (GRE-578): the same route as a notification tap
/// (`MailboxCoordinator.openFromNotification`), once the mailbox is ready.
///
/// A result clicked while Farnsworth is NOT running launches it, and the click arrives long before the
/// session exists, so it is held here and opened when the session reaches `.ready`. Two routes can
/// deliver one click (AppKit's `application(_:continue:...)` and SwiftUI's `onContinueUserActivity`;
/// which one a SwiftUI app gets is on the live-check list), so the same message arriving twice within
/// two seconds is opened once.
///
/// **No test can reach this** (it needs a real `NSApplication` and a real Spotlight click). The
/// decision it makes, whether the result is still current, is `SpotlightIndexer.resultOpened`, which
/// is tested.
@MainActor final class SpotlightOpenTarget {
    weak var session: SessionModel?
    var indexer: SpotlightIndexer?
    private var pending: MessageRef?
    private var lastReceived: (ref: MessageRef, at: Date)?

    func receive(_ ref: MessageRef) {
        if let last = lastReceived, last.ref == ref, Date().timeIntervalSince(last.at) < 2 { return }
        lastReceived = (ref, Date())
        pending = ref
        flush()
    }

    /// Opens the held result if everything it needs exists yet; otherwise keeps it for the next call
    /// (the store opening, or the session becoming ready).
    func flush() {
        guard let ref = pending, let indexer, case .ready(let coordinator)? = session?.phase else { return }
        pending = nil
        NSApp.activate()
        Task {
            guard await indexer.resultOpened(ref) else { return }
            await coordinator.openFromNotification(messageID: ref.id, accountId: ref.accountId)
        }
    }
}
