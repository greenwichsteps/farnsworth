import XCTest
@testable import FarnsworthUI
import MailStore

/// Responsiveness pass, 2026-12-04: arrowing onto a conversation whose body was not stored waited 150 to
/// 260 ms for Gmail after the pane showed. Opening one now fetches the missing bodies of its neighbours
/// in the background (`prefetchBelow` rows down, `prefetchAbove` up), so the next open finds them stored.
@MainActor
final class BodyPrefetchTests: XCTestCase {
    /// Counts fetches per message and holds each open for `delay`.
    final class CountingBodyFetch: BodyFetching, @unchecked Sendable {
        let store: MailStore
        let delay: Duration
        /// A slower fetch for these messages, so a test can catch one in flight.
        var slow: [String: Duration] = [:]
        private let lock = NSLock()
        private var _counts: [String: Int] = [:]
        var counts: [String: Int] { lock.withLock { _counts } }
        init(store: MailStore, delay: Duration = .zero) { self.store = store; self.delay = delay }
        func fetchBody(messageID: String, accountId: String) async {
            lock.withLock { _counts[messageID, default: 0] += 1 }
            let wait = slow[messageID] ?? delay
            if wait > .zero { try? await Task.sleep(for: wait) }
            try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: "body \(messageID)"),
                                     messageID: messageID)
        }
    }

    /// Eight one-message conversations in the Inbox, t1 newest, so the list reads t1 ... t8. `stored`
    /// already have their bodies.
    private func inbox(stored: Set<String> = []) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        let n = 1...8
        try await s.upsertThreads(n.map { Thread(id: "t\($0)") })
        try await s.upsertMessages(n.map {
            Message(id: "m\($0)", threadId: "t\($0)", sender: "a@x.com", subject: "S\($0)", snippet: "hi",
                    internalDate: Date(timeIntervalSince1970: Double(1000 - $0)))
        })
        try await s.upsertMessageLabels(n.map { MessageLabel(messageId: "m\($0)", labelId: "INBOX") })
        for id in stored {
            try await s.setBody(MessageBody(messageId: id, html: nil, plain: "kept"), messageID: id)
        }
        return s
    }

    func testOpeningPrefetchesTheNeighboursMissingBodies() async throws {
        let s = try await inbox()
        let fetch = CountingBodyFetch(store: s)
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        XCTAssertEqual(Array(c.list.rows.map(\.id).prefix(3)), [.thread("t1"), .thread("t2"), .thread("t3")])
        await c.select(.thread("t3"))
        await c.bodyPrefetch?.value
        XCTAssertEqual(Set(fetch.counts.keys), ["m3", "m2", "m4", "m5", "m6"],
                       "the open one, one above and three below; nothing further")
        XCTAssertEqual(Set(fetch.counts.values), [1])
    }

    func testAStoredNeighbourIsNotFetchedAgain() async throws {
        let s = try await inbox(stored: ["m4", "m2"])
        let fetch = CountingBodyFetch(store: s)
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        await c.select(.thread("t3"))
        await c.bodyPrefetch?.value
        XCTAssertEqual(Set(fetch.counts.keys), ["m3", "m5", "m6"])
    }

    /// Arrowing down onto a row whose body the prefetch is still fetching waits for that request rather
    /// than asking Gmail a second time.
    func testOpeningARowBeingPrefetchedDoesNotFetchItTwice() async throws {
        let s = try await inbox()
        let fetch = CountingBodyFetch(store: s, delay: .milliseconds(20))
        fetch.slow = ["m2": .milliseconds(400)]   // still in flight when t2 is opened
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        await c.select(.thread("t1"))
        await c.select(.thread("t2"))
        await c.bodyPrefetch?.value
        XCTAssertEqual(fetch.counts["m2"], 1, "m2 was being prefetched when it was opened")
        guard case .plain(let text, _) = c.reading.messages.first?.body else { return XCTFail("no body shown") }
        XCTAssertEqual(text, "body m2")
    }
    /// The prefetch waits for the pane (open probe, 2026-12-30): started first, its store reads queued
    /// ahead of the open's own, and the conversation the user asked for shows after its neighbours were
    /// planned. A neighbour's fetch begins only once the pane holds the opened conversation.
    func testNeighboursAreFetchedOnlyOnceThePaneShowsTheOpenedConversation() async throws {
        let s = try await inbox(stored: ["m3"])
        let fetch = OrderingBodyFetch(store: s)
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        fetch.paneTarget = { await MainActor.run { c.reading.target } }
        await c.start()
        await c.select(.thread("t3"))
        await c.bodyPrefetch?.value
        XCTAssertFalse(fetch.seen.isEmpty, "the neighbours were fetched")
        for (id, pane) in fetch.seen {
            XCTAssertEqual(pane, .thread("t3"), "\(id) was fetched before the pane showed t3")
        }
    }

    /// Notes, for each fetch, what the reading pane held as it began.
    final class OrderingBodyFetch: BodyFetching, @unchecked Sendable {
        let store: MailStore
        var paneTarget: (@Sendable () async -> MailTarget?)?
        private let lock = NSLock()
        private var _seen: [(String, MailTarget?)] = []
        var seen: [(String, MailTarget?)] { lock.withLock { _seen } }
        init(store: MailStore) { self.store = store }
        func fetchBody(messageID: String, accountId: String) async {
            let pane = await paneTarget?()
            lock.withLock { _seen.append((messageID, pane)) }
            try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: "body \(messageID)"),
                                     messageID: messageID)
        }
    }
}
