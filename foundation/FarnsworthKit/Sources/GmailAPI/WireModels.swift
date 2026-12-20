import Foundation

public struct GmailProfile: Decodable, Sendable {
    public let historyId: String
    public let emailAddress: String
    public init(historyId: String, emailAddress: String) {
        self.historyId = historyId; self.emailAddress = emailAddress
    }
}

public struct GmailLabel: Decodable, Sendable {
    public let id: String
    public let name: String?
    public let type: String?
    // color is returned by users.labels.get, NOT users.labels.list (list omits it, like the message
    // counts); visibility fields ARE in list. See SyncEngine.fullSync for the per-user-label enrichment.
    public let color: Color?
    public let messageListVisibility: String?   // "show" | "hide"
    public let labelListVisibility: String?      // "labelShow" | "labelShowIfUnread" | "labelHide"

    public struct Color: Decodable, Sendable, Equatable {
        public let textColor: String?
        public let backgroundColor: String?
        public init(textColor: String? = nil, backgroundColor: String? = nil) {
            self.textColor = textColor; self.backgroundColor = backgroundColor
        }
    }

    public init(id: String, name: String? = nil, type: String? = nil,
                color: Color? = nil, messageListVisibility: String? = nil,
                labelListVisibility: String? = nil) {
        self.id = id; self.name = name; self.type = type
        self.color = color
        self.messageListVisibility = messageListVisibility
        self.labelListVisibility = labelListVisibility
    }
}

public struct GmailMessageMeta: Decodable, Sendable {
    public let id: String
    public let threadId: String
    public let labelIds: [String]?
    public let snippet: String?
    public let internalDate: String?   // epoch millis as string
    public let sizeEstimate: Int?
    public let payload: Payload?

    public struct Payload: Decodable, Sendable {
        public let headers: [Header]?
        public init(headers: [Header]?) { self.headers = headers }
    }
    public struct Header: Decodable, Sendable {
        public let name: String
        public let value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }

    public init(id: String, threadId: String, labelIds: [String]? = nil, snippet: String? = nil,
                internalDate: String? = nil, sizeEstimate: Int? = nil, payload: Payload? = nil) {
        self.id = id; self.threadId = threadId; self.labelIds = labelIds; self.snippet = snippet
        self.internalDate = internalDate; self.sizeEstimate = sizeEstimate; self.payload = payload
    }
}

public struct GmailHistoryRecord: Decodable, Sendable {
    public struct Ref: Decodable, Sendable {
        public struct Msg: Decodable, Sendable {
            public let id: String
            public init(id: String) { self.id = id }
        }
        public let message: Msg
        public init(message: Msg) { self.message = message }
    }
    public let messagesAdded: [Ref]?
    public let messagesDeleted: [Ref]?
    public let labelsAdded: [Ref]?
    public let labelsRemoved: [Ref]?
    public init(messagesAdded: [Ref]? = nil, messagesDeleted: [Ref]? = nil,
                labelsAdded: [Ref]? = nil, labelsRemoved: [Ref]? = nil) {
        self.messagesAdded = messagesAdded; self.messagesDeleted = messagesDeleted
        self.labelsAdded = labelsAdded; self.labelsRemoved = labelsRemoved
    }
}

public struct SentMessage: Decodable, Sendable, Equatable {
    public let id: String
    public let threadId: String
    public init(id: String, threadId: String) { self.id = id; self.threadId = threadId }
}

public struct DraftRef: Sendable, Equatable {
    public let draftId: String
    public let messageId: String?
    public let threadId: String?
    public init(draftId: String, messageId: String?, threadId: String?) {
        self.draftId = draftId; self.messageId = messageId; self.threadId = threadId
    }
}

public struct GmailMessagePart: Decodable, Sendable {
    public let partId: String?
    public let mimeType: String?
    public let filename: String?
    public let headers: [GmailMessageMeta.Header]?
    public let body: PartBody?
    public let parts: [GmailMessagePart]?

    public struct PartBody: Decodable, Sendable {
        public let attachmentId: String?
        public let size: Int?
        public let data: String?      // base64url of the transfer-decoded part content
        public init(attachmentId: String? = nil, size: Int? = nil, data: String? = nil) {
            self.attachmentId = attachmentId; self.size = size; self.data = data
        }
    }
    public init(partId: String? = nil, mimeType: String? = nil, filename: String? = nil,
                headers: [GmailMessageMeta.Header]? = nil, body: PartBody? = nil, parts: [GmailMessagePart]? = nil) {
        self.partId = partId; self.mimeType = mimeType; self.filename = filename
        self.headers = headers; self.body = body; self.parts = parts
    }
}

public struct GmailFilter: Codable, Sendable, Equatable {
    public let id: String?
    public let criteria: Criteria?
    public let action: Action?

    public struct Criteria: Codable, Sendable, Equatable {
        public let from: String?
        public let to: String?
        public let subject: String?
        public let query: String?
        public let negatedQuery: String?
        public let hasAttachment: Bool?
        public let excludeChats: Bool?
        public let size: Int?
        public let sizeComparison: String?   // "unspecified" | "smaller" | "larger"
        public init(from: String? = nil, to: String? = nil, subject: String? = nil,
                    query: String? = nil, negatedQuery: String? = nil, hasAttachment: Bool? = nil,
                    excludeChats: Bool? = nil, size: Int? = nil, sizeComparison: String? = nil) {
            self.from = from; self.to = to; self.subject = subject; self.query = query
            self.negatedQuery = negatedQuery; self.hasAttachment = hasAttachment
            self.excludeChats = excludeChats; self.size = size; self.sizeComparison = sizeComparison
        }

        /// Criteria Gmail sent that this type does not model, for the reason `Action.unknownKeys` gives:
        /// an edit rebuilds the filter, and a rebuild without one of them would match MORE mail. Never
        /// encoded (it is no `CodingKeys` case).
        public private(set) var unknownKeys: [String] = []

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case from, to, subject, query, negatedQuery, hasAttachment, excludeChats, size, sizeComparison
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(from: try c.decodeIfPresent(String.self, forKey: .from),
                      to: try c.decodeIfPresent(String.self, forKey: .to),
                      subject: try c.decodeIfPresent(String.self, forKey: .subject),
                      query: try c.decodeIfPresent(String.self, forKey: .query),
                      negatedQuery: try c.decodeIfPresent(String.self, forKey: .negatedQuery),
                      hasAttachment: try c.decodeIfPresent(Bool.self, forKey: .hasAttachment),
                      excludeChats: try c.decodeIfPresent(Bool.self, forKey: .excludeChats),
                      size: try c.decodeIfPresent(Int.self, forKey: .size),
                      sizeComparison: try c.decodeIfPresent(String.self, forKey: .sizeComparison))
            let known = Set(CodingKeys.allCases.map(\.rawValue))
            unknownKeys = try decoder.container(keyedBy: AnyKey.self).allKeys
                .map(\.stringValue).filter { !known.contains($0) }.sorted()
        }
    }
    /// What a filter DOES. Gmail's API models three actions; its web UI offers more.
    ///
    /// **`unknownKeys` exists because editing a filter is create-then-delete.** The API has no update
    /// method (GRE-203), so an edit rebuilds the filter from what we decoded and deletes the original.
    /// Anything Gmail sent that this type does not model is dropped by `Decodable` in silence, and
    /// would therefore be deleted from the user's account by an edit that appeared to succeed.
    ///
    /// That is not hypothetical. Gmail's own help documents a filter action **"Send template"**, and
    /// the API's `FilterAction` carries no field for it (`evidence/2026-09-23-gmail-templates.md`).
    /// A user with an auto-responder filter would lose it by editing that filter's subject line.
    ///
    /// INFERRED rather than observed: nobody has yet had Gmail return such a filter here. The guard
    /// costs nothing if the inference is wrong, and the alternative to being wrong is silent data
    /// loss on someone's live account.
    public struct Action: Codable, Sendable, Equatable {
        public let addLabelIds: [String]?
        public let removeLabelIds: [String]?
        public let forward: String?
        /// Keys Gmail sent that this type does not model. Never encoded; see `encode(to:)`.
        public let unknownKeys: [String]

        public init(addLabelIds: [String]? = nil, removeLabelIds: [String]? = nil, forward: String? = nil) {
            self.addLabelIds = addLabelIds; self.removeLabelIds = removeLabelIds; self.forward = forward
            self.unknownKeys = []
        }

        private enum Known: String, CaseIterable {
            case addLabelIds, removeLabelIds, forward
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: AnyKey.self)
            addLabelIds = try c.decodeIfPresent([String].self, forKey: AnyKey("addLabelIds"))
            removeLabelIds = try c.decodeIfPresent([String].self, forKey: AnyKey("removeLabelIds"))
            forward = try c.decodeIfPresent(String.self, forKey: AnyKey("forward"))
            let known = Set(Known.allCases.map(\.rawValue))
            unknownKeys = c.allKeys.map(\.stringValue).filter { !known.contains($0) }.sorted()
        }

        /// `unknownKeys` is deliberately NOT encoded. It records what we could not understand; writing
        /// it back would send Gmail a field it never sent us.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: AnyKey.self)
            try c.encodeIfPresent(addLabelIds, forKey: AnyKey("addLabelIds"))
            try c.encodeIfPresent(removeLabelIds, forKey: AnyKey("removeLabelIds"))
            try c.encodeIfPresent(forward, forKey: AnyKey("forward"))
        }
    }

    /// A `CodingKey` that accepts any name, so a decoder can enumerate what actually arrived rather
    /// than only what it expected.
    struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue s: String) { stringValue = s }
        init?(intValue: Int) { nil }
    }
    public init(id: String? = nil, criteria: Criteria? = nil, action: Action? = nil) {
        self.id = id; self.criteria = criteria; self.action = action
    }
}

/// users.settings.vacation resource (get/update). startTime/endTime are int64 epoch millis, which
/// Google's JSON serializes as STRINGS (like GmailMessageMeta.internalDate), so they decode as String?.
public struct GmailVacation: Codable, Sendable, Equatable {
    public let enableAutoReply: Bool?
    public let responseSubject: String?
    public let responseBodyPlainText: String?
    public let responseBodyHtml: String?
    public let restrictToContacts: Bool?
    public let restrictToDomain: Bool?
    public let startTime: String?   // epoch millis as string
    public let endTime: String?     // epoch millis as string
    public init(enableAutoReply: Bool? = nil, responseSubject: String? = nil,
                responseBodyPlainText: String? = nil, responseBodyHtml: String? = nil,
                restrictToContacts: Bool? = nil, restrictToDomain: Bool? = nil,
                startTime: String? = nil, endTime: String? = nil) {
        self.enableAutoReply = enableAutoReply
        self.responseSubject = responseSubject
        self.responseBodyPlainText = responseBodyPlainText
        self.responseBodyHtml = responseBodyHtml
        self.restrictToContacts = restrictToContacts
        self.restrictToDomain = restrictToDomain
        self.startTime = startTime; self.endTime = endTime
    }
}

/// users.settings.sendAs resource (list). One entry per From address the user can send as (the
/// primary account plus any aliases / send-as addresses); carries the per-address signature (HTML).
/// Read-only here (Decodable) — editing signatures/aliases is the write half (deferred).
public struct GmailSendAs: Decodable, Sendable, Equatable {
    public let sendAsEmail: String
    public let displayName: String?
    public let replyToAddress: String?
    public let signature: String?          // HTML
    public let isPrimary: Bool?
    public let isDefault: Bool?
    public let treatAsAlias: Bool?
    public let verificationStatus: String?  // "accepted" | "pending" | "verificationStatusUnspecified"
    public init(sendAsEmail: String, displayName: String? = nil, replyToAddress: String? = nil,
                signature: String? = nil, isPrimary: Bool? = nil, isDefault: Bool? = nil,
                treatAsAlias: Bool? = nil, verificationStatus: String? = nil) {
        self.sendAsEmail = sendAsEmail; self.displayName = displayName
        self.replyToAddress = replyToAddress; self.signature = signature
        self.isPrimary = isPrimary; self.isDefault = isDefault
        self.treatAsAlias = treatAsAlias; self.verificationStatus = verificationStatus
    }
}
