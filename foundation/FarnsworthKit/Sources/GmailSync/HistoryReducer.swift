import GmailAPI

public enum HistoryReducer {
    public static func reduce(_ records: [GmailHistoryRecord]) -> (added: Set<String>, deleted: Set<String>, changed: Set<String>) {
        var added = Set<String>(), deleted = Set<String>(), changed = Set<String>()
        for r in records {
            for a in r.messagesAdded ?? [] { added.insert(a.message.id) }
            for l in r.labelsAdded ?? [] { changed.insert(l.message.id) }
            for l in r.labelsRemoved ?? [] { changed.insert(l.message.id) }
            for d in r.messagesDeleted ?? [] { deleted.insert(d.message.id); added.remove(d.message.id) }
        }
        changed.subtract(added)     // added re-ingests anyway
        changed.subtract(deleted)   // a delete supersedes a label change
        return (added, deleted, changed)
    }
}
