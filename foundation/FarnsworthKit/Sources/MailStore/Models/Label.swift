import GRDB

public struct Label: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "label"
    public var id: String
    public var name: String
    public var type: String
    public var textColor: String?
    public var bgColor: String?
    public var messageListVisibility: String?
    public var labelListVisibility: String?
    /// Which account's label this is (GRE-205). Note the id is NOT unique across accounts: every
    /// account has an `INBOX`. Making the pair the key is step two, which has to rebuild this table.
    public var accountId: String

    public init(id: String, name: String, type: String,
                textColor: String? = nil, bgColor: String? = nil,
                messageListVisibility: String? = nil, labelListVisibility: String? = nil,
                accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.id = id; self.name = name; self.type = type
        self.textColor = textColor; self.bgColor = bgColor
        self.messageListVisibility = messageListVisibility
        self.labelListVisibility = labelListVisibility
    }
}
