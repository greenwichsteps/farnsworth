import Foundation
import MailStore

/// Deterministic fixture mail for FarnsworthUI tests and (later) GRE-256 screenshots.
/// Content constraint (same family as CLAIMS.md): every sender and subject is invented.
/// None names a real person, or a real company in a way a reader could take as a
/// customer, partner, or endorsement.
public enum DemoSeed {
    /// Fixed reference so RelativeDate output is identical on every run.
    public static let referenceDate = Date(timeIntervalSince1970: 1_755_000_000)   // 2025-08-12T...

    private struct Spec {
        let thread: String
        let category: MailCategory
        let sender: String
        let subject: String
        let snippet: String
        let ageHours: Double
        let unread: Bool
        let extraReplies: Int
    }

    private static let specs: [Spec] = [
        .init(thread: "d-primary-1", category: .primary, sender: "Ada Pyrewood <ada@lanternworks.example>",
              subject: "Notes from the planning sync", snippet: "Pulling the three threads together before Friday.",
              ageHours: 2, unread: true, extraReplies: 2),
        .init(thread: "d-primary-2", category: .primary, sender: "Milo Fenwick <milo@harborline.example>",
              subject: "Re: invoice question", snippet: "That lines up with what I had, thanks for checking.",
              ageHours: 27, unread: false, extraReplies: 1),
        .init(thread: "d-primary-3", category: .primary, sender: "Priya Sundaresan <priya@driftwork.example>",
              subject: "Draft for review", snippet: "Left a few comments in the second half.",
              ageHours: 96, unread: false, extraReplies: 0),
        .init(thread: "d-social-1", category: .social, sender: "Fernweh <no-reply@fernweh.example>",
              subject: "3 people mentioned you", snippet: "See what they said in the thread.",
              ageHours: 5, unread: true, extraReplies: 0),
        .init(thread: "d-social-2", category: .social, sender: "Coasters Club <hello@coasters.example>",
              subject: "Your weekend digest", snippet: "New posts from groups you follow.",
              ageHours: 30, unread: false, extraReplies: 0),
        .init(thread: "d-promo-1", category: .promotions, sender: "Tidewater Goods <deals@tidewater.example>",
              subject: "A quiet sale, this week only", snippet: "Nothing loud, just fewer digits on the tag.",
              ageHours: 8, unread: false, extraReplies: 0),
        .init(thread: "d-promo-2", category: .promotions, sender: "Kelp & Co <news@kelpandco.example>",
              subject: "New in: the autumn set", snippet: "Three pieces we have been sitting on all summer.",
              ageHours: 52, unread: true, extraReplies: 0),
        .init(thread: "d-updates-1", category: .updates, sender: "Signalbox <alerts@signalbox.example>",
              subject: "Your receipt", snippet: "Order confirmed and on its way.",
              ageHours: 12, unread: false, extraReplies: 0),
        .init(thread: "d-updates-2", category: .updates, sender: "Meterline <billing@meterline.example>",
              subject: "Statement ready", snippet: "August is available to download.",
              ageHours: 70, unread: false, extraReplies: 0),
        .init(thread: "d-forums-1", category: .forums, sender: "Ridgeline List <list@ridgeline.example>",
              subject: "[ridgeline] trailhead access", snippet: "Reposting the gate code for the season.",
              ageHours: 20, unread: true, extraReplies: 3),
        .init(thread: "d-forums-2", category: .forums, sender: "Makers Guild <digest@makersguild.example>",
              subject: "[makers] weekly thread", snippet: "What is on your bench this week?",
              ageHours: 44, unread: false, extraReplies: 1),
    ]

    public static func populate(_ store: MailStore) async throws {
        try await store.upsertLabels([
            Label(id: "INBOX", name: "INBOX", type: "system"),
            Label(id: "UNREAD", name: "UNREAD", type: "system"),
            Label(id: "STARRED", name: "STARRED", type: "system"),
            Label(id: "CATEGORY_PERSONAL", name: "CATEGORY_PERSONAL", type: "system"),
            Label(id: "CATEGORY_SOCIAL", name: "CATEGORY_SOCIAL", type: "system"),
            Label(id: "CATEGORY_PROMOTIONS", name: "CATEGORY_PROMOTIONS", type: "system"),
            Label(id: "CATEGORY_UPDATES", name: "CATEGORY_UPDATES", type: "system"),
            Label(id: "CATEGORY_FORUMS", name: "CATEGORY_FORUMS", type: "system"),
            Label(id: "Label_Work", name: "Work", type: "user"),
            Label(id: "Label_Personal", name: "Personal", type: "user"),
        ])

        try await store.upsertThreads(specs.map { Thread(id: $0.thread) })

        var messages: [Message] = []
        var assoc: [MessageLabel] = []

        for spec in specs {
            let count = 1 + spec.extraReplies
            for i in 0 ..< count {
                let id = "\(spec.thread)-m\(i)"
                let date = referenceDate.addingTimeInterval(-(spec.ageHours * 3600) + Double(i) * 600)
                messages.append(Message(id: id, threadId: spec.thread,
                                        sender: i == 0 ? spec.sender : "Reply Author <reply@driftwork.example>",
                                        subject: i == 0 ? spec.subject : "Re: \(spec.subject)",
                                        snippet: spec.snippet, internalDate: date))
                // `Account.migratedID`: this fixture is single-account, matching the `Message`/`Thread`/
                // `Label` rows above, which all take the migrated account by their own default.
                assoc.append(MessageLabel(messageId: id, labelId: "INBOX", accountId: Account.migratedID))
                if spec.category != .primary {
                    assoc.append(MessageLabel(messageId: id, labelId: spec.category.labelID, accountId: Account.migratedID))
                }
                if spec.unread {
                    assoc.append(MessageLabel(messageId: id, labelId: "UNREAD", accountId: Account.migratedID))
                }
            }
        }

        try await store.upsertMessages(messages)
        try await store.upsertMessageLabels(assoc)
        for spec in specs {
            let body = "\(spec.snippet)\n\nThis is demo content for layout only.\n"
            try await store.setBody(MessageBody(messageId: "\(spec.thread)-m0", html: nil, plain: body),
                                    messageID: "\(spec.thread)-m0")
        }
    }
}
