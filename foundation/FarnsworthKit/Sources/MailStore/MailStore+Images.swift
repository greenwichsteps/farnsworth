import Foundation
import GRDB

extension MailStore {
    // MARK: Inline images (GRE-188 §5.2, §5.3)

    public func upsertInlineImage(_ image: InlineImage) async throws {
        try await dbWriter.write { db in try image.upsert(db) }
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). One message's saved inline
    /// images, keyed by Content-ID, for the reading pane's `cid:` rewrite. A second account's colliding
    /// message id cannot contribute its inline images to this one's rewrite.
    public func inlineImages(forMessage messageID: String, accountId: String) async throws -> [String: InlineImage] {
        try await dbWriter.read { db in
            let rows = try InlineImage.filter(Column("messageId") == messageID && Column("accountId") == accountId)
                .fetchAll(db)
            return Dictionary(rows.map { ($0.contentId, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Every cached inline image path the store still knows about, for the GRE-465 sweep.
    public func inlineImagePaths() async throws -> Set<String> {
        try await dbWriter.read { db in
            Set(try String.fetchAll(db, sql: "SELECT filePath FROM inline_image"))
        }
    }

    // MARK: Trusted image senders (GRE-188 §7.3)
    //
    // Presentation state and device-local, so A-001-clean for the same reason as the threading
    // preference. Addresses are stored trimmed and lowercased: trust is by exact address, compared
    // without case (§7.1).

    public func trustSender(address: String) async throws {
        let normalized = Self.normalizedSenderAddress(address)
        guard !normalized.isEmpty else { return }
        try await dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO image_trusted_sender (address, addedAt) VALUES (?, ?)
                ON CONFLICT(address) DO NOTHING
                """, arguments: [normalized, Date()])
        }
    }

    public func untrustSender(address: String) async throws {
        let normalized = Self.normalizedSenderAddress(address)
        try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM image_trusted_sender WHERE address = ?", arguments: [normalized])
        }
    }

    public func trustedSenders() async throws -> [String] {
        try await dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT address FROM image_trusted_sender ORDER BY address")
        }
    }

    static func normalizedSenderAddress(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
