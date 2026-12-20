import Foundation
import MailStore

/// Seam for the user's From addresses and the signature Gmail stores against each (GRE-199). The app
/// injects a live implementation wrapping the foundation `SendAsManager`; `FarnsworthUI` stays
/// `MailStore`-only, the same wall as `VacationResponding` and `MutationFlushing`.
///
/// Per account (GRE-512): each Gmail account has its own `sendAs` list, and the live implementation
/// reads it through that account's own credentials.
public protocol SendAsListing: Sendable {
    func addresses(accountId: String) async throws -> [SendAsIdentity]
    /// The addresses as Gmail holds them NOW, skipping any cache (Settings > Signatures, which exists to
    /// show what Gmail has). A listing with no cache answers it with `addresses`.
    func freshAddresses(accountId: String) async throws -> [SendAsIdentity]
}

public extension SendAsListing {
    func freshAddresses(accountId: String) async throws -> [SendAsIdentity] {
        try await addresses(accountId: accountId)
    }
}

/// One From address, as the composer holds it.
public struct SendAsIdentity: Sendable, Equatable, Identifiable {
    public var id: String { email }
    public let email: String
    public let displayName: String?
    /// Gmail's signature for this address, as HTML.
    ///
    /// **Gmail only exposes the signature set as the default for new mail**, which is not a limitation
    /// of this seam: the API returns an empty string for a `sendAs` whose signature is not the chosen
    /// default, and that is exactly what the founder's account returned until they set one
    /// (2026-09-23). Another Mac mail app documents the same constraint and tells users where the setting is.
    /// So an empty signature here means "Gmail has none to give", never "we failed to read it".
    public let signatureHTML: String?
    public let isPrimary: Bool
    /// Whether Gmail will actually let mail leave from this address.
    ///
    /// An alias stays `pending` until its owner clicks Gmail's confirmation link, and a send from an
    /// unverified one is REFUSED. `LiveSendAs` filters on this before the picker ever sees it, so an
    /// address that cannot send is not offered — GRE-199's own notes predicted this exact hole
    /// ("a future From-picker filtering `isVerified` would have dropped it") and the first cut of the
    /// picker shipped without the field at all.
    ///
    /// Note `verificationStatus` applies only to CUSTOM aliases: the primary reports `"unspecified"`
    /// forever, which is why the foundation derives this as `isPrimary || status == "accepted"`.
    ///
    /// **Descriptive, not a gate.** Nothing in this package reads it, and it defaults to true, so the
    /// filter in `LiveSendAs` is what actually enforces the rule. Any second `SendAsListing` must
    /// filter too; this field only records what the answer was.
    public let isVerified: Bool
    /// Gmail's default address for new mail ("Make default" in Gmail's settings), which need not be
    /// the primary: a @gmail.com account that sends as its own domain usually makes that the default
    /// (review 3-compose-send #2). A new message starts from it.
    public let isDefault: Bool

    public init(email: String, displayName: String? = nil,
                signatureHTML: String? = nil, isPrimary: Bool = false, isVerified: Bool = true,
                isDefault: Bool = false) {
        self.email = email
        self.displayName = displayName
        self.signatureHTML = signatureHTML
        self.isPrimary = isPrimary
        self.isVerified = isVerified
        self.isDefault = isDefault
    }
}

/// The no-op, for tests and previews and for every session before sign-in.
public struct NoSendAs: SendAsListing {
    public init() {}
    public func addresses(accountId: String) async throws -> [SendAsIdentity] { [] }
}

/// Which signature a compose starts with.
///
/// Pure, so the rule is tested without a network: the DEFAULT address's signature, or none at all.
/// Gmail's own "Signature defaults" already decides which signature that is, so there is nothing to
/// choose here beyond honouring it — and nothing to fall back to, because a non-default `sendAs`
/// reports its signature as empty whatever it actually holds.
public enum SignatureChoice {
    /// The address to sign as, given everything Gmail returned.
    ///
    /// Gmail's default address for new mail (review 3-compose-send #2), else the primary, else the
    /// first address if Gmail somehow flags neither. It is only the STARTING point now that GRE-199's
    /// picker exists: `ComposeModel.selectIdentity` moves it, and reopening a draft restores whichever
    /// address that draft was written from.
    public static func identity(in addresses: [SendAsIdentity]) -> SendAsIdentity? {
        addresses.first(where: \.isDefault) ?? addresses.first(where: \.isPrimary) ?? addresses.first
    }

    /// The address a reply starts from, Gmail's "Reply from the same address the message was sent to":
    /// the alias it came to (`addressed`), else the primary when the message names it, else the
    /// default (`identity(in:)`). The primary is named explicitly here because it is no longer
    /// necessarily the starting point once an alias is Gmail's default (review 3-compose-send #2).
    public static func replyIdentity(in identities: [SendAsIdentity], addresses: [String]) -> SendAsIdentity? {
        if let alias = addressed(in: identities, addresses: addresses) { return alias }
        let wanted = Set(addresses.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        if let primary = identities.first(where: \.isPrimary), wanted.contains(primary.email.lowercased()) {
            return primary
        }
        return identity(in: identities)
    }

    /// The alias a message came to, as Gmail's default replies from it ("Reply from the same address
    /// the message was sent to"; founder, 2026-11-11): the first of `addresses` (From, then To, then
    /// Cc) that is one of these identities and not the primary. Nil means the primary, as before.
    /// Compared on the address alone, case-insensitively, as `ComposeModel.identity(matching:)`.
    ///
    /// When the main address is on the message too, it wins (security hook, 2026-11-11): the
    /// addresses are the sender's to write, and one who put a suspected alias in Cc could otherwise
    /// learn from the reply's From that it is yours. Both compose and the unsubscribe confirmation
    /// show the address before anything is sent. Keying on Gmail's Delivered-To would close the
    /// rest; that header is not stored today.
    public static func addressed(in identities: [SendAsIdentity], addresses: [String]) -> SendAsIdentity? {
        let wanted = addresses.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if let primary = identities.first(where: \.isPrimary), wanted.contains(primary.email.lowercased()) { return nil }
        let aliases = identities.filter { !$0.isPrimary }
        for email in wanted {
            if let hit = aliases.first(where: { $0.email.lowercased() == email }) { return hit }
        }
        return nil
    }

    /// The From header an identity sends as: its name and address, quoted where a comma needs it.
    public static func fromHeader(_ identity: SendAsIdentity) -> String {
        guard let name = identity.displayName, !name.isEmpty else { return identity.email }
        return AddressParser.format([EmailAddress(name: name, email: identity.email)])
    }

    /// The signature to start with, or nil when there is none worth inserting.
    public static func signature(in addresses: [SendAsIdentity]) -> String? {
        usable(identity(in: addresses)?.signatureHTML)
    }

    /// A signature worth inserting, or nil.
    ///
    /// An all-whitespace signature counts as none: Gmail returns `""` for an address with no default
    /// signature, and a blank block above the quote is worse than nothing. Shared with the From
    /// picker, which asks the same question of a different address every time the user changes it.
    public static func usable(_ html: String?) -> String? {
        guard let html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return html
    }

    /// The signature as plain text, for Settings > Signatures (founder, 2026-12-01), or nil when it has
    /// no words. Deliberately not a web view or an HTML import: those would fetch a signature's remote
    /// images just because Settings opened. Block ends and `<br>` become line breaks; tags, styles and
    /// scripts go; the common entities decode; blank lines collapse.
    public static func previewText(_ html: String?) -> String? {
        guard var s = usable(html) else { return nil }
        for block in ["style", "script", "head"] {
            s = s.replacingOccurrences(of: "<\(block)\\b[^>]*>[\\s\\S]*?</\(block)>", with: "",
                                       options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: "<br\\s*/?>|</(p|div|li|tr|h[1-6]|blockquote)>", with: "\n",
                                   options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (entity, text) in entities { s = s.replacingOccurrences(of: entity, with: text, options: .caseInsensitive) }
        if let numeric = try? NSRegularExpression(pattern: "&#(\\d{1,7});") {
            for match in numeric.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let whole = Range(match.range, in: s), let digits = Range(match.range(at: 1), in: s),
                      let code = UInt32(s[digits]), let scalar = Unicode.Scalar(code) else { continue }
                s.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        s = s.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
        let lines = s.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
