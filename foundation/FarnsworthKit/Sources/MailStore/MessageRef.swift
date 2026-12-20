/// A message named the only way that is unambiguous: its account and its id (GRE-205).
/// Gmail ids are per mailbox and time-derived, so two accounts can hold the same one.
public struct MessageRef: Hashable, Sendable {
    public let accountId: String
    public let id: String
    public init(accountId: String, id: String) { self.accountId = accountId; self.id = id }
}
