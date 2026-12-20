import Foundation
import GRDB

public struct MessageBody: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "message_body"
    public var messageId: String
    /// Which account's mail this belongs to (GRE-205). Defaulted so every existing caller is
    /// unchanged while there is one account; the sync supplies it once there are two.
    public var accountId: String
    public var html: String?
    public var plain: String?
    public var cachedAt: Date
    /// When a body fetch last looked for this message's inline images (GRE-188 §5.2). `BodyFetcher` sets
    /// it on every fetch; NULL means the body was cached before GRE-188.
    public var inlineImagesCheckedAt: Date?

    /// GRE-382: the invitation's `.ics` text (untrusted, capped by `BodyFetcher`), its `UID` and `SEQUENCE`
    /// (nil when it did not parse), and when a fetch last looked (NULL = cached before this).
    public var calendar: String?
    public var calendarUID: String?
    public var calendarSequence: Int?
    public var calendarCheckedAt: Date?

    public init(messageId: String, html: String? = nil, plain: String? = nil, cachedAt: Date = Date(),
                inlineImagesCheckedAt: Date? = nil, accountId: String = Account.migratedID,
                calendar: String? = nil, calendarUID: String? = nil, calendarSequence: Int? = nil,
                calendarCheckedAt: Date? = nil) {
        self.calendar = calendar; self.calendarUID = calendarUID
        self.calendarSequence = calendarSequence; self.calendarCheckedAt = calendarCheckedAt
        self.accountId = accountId
        self.messageId = messageId; self.html = html; self.plain = plain; self.cachedAt = cachedAt
        self.inlineImagesCheckedAt = inlineImagesCheckedAt
    }

    /// The catch-up rule (GRE-188 §5.2): a body cached before GRE-188 whose HTML embeds `cid:` images is
    /// fetched once more on its next open, so its images get saved. After any fetch has run, a `cid:`
    /// that matches no part (normal in quoted replies) never causes another.
    public var needsInlineImageFetch: Bool {
        inlineImagesCheckedAt == nil && html?.range(of: "cid:", options: .caseInsensitive) != nil
    }

    /// GRE-382 catch-up: a body cached before invitations were kept is fetched once more on open, if the
    /// message is recent enough for its invitation to still matter.
    public func needsCalendarCheck(internalDate: Date?, now: Date = Date()) -> Bool {
        guard calendarCheckedAt == nil, let internalDate else { return false }
        return now.timeIntervalSince(internalDate) < 60 * 86_400
    }
}
