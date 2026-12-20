import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

/// P7 probe (opt-in, `FARNSWORTH_PERF=1`): what one selection change costs at 300 and 3,300 loaded
/// rows. Adapted from the overnight audit's throwaway probe. Prints lines starting "P7 ".
@MainActor
final class SelectionRowsPerfProbeTests: XCTestCase {
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FARNSWORTH_PERF"] == "1", "opt-in: FARNSWORTH_PERF=1")
    }

    /// `twoAccounts` puts every other row in a second account, so All Accounts draws each row's
    /// account-color bar (GRE-208) and its cost is in the numbers.
    private func store(_ n: Int, twoAccounts: Bool = false) async throws -> MailStore {
        let s = try MailStore()
        let accountIDs = twoAccounts ? [Account.migratedID, "second"] : [Account.migratedID]
        if twoAccounts {
            try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0,
                                              setupCompletedAt: .distantPast))
            try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1,
                                              setupCompletedAt: .distantPast))
        }
        for account in accountIDs {
            try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: account),
                                      Label(id: "UNREAD", name: "UNREAD", type: "system", accountId: account),
                                      Label(id: "STARRED", name: "STARRED", type: "system", accountId: account),
                                      Label(id: "Label_1", name: "Travel", type: "user", accountId: account),
                                      Label(id: "Label_2", name: "Receipts", type: "user", accountId: account)])
        }
        var messages: [Message] = [], links: [MessageLabel] = []
        for i in 1...n {
            let account = accountIDs[i % accountIDs.count]
            messages.append(Message(id: "m\(i)", threadId: "t\(i)",
                                    sender: "Person \(i % 97) <p\(i % 97)@example.com>",
                                    subject: "Subject line number \(i) with some words",
                                    snippet: "Snippet text for message \(i), long enough to be truncated in a row",
                                    internalDate: Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(i * 60)),
                                    accountId: account))
            links.append(MessageLabel(messageId: "m\(i)", labelId: "INBOX", accountId: account))
            if i % 3 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "UNREAD", accountId: account)) }
            if i % 5 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "Label_1", accountId: account)) }
            if i % 7 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "Label_2", accountId: account)) }
        }
        try await s.upsertThreads((1...n).map { Thread(id: "t\($0)", accountId: accountIDs[$0 % accountIDs.count]) })
        try await s.upsertMessages(messages)
        try await s.upsertMessageLabels(links)
        return s
    }

    private func coordinator(rows: Int, twoAccounts: Bool = false) async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try await store(rows + 50, twoAccounts: twoAccounts),
                                   scopeDefaults: .transient(), notificationDefaults: .transient(),
                                   focusPauseDefaults: .transient(), focusAccountDirectory: .transient())
        await c.start()
        await c.select(item: inbox)
        while c.list.rows.count < rows {
            let before = c.list.rows.count
            c.listScrolled()
            await c.loadMore()
            if c.list.rows.count == before { break }
        }
        return c
    }

    private static func threadCPU() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1e6
    }

    private func pump(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    func testUnitCosts() async throws {
        var out: [String] = []
        for n in [300, 3300] {
            let c = try await coordinator(rows: n)
            XCTAssertEqual(c.list.rows.count, n)
            c.selectFromList([c.list.rows[n / 2].id])
            let iters = 500
            let start = ContinuousClock.now
            for _ in 0..<iters { _ = MailboxActionAvailability(c) }
            let d = ContinuousClock.now - start
            let us = (Double(d.components.seconds) * 1e6 + Double(d.components.attoseconds) / 1e12) / Double(iters)
            out.append(String(format: "P7 UNIT n=%5d MailboxActionAvailability(c) %8.1f us", n, us))
        }
        print(out.joined(separator: "\n"))
    }

    private struct Composite: View {
        let coordinator: MailboxCoordinator
        let toolbar: Bool
        @FocusState private var pane: MailboxPane?
        var body: some View {
            let base = NavigationSplitView {
                Color.clear
            } content: {
                MailListView(coordinator: coordinator, focusedPane: $pane)
            } detail: {
                Color.clear
            }
            .environment(\.palette, .light)
            if toolbar {
                base.toolbar {
                    MailboxToolbar(coordinator: coordinator, palette: .light,
                                   title: MailboxTitle.of(selection: coordinator.selection, rowCount: coordinator.list.rows.count,
                                                          isSearching: false, truncatedAt: nil, mode: coordinator.listMode))
                }
            } else {
                base
            }
        }
    }

    func testCompositeSelectionCost() async throws {
        var out: [String] = []
        for (toolbar, twoAccounts) in [(false, false), (true, false), (true, true)] {
            for n in [300, 3300] {
                let c = try await coordinator(rows: n, twoAccounts: twoAccounts)
                XCTAssertEqual(c.scopedAccounts.count, twoAccounts ? 2 : 1)
                let host = NSHostingView(rootView: Composite(coordinator: c, toolbar: toolbar))
                host.frame = NSRect(x: 0, y: 0, width: 1300, height: 800)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                host.layoutSubtreeIfNeeded(); pump(0.6); host.layoutSubtreeIfNeeded(); pump(0.2)
                var samples: [Double] = []
                for i in 0..<30 {
                    c.selectFromList([c.list.rows[2 + i % 5].id])
                    let t0 = Self.threadCPU()
                    host.layoutSubtreeIfNeeded()
                    pump(0.03)
                    samples.append(Self.threadCPU() - t0)
                }
                samples.sort()
                out.append(String(format: "P7 COMPOSITE %@ n=%5d selection change median %6.2f ms p90 %6.2f ms",
                                  (toolbar ? (twoAccounts ? "split+toolbar 2 accounts" : "split+toolbar           ")
                                           : "split                   ") as NSString, n, samples[15], samples[27]))
                window.close(); pump(0.1)
            }
        }
        print(out.joined(separator: "\n"))
    }
}
