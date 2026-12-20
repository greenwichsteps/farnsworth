import Foundation
import GmailAPI
import MailStore

/// Synchronous label-set management (create/rename/delete). Not queued: create needs the
/// server-assigned id, and the next sync re-lists labels regardless.
public struct LabelManager: Sendable {
    private let api: any GmailAPIClient
    private let store: MailStore
    /// Which account this manager writes (GRE-511). `api` is already built from this account's own
    /// credentials, so every label it creates, renames, updates or deletes on the wire is this
    /// account's; this property is what lets the local writes (`upsertLabels`, `deleteLabel`) agree,
    /// since the label table now keys a row by (account, id) rather than by id alone.
    private let accountId: String
    public init(api: any GmailAPIClient, store: MailStore, accountId: String) {
        self.api = api; self.store = store; self.accountId = accountId
    }

    @discardableResult
    public func create(name: String) async throws -> Label {
        let label = MessageMapper.label(try await api.createLabel(name: name), accountId: accountId)
        try await store.upsertLabels([label])
        return label
    }
    @discardableResult
    public func rename(labelID: String, to name: String) async throws -> Label {
        let label = MessageMapper.label(try await api.renameLabel(id: labelID, name: name), accountId: accountId)
        try await store.upsertLabels([label])
        return label
    }
    public func delete(labelID: String) async throws {
        try await api.deleteLabel(id: labelID)
        try await store.deleteLabel(id: labelID, accountId: accountId)
    }

    /// Colour and visibility (GRE-217's write half). Every argument optional: Gmail treats an omitted
    /// field as "leave it alone", so a caller changing only the colour does not have to restate the
    /// name and risk clobbering it.
    ///
    /// The colour is VALIDATED against `LabelPalette` before the call rather than after the 400 comes
    /// back, so a caller gets a precise error instead of Gmail's generic one. Gmail accepts only its
    /// own palette.
    @discardableResult
    public func update(labelID: String, name: String? = nil, background: String? = nil,
                       inLabelList: LabelVisibility.InLabelList? = nil,
                       inMessageList: LabelVisibility.InMessageList? = nil) async throws -> Label {
        var text: String?
        if let background {
            guard let entry = LabelPalette.entry(forBackground: background) else {
                throw LabelColorRejected(hex: background)
            }
            text = entry.text
        }
        let updated = MessageMapper.label(try await api.updateLabel(
            id: labelID, name: name, backgroundColor: background, textColor: text,
            messageListVisibility: inMessageList?.rawValue,
            labelListVisibility: inLabelList?.rawValue), accountId: accountId)
        try await store.upsertLabels([updated])
        return updated
    }
}

/// A colour Gmail will not accept. Its own palette is the only one `users.labels.update` allows, and
/// anything else comes back as a bare 400.
public struct LabelColorRejected: Error, LocalizedError, Equatable {
    public let hex: String
    public init(hex: String) { self.hex = hex }
    public var errorDescription: String? {
        "\(hex) is not one of Gmail's label colours."
    }

}
