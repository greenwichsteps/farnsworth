/// ⌘1…⌘9 over the sidebar's system mailboxes, the way Apple Mail numbers its favourites.
///
/// Numbered by POSITION rather than from a hardcoded list, so the digits follow whichever system
/// mailboxes actually synced instead of pointing at rows that are not there. The one thing position
/// cannot survive is a row that comes and goes while the app runs: `SidebarModel.systemOrder` puts the
/// Outbox between Sent and Drafts and shows it only while a send is queued, so raw indexing made ⌘4
/// mean Outbox and shifted Drafts, All Mail, Important, Spam and Trash by one digit mid-session
/// (GRE-440 review, I5). Transient rows are skipped and consume no digit.
enum GoMenuNumbering {
    struct Entry: Identifiable, Equatable, Sendable {
        let item: SidebarItem
        /// Nil for a transient row, and for everything past the ninth mailbox — which is precisely
        /// why Go to Folder… (⇧⌘O) exists.
        let digit: Int?
        var id: SidebarItem { item }
    }

    static func number(_ items: [SidebarItem]) -> [Entry] {
        var next = 1
        return items.map { item in
            guard !item.isTransient, next <= 9 else { return Entry(item: item, digit: nil) }
            defer { next += 1 }
            return Entry(item: item, digit: next)
        }
    }
}
