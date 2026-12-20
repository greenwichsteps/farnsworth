/// One row the conversation view draws (GRE-447).
enum ConversationItem: Equatable, Identifiable, Sendable {
    case collapsed(String)
    case expanded(String)
    /// Two or more consecutive collapsed, read messages hidden behind a count.
    case fold([String])

    var id: String {
        switch self {
        case .collapsed(let id), .expanded(let id): return id
        case .fold(let ids): return "fold:" + (ids.first ?? "")
        }
    }

    var isFold: Bool {
        if case .fold = self { return true }
        return false
    }
}

/// Which messages of a conversation show as rows, open messages, or a fold (GRE-447 spec §6).
///
/// Pure, so every rule is a unit test rather than something to check by eye in a long thread.
enum ConversationLayout {
    /// `messageIDs` are oldest first. The first message and the last two never fold; only collapsed,
    /// read, unrevealed messages can; and only a run of two or more folds, since hiding one message
    /// behind a count saves nothing.
    static func items(messageIDs ids: [String], expanded: Set<String>, unread: Set<String>,
                      revealed: Set<String>) -> [ConversationItem] {
        let n = ids.count
        var out: [ConversationItem] = []
        var run: [String] = []

        func isFoldable(_ i: Int) -> Bool {
            let isProtected = n < 3 || i == 0 || i >= n - 2
            let id = ids[i]
            return !isProtected && !expanded.contains(id) && !unread.contains(id) && !revealed.contains(id)
        }
        func endRun() {
            if run.count >= 2 {
                out.append(.fold(run))
            } else {
                out.append(contentsOf: run.map { ConversationItem.collapsed($0) })
            }
            run = []
        }

        for i in ids.indices {
            if isFoldable(i) {
                run.append(ids[i])
                continue
            }
            endRun()
            out.append(expanded.contains(ids[i]) ? .expanded(ids[i]) : .collapsed(ids[i]))
        }
        endRun()
        return out
    }
}
