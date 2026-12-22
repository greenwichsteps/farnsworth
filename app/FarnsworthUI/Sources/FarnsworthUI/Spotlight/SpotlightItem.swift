import Foundation
import CoreSpotlight
import UniformTypeIdentifiers
import MailStore

/// How a Spotlight result names its message, and how a click on one finds it again (GRE-578).
///
/// The identifier carries the account, as a notification does (GRE-205 bare-id scoping): Gmail ids are
/// per mailbox, so two accounts can hold the same one. The account is hex-encoded in both the
/// identifier and the domain. In the identifier that keeps the split unambiguous whatever an account id
/// contains; in the domain it is load-bearing, because CoreSpotlight domains are dot-hierarchical and
/// deleting `account.lee@x.com` would also delete everything under `account.lee@x.com.au`.
public enum SpotlightIdentity {
    private static let itemPrefix = "m:"
    private static let domainPrefix = "account."

    public static func identifier(for ref: MessageRef) -> String {
        "\(itemPrefix)\(hex(ref.accountId)):\(ref.id)"
    }

    /// Every item of one account lives under this domain, so removing the account removes exactly them.
    public static func domain(for accountId: String) -> String {
        domainPrefix + hex(accountId)
    }

    /// The reverse of `identifier(for:)`; nil for anything this build did not write.
    public static func ref(fromIdentifier identifier: String) -> MessageRef? {
        guard identifier.hasPrefix(itemPrefix) else { return nil }
        let rest = identifier.dropFirst(itemPrefix.count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let id = String(rest[rest.index(after: colon)...])
        guard let account = unhex(String(rest[..<colon])), !account.isEmpty, !id.isEmpty else { return nil }
        return MessageRef(accountId: account, id: id)
    }

    /// The message a Spotlight click names, from the `NSUserActivity` the system hands the app; nil for
    /// any other kind of activity.
    public static func ref(activityType: String, userInfo: [AnyHashable: Any]?) -> MessageRef? {
        guard activityType == CSSearchableItemActionType,
              let identifier = userInfo?[CSSearchableItemActivityIdentifier] as? String else { return nil }
        return ref(fromIdentifier: identifier)
    }

    static func hex(_ s: String) -> String {
        Data(s.utf8).map { String(format: "%02x", $0) }.joined()
    }

    static func unhex(_ s: String) -> String? {
        guard s.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(s.count / 2)
        var index = s.startIndex
        while index < s.endIndex {
            let next = s.index(index, offsetBy: 2)
            guard let byte = UInt8(s[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}

/// Which mail Spotlight holds (GRE-578, ruling R1): everything the store holds except Spam, Trash and
/// drafts. Spam and Trash are what the founder recommended leaving out; drafts change on every
/// autosave (each save is a new message) and are not mail anyone has sent or received.
///
/// The ONE owner of the question: the store's change log watches exactly these labels
/// (`MailStore.indexTrackedLabels`), and both the drain and the backfill ask `isIndexable`.
public enum SpotlightPolicy {
    public static let excludedLabels = Set(MailStore.indexTrackedLabels)

    public static func isIndexable(_ message: MessageSummary) -> Bool {
        message.labelIds.isDisjoint(with: excludedLabels)
    }
}

/// One message as Spotlight shows it: subject, sender (name and address), snippet and date, and
/// nothing else (founder, 2026-11-06: no bodies).
public struct SpotlightItem: Equatable, Sendable {
    public let identifier: String
    public let domain: String
    public let title: String
    public let senderName: String?
    public let senderAddress: String?
    public let snippet: String?
    public let date: Date?
    /// When the message was last opened in Farnsworth (GRE-784): Spotlight ranks by it. Nil when never.
    public private(set) var lastUsed: Date?

    public init(_ message: MessageSummary) {
        identifier = SpotlightIdentity.identifier(for: MessageRef(accountId: message.accountId, id: message.id))
        domain = SpotlightIdentity.domain(for: message.accountId)
        let rawSubject = message.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawSnippet = HTMLEntities.decode(message.snippet ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // A sign-in code is hidden (GRE-594): Spotlight keeps an item for years and shows it to anyone
        // at the Mac, while the code is good for minutes. The same detector the app offers codes with.
        let codes = LoginCode.codes(in: rawSubject).union(LoginCode.codes(in: rawSnippet))
        let subject = Self.hiding(codes, in: rawSubject)
        title = subject.isEmpty ? "(no subject)" : subject
        let from = message.sender ?? ""
        let address = DisplayName.addressAsWritten(from)
        let name = DisplayName.from(from).trimmingCharacters(in: .whitespacesAndNewlines)
        senderAddress = address.isEmpty ? nil : address
        senderName = name.isEmpty || name == address ? nil : name
        let decoded = Self.hiding(codes, in: rawSnippet)
        snippet = decoded.isEmpty ? nil : decoded
        date = message.date
    }

    /// This item, marked as last used at `date` (nil leaves it unmarked).
    public func usedAt(_ date: Date?) -> SpotlightItem {
        var item = self
        item.lastUsed = date
        return item
    }

    static func hiding(_ codes: Set<String>, in text: String) -> String {
        codes.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: "••••••") }
    }

    /// The type every item carries: Farnsworth's own, declared in the app's Info.plist
    /// (`UTExportedTypeDeclarations`), conforming to `public.content` and NOT to `public.email-message`.
    /// As `.emailMessage`, choosing a result opened APPLE MAIL instead of Farnsworth, although Farnsworth
    /// was the default for mailto (live, Mac mini, 2026-11-09): macOS hands an email-message item to that
    /// type's handler. Changing this value needs `SpotlightIndexState.currentItemFormat` raised, so items
    /// already in Spotlight are written again.
    public static let contentType = UTType(exportedAs: "com.greenwichsteps.farnsworth.message", conformingTo: .content)

    /// A result's date: absolute, since the item is written once and read for years ("Friday" would go
    /// stale). The year always, for the same reason.
    static func dateText(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    /// The CoreSpotlight object. Building one writes nothing; only `SpotlightIndexing` does.
    public func searchableItem() -> CSSearchableItem {
        let set = CSSearchableItemAttributeSet(contentType: Self.contentType)
        // Spotlight lays out sender and date (at the right) only for its own email types, and those
        // open Apple Mail. So the lines it does draw say who and when (founder, live, 2026-11-10):
        // "Sender · Subject", then "Nov 6, 2026 · snippet". A middle dot, never an em-dash (copy rule).
        let heading = [senderName ?? senderAddress, title].compactMap { $0 }.joined(separator: " · ")
        set.title = heading
        set.displayName = heading
        let lead = date.map(Self.dateText)
        let description = [lead, snippet].compactMap { $0 }.joined(separator: " · ")
        set.contentDescription = description.isEmpty ? nil : description
        set.authorNames = senderName.map { [$0] }
        set.authorEmailAddresses = senderAddress.map { [$0] }
        // Spotlight searches the author fields only for its own email types, so with Farnsworth's type a
        // sender's name found nothing (live, 2026-11-10). Keywords are searched for any type.
        let keywords = [senderName, senderAddress].compactMap { $0 }
        set.keywords = keywords.isEmpty ? nil : keywords
        set.contentCreationDate = date
        set.contentModificationDate = date
        // GRE-784: the use signal Spotlight ranks an app's results by.
        set.lastUsedDate = lastUsed
        let item = CSSearchableItem(uniqueIdentifier: identifier, domainIdentifier: domain, attributeSet: set)
        // CoreSpotlight's default drops an item after a month, silently: mail would vanish from
        // Spotlight with nothing having changed.
        item.expirationDate = .distantFuture
        return item
    }
}
