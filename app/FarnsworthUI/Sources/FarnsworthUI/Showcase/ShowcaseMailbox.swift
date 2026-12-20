import Foundation
import MailStore

/// A made-up mailbox for the marketing site's screenshots (www/site-redesign-design.md, 2026-11-23).
/// Two accounts of ordinary, warm mail, written to `www/showcase-script.md` (founder, 2026-12-18):
/// Nell Kirkham and a cast named for San Francisco's stairways. Every name is invented and every
/// address is at an example.* domain (`ShowcaseMailboxTests` enforces it), so no screenshot can show
/// real mail. Each message sits at a fixed time of day on the seeding day or the day before.
///
/// No nested label: the sidebar lists one by its full path ("Travel/2026 Lisbon"), which a shot beside
/// the site's "Nested labels stay nested" would contradict (final review, 2026-11-23).
///
/// Seeding is idempotent: every write is an upsert keyed by fixed ids.
public enum ShowcaseMailbox {
    public static let accountIDs = ["showcase-personal", "showcase-work"]

    private static let personal = accountIDs[0]
    private static let work = accountIDs[1]
    private static let me = "nell.kirkham@example.com"
    private static let meWork = "nell@example.org"

    /// A fixed time of day, on the seeding day or the day before (www/showcase-script.md): every shot
    /// reads as the same morning whenever it is taken, never "N hours ago".
    enum When {
        case today(Int, Int), yesterday(Int, Int)

        func date(relativeTo now: Date, calendar: Calendar = .current) -> Date {
            let (days, hour, minute): (Int, Int, Int)
            switch self {
            case let .today(h, m): (days, hour, minute) = (0, h, m)
            case let .yesterday(h, m): (days, hour, minute) = (-1, h, m)
            }
            let day = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: now))!
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        }
    }

    private struct Mail {
        let id: String
        let thread: String
        let from: String
        let to: String
        let subject: String
        let snippet: String
        let at: When
        let labels: [String]
        var attachments = false
        var html: String? = nil
    }

    /// False for the real store's directory or anything inside it, so a showcase launch handed that path
    /// by mistake cannot seed sample accounts into real mail. Compared by standardized path components.
    public static func isSafeDirectory(_ dir: URL, realStoreDirectory: URL) -> Bool {
        let candidate = dir.standardizedFileURL.pathComponents
        let real = realStoreDirectory.standardizedFileURL.pathComponents
        return !(candidate.count >= real.count && Array(candidate.prefix(real.count)) == real)
    }

    public static func seed(into store: MailStore) async throws {
        let now = Date()
        // A new store starts with the migrated placeholder account; in a showcase store it holds
        // nothing and would draw as an empty third account. Only an empty, address-less one goes.
        if let placeholder = try await store.accounts().first(where: { $0.id == Account.migratedID }),
           placeholder.email == nil,
           try await store.allMessageIDs(accountId: Account.migratedID).isEmpty {
            try await store.removeAccount(id: Account.migratedID)
        }
        try await store.upsertAccount(Account(
            id: personal, email: me, displayName: "Nell Kirkham", addedAt: now, sortIndex: 0,
            nickname: "Personal", categorizedInbox: true, setupCompletedAt: now))
        try await store.upsertAccount(Account(
            id: work, email: meWork, displayName: "Nell Kirkham", addedAt: now, sortIndex: 1,
            nickname: "Work", setupCompletedAt: now))
        for account in accountIDs {
            // User labels belong to the personal account only, plus one for work: the same names in both
            // would list twice in the unified sidebar, each suffixed with its address.
            try await store.upsertLabels(systemLabels(account) + (account == personal ? userLabels(account) : workLabels(account)))
            try await store.setSyncState(SyncState(historyId: "1", lastFullSyncAt: now, lastDeltaAt: now,
                                                   accountId: account, backfillCompletedAt: now))
        }
        try await write(personalMail, account: personal, now: now, store: store)
        try await write(workMail, account: work, now: now, store: store)
    }

    private static func write(_ mail: [Mail], account: String, now: Date, store: MailStore) async throws {
        let date = { (m: Mail) in m.at.date(relativeTo: now) }
        var threads: [String: Date] = [:]
        for m in mail { threads[m.thread] = max(threads[m.thread] ?? .distantPast, date(m)) }
        try await store.upsertThreads(threads.map { Thread(id: $0.key, lastMessageDate: $0.value, accountId: account) })
        let messages = mail.map { m in
            Message(id: m.id, threadId: m.thread, sender: m.from, toRecipients: m.to, subject: m.subject,
                    snippet: m.snippet, internalDate: date(m), sizeEstimate: 4_000, hasAttachments: m.attachments,
                    messageIdHeader: "<\(m.id)@example.com>", accountId: account)
        }
        let links = mail.flatMap { m in m.labels.map { MessageLabel(messageId: m.id, labelId: $0, accountId: account) } }
        try await store.upsertMessages(messages, labels: links)
        for m in mail {
            let html = m.html ?? "<p>\(m.snippet)</p>"
            try await store.setBody(MessageBody(messageId: m.id, html: html, plain: m.snippet, accountId: account),
                                    messageID: m.id)
        }
    }

    private static func systemLabels(_ account: String) -> [Label] {
        ["INBOX", "SENT", "DRAFT", "STARRED", "UNREAD", "IMPORTANT", "SPAM", "TRASH",
         "CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
            .map { Label(id: $0, name: $0, type: "system", accountId: account) }
    }

    private static func userLabels(_ account: String) -> [Label] {
        [("Label_receipts", "Receipts", "#ffffff", "#16a765"),
         ("Label_travel", "Travel", "#ffffff", "#4986e7"),
         ("Label_family", "Family", "#ffffff", "#e07798"),
         ("Label_reading", "Reading", "#ffffff", "#f691b2")]
            .map { Label(id: $0.0, name: $0.1, type: "user", textColor: $0.2, bgColor: $0.3, accountId: account) }
    }

    private static func workLabels(_ account: String) -> [Label] {
        [Label(id: "Label_projects", name: "Projects", type: "user", textColor: "#ffffff", bgColor: "#fb4c2f", accountId: account)]
    }

    private static let primary = ["INBOX", "CATEGORY_PERSONAL"]

    private static var personalMail: [Mail] {
        [
            Mail(id: "sc-p1", thread: "sc-t-planting", from: "Wren Pemberton <wren.pemberton@example.com>", to: me,
                 subject: "Planting day on the steps", snippet: "We're replanting the beds along the steps on Saturday. Who's in?",
                 at: .yesterday(18, 0), labels: primary),
            Mail(id: "sc-p2", thread: "sc-t-planting", from: "Nell Kirkham <\(me)>", to: "wren.pemberton@example.com",
                 subject: "Re: Planting day on the steps", snippet: "Count me in. I can bring a flat of succulents from the studio.",
                 at: .yesterday(18, 40), labels: ["SENT"]),
            Mail(id: "sc-p3", thread: "sc-t-planting", from: "Wren Pemberton <wren.pemberton@example.com>", to: me,
                 subject: "Re: Planting day on the steps", snippet: "Twelve of us so far. I'll bring the trowels if you can bring coffee.",
                 at: .today(9, 32), labels: primary + ["UNREAD", "IMPORTANT"],
                 html: """
                 <p>Twelve of us so far! I'll bring the trowels if you can bring coffee.</p>
                 <p>We start at nine at the bottom of the steps and should be done by noon. The succulents \
                 will be perfect for the sunny stretch halfway up, where nothing else ever takes.</p>
                 <p>Thank you for doing this again.</p>
                 <p>Wren</p>
                 """),
            Mail(id: "sc-p4", thread: "sc-t-dinner", from: "Ines Macondray <ines.macondray@example.com>", to: me,
                 subject: "Dinner Thursday?", snippet: "There's a new place on Irving with a wood oven. Seven?",
                 at: .today(8, 15), labels: primary + ["UNREAD"]),
            Mail(id: "sc-p5", thread: "sc-t-hike", from: "Teodoro Kirkham <teo.kirkham@example.com>", to: me,
                 subject: "Photos from the hike", snippet: "Took the long way down from the top. The view was worth it.",
                 at: .yesterday(19, 5), labels: primary + ["Label_family"], attachments: true),
            Mail(id: "sc-p6", thread: "sc-t-gloves", from: "Wren Pemberton <wren.pemberton@example.com>", to: me,
                 subject: "Saturday: bring gloves", snippet: "Meet at the bottom of the steps at nine.",
                 at: .yesterday(18, 20), labels: primary + ["STARRED"]),
            Mail(id: "sc-p9", thread: "sc-t-statement", from: "Grand View Credit Union <statements@example.net>", to: me,
                 subject: "Your statement is ready", snippet: "Your monthly statement is available to view.",
                 at: .yesterday(8, 0), labels: ["INBOX", "CATEGORY_UPDATES", "Label_receipts"]),
            Mail(id: "sc-p10", thread: "sc-t-ship", from: "Parcel Post <tracking@example.net>", to: me,
                 subject: "Your package has shipped", snippet: "Your order is on its way and should arrive tomorrow.",
                 at: .today(7, 20), labels: ["INBOX", "CATEGORY_UPDATES"]),
            Mail(id: "sc-p11", thread: "sc-t-album", from: "Pinhole <notify@example.net>", to: me,
                 subject: "Ines shared an album with you", snippet: "Ines added twelve photos to \"Stairway garden\".",
                 at: .yesterday(21, 10), labels: ["INBOX", "CATEGORY_SOCIAL"]),
            Mail(id: "sc-p12", thread: "sc-t-promo", from: "Pacheco Bikes <shop@example.net>", to: me,
                 subject: "New in: commuter bags", snippet: "Waterproof, and they clip to any rack.",
                 at: .yesterday(12, 0), labels: ["INBOX", "CATEGORY_PROMOTIONS"]),
            Mail(id: "sc-p13", thread: "sc-t-list", from: "Inner Sunset Neighbors <neighbors@example.org>", to: me,
                 subject: "Stairway garden: volunteer sign-up", snippet: "Add your name for a shift. Every hour helps.",
                 at: .yesterday(10, 30), labels: ["INBOX", "CATEGORY_FORUMS"]),
            Mail(id: "sc-p14", thread: "sc-t-library", from: "Lincoln Park Library <news@example.net>", to: me,
                 subject: "This week at the library", snippet: "A talk on the city's hidden stairways, and new picks for the book club.",
                 at: .yesterday(16, 30), labels: primary + ["Label_reading"]),
            Mail(id: "sc-p15", thread: "sc-t-coffee", from: "Hawk Hill Coffee <receipts@example.net>", to: me,
                 subject: "Your receipt", snippet: "Thanks for stopping by. Two cortados and a morning bun.",
                 at: .yesterday(9, 10), labels: ["INBOX", "CATEGORY_UPDATES", "Label_receipts"]),
        ]
    }

    private static var workMail: [Mail] {
        [
            Mail(id: "sc-w1", thread: "sc-wt-backyard", from: "Hollis Filbert <hollis.filbert@example.com>", to: meWork,
                 subject: "Re: Backyard plan, second pass", snippet: "The terraced beds are perfect. Can we keep the old lemon tree?",
                 at: .today(8, 47), labels: ["INBOX", "UNREAD", "IMPORTANT"],
                 html: """
                 <p>The terraced beds are perfect, and my kids have already claimed the bench.</p>
                 <p>One question before you finalize: can we keep the old lemon tree? It's not much to look at, \
                 but it was here before we were.</p>
                 <p>Hollis</p>
                 """),
            Mail(id: "sc-w2", thread: "sc-wt-planting", from: "Odile Vulcan <odile@example.org>", to: meWork,
                 subject: "Planting list for the Sutro job", snippet: "Swapped the lavender for salvia, it handles the wind better.",
                 at: .today(7, 58), labels: ["INBOX", "Label_projects"], attachments: true),
            Mail(id: "sc-w3", thread: "sc-wt-pavers", from: "Ruben Sutro <ruben.sutro@example.net>", to: meWork,
                 subject: "Delivery window for the pavers", snippet: "We can drop them Monday between 8 and 10.",
                 at: .today(6, 40), labels: ["INBOX", "STARRED"]),
            Mail(id: "sc-w4", thread: "sc-wt-visit", from: "Odile Vulcan <odile@example.org>", to: meWork,
                 subject: "Saturday site visit?", snippet: "If the pavers land Monday, can we walk the site Saturday morning?",
                 at: .yesterday(15, 45), labels: ["INBOX"]),
        ]
    }
}
