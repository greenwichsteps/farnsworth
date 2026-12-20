import Foundation
import MailStore

/// GRE-384: two accounts with the same Inbox shape, all unread: one plain message, one Social, one
/// Promotions, in threads "a-plain", "a-social", "a-promo" (first account) and "b-..." (second).
/// Both accounts are already set up (`setupCompletedAt` set) so no Account Added sheet is pending.
enum CategorizedInboxFixture {
    static let both: Set<String> = [Account.migratedID, "second"]

    static func store() async throws -> MailStore {
        let s = try MailStore()
        let labels = ["INBOX", "UNREAD", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES",
                      "CATEGORY_FORUMS"]
        for (index, account) in [Account.migratedID, "second"].enumerated() {
            try await s.upsertAccount(Account(id: account, email: "\(account)@x.com", sortIndex: index,
                                              setupCompletedAt: Date(timeIntervalSince1970: 1)))
            try await s.upsertLabels(labels.map { Label(id: $0, name: $0, type: "system", accountId: account) })
            let prefix = index == 0 ? "a" : "b"
            for (offset, kind) in ["plain", "social", "promo"].enumerated() {
                let thread = "\(prefix)-\(kind)"
                try await s.upsertThreads([Thread(id: thread, accountId: account)])
                try await s.upsertMessages([Message(id: "\(thread)-m", threadId: thread, sender: "x@y.com",
                                                    subject: thread,
                                                    internalDate: Date(timeIntervalSince1970: Double(100 * index + offset)),
                                                    accountId: account)])
                var links = [MessageLabel(messageId: "\(thread)-m", labelId: "INBOX", accountId: account),
                             MessageLabel(messageId: "\(thread)-m", labelId: "UNREAD", accountId: account)]
                if kind == "social" {
                    links.append(MessageLabel(messageId: "\(thread)-m", labelId: "CATEGORY_SOCIAL", accountId: account))
                }
                if kind == "promo" {
                    links.append(MessageLabel(messageId: "\(thread)-m", labelId: "CATEGORY_PROMOTIONS", accountId: account))
                }
                try await s.upsertMessageLabels(links)
            }
        }
        return s
    }

    static func categorize(_ s: MailStore, _ account: String, _ tabs: Set<MailCategory>) async throws {
        try await s.saveAccountSetup(id: account, nickname: nil, categorizedInbox: true,
                                     splitCategories: tabs, completedAt: Date())
    }

    static func uncategorize(_ s: MailStore, _ account: String) async throws {
        try await s.saveAccountSetup(id: account, nickname: nil, categorizedInbox: false,
                                     splitCategories: Set(MailCategory.splittable), completedAt: Date())
    }
}
