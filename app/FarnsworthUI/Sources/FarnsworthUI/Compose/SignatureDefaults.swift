import Foundation

/// When a signature is inserted without being asked for (GRE-508).
///
/// The point is the one a picker cannot make: **a signature you never have to choose beats a longer
/// list you do.** Apple Mail and another Mac mail app both let the choice differ between a new message and a
/// reply, because the two are genuinely different — a first contact wants the full block, a fifth
/// reply in a thread usually wants nothing.
///
/// Presentation state, so it is A-001-clean: nothing here lives in Gmail's data model, and nothing
/// here decides what a signature SAYS. Gmail owns the text; this owns only whether it goes on.
///
/// Per ADDRESS since 2026-12-01 (founder): Settings > Signatures sets each
/// address's choice as two checkboxes, New messages and Replies. The app-wide value under
/// `storageKey` stays as the fallback, so an address nobody has set behaves as before.
public enum SignatureUse: String, CaseIterable, Identifiable, Sendable {
    /// Both, which is what the app did before this setting existed.
    case always
    /// New messages only. The common ask: introduce yourself once, then stop shouting.
    case newMessagesOnly
    case repliesOnly
    case never

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .always: return "New messages, replies and forwards"
        case .newMessagesOnly: return "New messages only"
        case .repliesOnly: return "Replies and forwards only"
        case .never: return "Never"
        }
    }

    /// Whether a compose of this kind starts with its signature on.
    ///
    /// A forward counts as a reply rather than as a new message. It carries someone else's words and
    /// continues a conversation, which is the same situation a reply is in; treating it as new would
    /// put a full introduction on top of a message the recipient is meant to read.
    public func includesSignature(isReply: Bool) -> Bool {
        switch self {
        case .always: return true
        case .never: return false
        case .newMessagesOnly: return !isReply
        case .repliesOnly: return isReply
        }
    }

    public static let storageKey = "signatureUse"
    /// What the app did before the setting existed, so an upgrade changes nothing until asked.
    public static let defaultValue = SignatureUse.always
    /// Each address's own choice: lowercased address to raw value. A test pins the key.
    public static let byAddressKey = "signatureUseByAddress"

    /// The two checkboxes Settings > Signatures shows.
    public init(newMessages: Bool, replies: Bool) {
        switch (newMessages, replies) {
        case (true, true): self = .always
        case (true, false): self = .newMessagesOnly
        case (false, true): self = .repliesOnly
        case (false, false): self = .never
        }
    }

    public var newMessages: Bool { self == .always || self == .newMessagesOnly }
    /// Replies and forwards (`includesSignature` counts a forward as a reply).
    public var replies: Bool { self == .always || self == .repliesOnly }

    /// Every address that has its own choice, lowercased.
    public static func byAddress(defaults: UserDefaults = .standard) -> [String: SignatureUse] {
        let raw = defaults.dictionary(forKey: byAddressKey) as? [String: String] ?? [:]
        return raw.compactMapValues(SignatureUse.init(rawValue:))
    }

    /// The app-wide fallback.
    public static func appWide(defaults: UserDefaults = .standard) -> SignatureUse {
        defaults.string(forKey: storageKey).flatMap(SignatureUse.init(rawValue:)) ?? defaultValue
    }

    /// This address's choice, else the app-wide one.
    public static func forAddress(_ email: String, defaults: UserDefaults = .standard) -> SignatureUse {
        byAddress(defaults: defaults)[email.lowercased()] ?? appWide(defaults: defaults)
    }

    public static func set(_ use: SignatureUse, for email: String, defaults: UserDefaults = .standard) {
        var raw = defaults.dictionary(forKey: byAddressKey) as? [String: String] ?? [:]
        raw[email.lowercased()] = use.rawValue
        defaults.set(raw, forKey: byAddressKey)
    }
}
