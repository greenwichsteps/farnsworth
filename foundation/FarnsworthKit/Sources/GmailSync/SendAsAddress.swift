import GmailAPI

/// Domain representation of a Gmail send-as / From address, decoupled from the wire model.
/// One per address the user can send as: the primary account plus any aliases, each with its own
/// signature (HTML). Read-only here (the write half — editing signatures/aliases — is deferred).
public struct SendAsAddress: Sendable, Equatable {
    public var email: String
    public var displayName: String?
    public var replyTo: String?
    public var signatureHTML: String?
    /// The user's primary Gmail address (always present, always verified).
    public var isPrimary: Bool
    /// Gmail's currently-selected default From address for new mail.
    public var isDefault: Bool
    /// A true alias (same mailbox) vs. an external send-as address.
    public var treatAsAlias: Bool
    /// An added send-as address is usable only once verified; the primary is implicitly verified.
    public var isVerified: Bool

    public init(email: String, displayName: String? = nil, replyTo: String? = nil,
                signatureHTML: String? = nil, isPrimary: Bool = false, isDefault: Bool = false,
                treatAsAlias: Bool = false, isVerified: Bool = false) {
        self.email = email; self.displayName = displayName; self.replyTo = replyTo
        self.signatureHTML = signatureHTML; self.isPrimary = isPrimary; self.isDefault = isDefault
        self.treatAsAlias = treatAsAlias; self.isVerified = isVerified
    }
}

extension SendAsAddress {
    init(wire: GmailSendAs) {
        self.init(
            email: wire.sendAsEmail,
            displayName: wire.displayName,
            replyTo: wire.replyToAddress,
            signatureHTML: wire.signature,
            isPrimary: wire.isPrimary ?? false,
            isDefault: wire.isDefault ?? false,
            treatAsAlias: wire.treatAsAlias ?? false,
            // verificationStatus applies ONLY to custom aliases: for a custom alias "accepted" is the
            // only usable state ("pending"/unspecified/nil are not). The PRIMARY address is not a
            // custom alias, so Gmail returns "unspecified" for it — it is implicitly verified/usable.
            isVerified: (wire.isPrimary ?? false) || wire.verificationStatus == "accepted")
    }
}
