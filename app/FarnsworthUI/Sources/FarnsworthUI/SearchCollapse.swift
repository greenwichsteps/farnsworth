import MailStore

/// Conversations for a set of matched messages (GRE-448 §8.1).
///
/// Search matches MESSAGES. With threading on, the list shows the conversations those messages belong
/// to, once each. This lived in the app target's `LiveSearch` while every list was threaded; it moved
/// here so the search can report messages and only conversation mode collapses them.
enum SearchCollapse {
    /// Distinct thread refs, in the order each thread's first matched message appears. A message ref
    /// with no entry in `threadOf` (not in the store) is skipped. Recency is not decided here:
    /// `MailStore.threadSummaries(refs:)` sorts, as it does for every list.
    ///
    /// `threadOf` is keyed by the message's own (account, id) pair, not the bare id (GRE-205 bare-id
    /// scoping): a bare-id dictionary could not tell B's message "M" from A's, so a collapse keyed that
    /// way would resolve either one to whichever account's thread id happened to be written last.
    /// Keying by the pair means a ref only ever resolves through its OWN account's entry.
    static func threadRefs(messages refs: [MessageRef], threadOf: [MessageRef: String]) -> [MessageRef] {
        var seen = Set<MessageRef>()
        return refs.compactMap { ref in threadOf[ref].map { MessageRef(accountId: ref.accountId, id: $0) } }
            .filter { seen.insert($0).inserted }
    }
}
