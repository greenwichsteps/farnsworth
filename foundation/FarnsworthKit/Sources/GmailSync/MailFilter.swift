import GmailAPI

/// Domain representation of a Gmail server-side filter, decoupled from the wire model.
public struct MailFilter: Sendable, Equatable {
    public var id: String?
    public var criteria: Criteria
    public var action: Action

    public struct Criteria: Sendable, Equatable {
        public var from: String?
        public var to: String?
        public var subject: String?
        public var query: String?
        public var negatedQuery: String?
        public var hasAttachment: Bool?
        public var excludeChats: Bool?
        public var size: Int?
        public var sizeComparison: String?
        public init(from: String? = nil, to: String? = nil, subject: String? = nil,
                    query: String? = nil, negatedQuery: String? = nil, hasAttachment: Bool? = nil,
                    excludeChats: Bool? = nil, size: Int? = nil, sizeComparison: String? = nil) {
            self.from = from; self.to = to; self.subject = subject; self.query = query
            self.negatedQuery = negatedQuery; self.hasAttachment = hasAttachment
            self.excludeChats = excludeChats; self.size = size; self.sizeComparison = sizeComparison
        }
    }
    public struct Action: Sendable, Equatable {
        public var addLabelIds: [String]
        public var removeLabelIds: [String]
        public var forward: String?
        /// Actions (and criteria) Gmail sent that the API does not model, and which this app therefore cannot
        /// reproduce. Carried so `edit` can refuse rather than destroy them; see `GmailFilter.Action`.
        public var unreproducible: [String]
        public init(addLabelIds: [String] = [], removeLabelIds: [String] = [], forward: String? = nil,
                    unreproducible: [String] = []) {
            self.addLabelIds = addLabelIds; self.removeLabelIds = removeLabelIds; self.forward = forward
            self.unreproducible = unreproducible
        }
    }
    public init(id: String? = nil, criteria: Criteria = .init(), action: Action = .init()) {
        self.id = id; self.criteria = criteria; self.action = action
    }
}

extension MailFilter {
    init(wire: GmailFilter) {
        self.init(
            id: wire.id,
            criteria: Criteria(
                from: wire.criteria?.from, to: wire.criteria?.to, subject: wire.criteria?.subject,
                query: wire.criteria?.query, negatedQuery: wire.criteria?.negatedQuery,
                hasAttachment: wire.criteria?.hasAttachment, excludeChats: wire.criteria?.excludeChats,
                size: wire.criteria?.size, sizeComparison: wire.criteria?.sizeComparison),
            action: Action(
                addLabelIds: wire.action?.addLabelIds ?? [],
                removeLabelIds: wire.action?.removeLabelIds ?? [],
                forward: wire.action?.forward,
                unreproducible: (wire.action?.unknownKeys ?? []) + (wire.criteria?.unknownKeys ?? [])))
    }

    var wire: GmailFilter {
        GmailFilter(
            id: id,
            criteria: GmailFilter.Criteria(
                from: criteria.from, to: criteria.to, subject: criteria.subject,
                query: criteria.query, negatedQuery: criteria.negatedQuery,
                hasAttachment: criteria.hasAttachment, excludeChats: criteria.excludeChats,
                size: criteria.size, sizeComparison: criteria.sizeComparison),
            action: GmailFilter.Action(
                addLabelIds: action.addLabelIds.isEmpty ? nil : action.addLabelIds,   // omit empties
                removeLabelIds: action.removeLabelIds.isEmpty ? nil : action.removeLabelIds,
                forward: action.forward))
    }
}
