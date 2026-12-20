import XCTest
@testable import FarnsworthUI
import MailStore

/// Opening mail whose body Gmail has not sent yet (founder, 2026-09-29): the pane went on showing the
/// PREVIOUS email for as long as the fetch took, 9 seconds on one message, which read as the app
/// stalling. The conversation now shows at once, a body still downloading says so, and it fills in
/// place when it lands.
@MainActor
final class ReadingPaneLoadingStateTests: XCTestCase {
    /// Holds every fetch until `release()`, then saves a body. Counts fetches started, so a test can
    /// look at the pane WHILE one is in flight.
    final class GatedBodyFetch: BodyFetching, @unchecked Sendable {
        let store: MailStore
        let saves: Bool
        private let lock = NSLock()
        private var started = 0
        private var ids: [String] = []
        private var released = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(store: MailStore, saves: Bool = true) { self.store = store; self.saves = saves }
        var startedCount: Int { lock.withLock { started } }
        var startedIDs: [String] { lock.withLock { ids } }
        func fetchBody(messageID: String, accountId: String) async {
            lock.withLock { started += 1; ids.append(messageID) }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let go = lock.withLock { () -> Bool in
                    if released { return true }
                    waiting.append(c); return false
                }
                if go { c.resume() }
            }
            guard saves else { return }
            try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: "fetched \(messageID)"),
                                     messageID: messageID)
        }
        func release() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                released = true; defer { waiting = [] }; return waiting
            }
            all.forEach { $0.resume() }
        }
    }

    /// Thread t1: m1 has a body stored, m2 has none. Thread t2: one message with a body.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@x.com", subject: "First", snippet: "one",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t1", sender: "b@x.com", subject: "First", snippet: "two",
                    internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "n1", threadId: "t2", sender: "c@x.com", subject: "Second", snippet: "three",
                    internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels(["m1", "m2", "n1"].map { MessageLabel(messageId: $0, labelId: "INBOX") })
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "stored m1"), messageID: "m1")
        try await s.setBody(MessageBody(messageId: "n1", html: nil, plain: "stored n1"), messageID: "n1")
        return s
    }

    private func waitForFetch(_ fetch: GatedBodyFetch) async throws {
        var waited = 0
        while fetch.startedCount == 0, waited < 2000 { try await Task.sleep(for: .milliseconds(1)); waited += 1 }
        XCTAssertGreaterThan(fetch.startedCount, 0, "the fetch never started")
    }

    func testThePaneShowsTheConversationWhileItsBodyIsStillDownloading() async throws {
        let s = try await store()
        let fetch = GatedBodyFetch(store: s)
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        c.selectFromList(.thread("t1"))
        let open = Task { await c.loadOpened(.thread("t1")) }
        try await waitForFetch(fetch)

        // Mid-fetch: the NEW conversation is on screen, the stored body shown, the missing one loading.
        XCTAssertEqual(c.reading.target, .thread("t1"))
        XCTAssertEqual(c.reading.message("m1")?.body, .plain(visible: "stored m1", quoted: nil))
        XCTAssertEqual(c.reading.message("m2")?.body, .loading)
        let expandedBefore = c.reading.expanded
        let loadsBefore = c.reading.committedLoads

        fetch.release()
        await open.value
        XCTAssertEqual(c.reading.message("m2")?.body, .plain(visible: "fetched m2", quoted: nil))
        // Filled IN PLACE: no second load, so what the user expanded or scrolled is left alone.
        XCTAssertEqual(c.reading.committedLoads, loadsBefore)
        XCTAssertEqual(c.reading.expanded, expandedBefore)
        XCTAssertTrue(c.reading.loadingBodyIDs.isEmpty)
    }

    /// A fetch that saves nothing (Gmail failed) must not leave an empty message that looks like mail
    /// with nothing in it, nor a spinner that never stops.
    func testABodyThatNeverArrivesSaysSo() async throws {
        let s = try await store()
        let fetch = GatedBodyFetch(store: s, saves: false)
        fetch.release()
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.message("m2")?.body, .unavailable)
        XCTAssertEqual(c.reading.message("m1")?.body, .plain(visible: "stored m1", quoted: nil))
    }

    /// Opening another conversation while the first one's body downloads: the late body must not land
    /// on the conversation now on screen, and the pane must be the second one's.
    func testALateBodyNeverLandsOnTheNextConversation() async throws {
        let s = try await store()
        let fetch = GatedBodyFetch(store: s)
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        c.selectFromList(.thread("t1"))
        let first = Task { await c.loadOpened(.thread("t1")) }
        try await waitForFetch(fetch)

        await c.select(.thread("t2"))   // n1's body is stored, so this needs no fetch
        fetch.release()
        await first.value

        XCTAssertEqual(c.reading.target, .thread("t2"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["n1"])
        XCTAssertEqual(c.reading.message("n1")?.body, .plain(visible: "stored n1", quoted: nil))
    }

    /// Live, 2026-10-16: a reply arriving in the OPEN conversation appeared with its header and no body,
    /// until the user clicked away and back. Sync stores only metadata, and bodies were fetched only on
    /// open, so the refresh that added the reply never asked for its body.
    func testAReplyArrivingInTheOpenConversationGetsItsBody() async throws {
        let s = try await store()
        let fetch = GatedBodyFetch(store: s)
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        await c.select(.thread("t2"))                       // n1's body is stored: nothing of t2 to fetch
        // (t1 next to it is prefetched, m2 having no body: responsiveness pass, 2026-12-04.)
        XCTAssertFalse(fetch.startedIDs.contains("n1"))

        // The reply lands (a delta writes metadata only), and the tick brings it into the pane.
        try await s.upsertMessages([Message(id: "n2", threadId: "t2", sender: "d@x.com", subject: "Re: Second",
                                            snippet: "reply", internalDate: Date(timeIntervalSince1970: 4))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "n2", labelId: "INBOX")])
        await c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(c.reading.message("n2")?.body, .loading, "the reply's body did not say it was loading")

        try await waitForFetch(fetch)
        fetch.release()
        var waited = 0
        while c.reading.message("n2")?.body == .loading, waited < 2000 {
            try await Task.sleep(for: .milliseconds(1)); waited += 1
        }
        XCTAssertEqual(c.reading.message("n2")?.body, .plain(visible: "fetched n2", quoted: nil))
        XCTAssertEqual(c.reading.message("n1")?.body, .plain(visible: "stored n1", quoted: nil))
        XCTAssertTrue(c.reading.loadingBodyIDs.isEmpty)
    }
}
