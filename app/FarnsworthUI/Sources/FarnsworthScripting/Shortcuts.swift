import Foundation

// GRE-655 Task 8: the Shortcuts actions' parameters as `ScriptRequest`s, and the message entity's id.
// The App Intents in the app target only read their parameters, ask here for the request, and hand it to
// `ScriptingBridge.shared.run` (the engine, the only permission check). Everything that can be decided
// without App Intents lives here, so it is tested headless.

public enum ShortcutsActions {
    /// A message entity's id: "<account address>/<Gmail message id>". The address names the account, so a
    /// Gmail id found in two accounts is never a guess.
    public static func entityID(account: String, id: String) -> String { "\(account)/\(id)" }

    public static func entityID(_ info: MessageInfo) -> String { entityID(account: info.account, id: info.id) }

    /// The message an entity id names. Split at the LAST "/": an address may hold one (legal in a local
    /// part), a Gmail id never does. Anything else is a usage error that echoes nothing back.
    public static func messageID(entityID: String) throws(ScriptError) -> MessageID {
        let bad = ScriptError(code: .usage,
                              message: "Farnsworth could not read that message. Get it again with Find Messages.")
        guard let slash = entityID.lastIndex(of: "/") else { throw bad }
        let account = String(entityID[..<slash])
        let id = String(entityID[entityID.index(after: slash)...])
        guard account.contains("@"), account == account.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { throw bad }
        return MessageID(account: account, id: id)
    }

    /// The ids Shortcuts may keep as message entities, in order: the well-formed ones, malformed ones
    /// dropped. Resolving reads nothing (no switch check, no store, no window): an entity is only a name,
    /// and the action it is handed to makes the gated request.
    public static func resolvableEntityIDs(_ identifiers: [String]) -> [String] {
        identifiers.filter { (try? messageID(entityID: $0)) != nil }
    }

    // MARK: Level 1

    public static func openMailbox(account: String?) -> ScriptRequest { .open(.inbox(account: text(account))) }

    public static func search(_ query: String) throws(ScriptError) -> ScriptRequest {
        guard let query = text(query) else { throw ScriptError(code: .usage, message: "Give what to search for.") }
        return .open(.search(query))
    }

    public static func newMessage(to: [String]?, subject: String?, body: String?, account: String?) -> ScriptRequest {
        .draft(compose(to: to, cc: nil, subject: subject, body: body, account: account))
    }

    public static func checkForMail() -> ScriptRequest { .check(account: nil) }

    // MARK: Level 2

    /// No mailbox is the Inbox. The limit defaults to 25 and is clamped to 1...200, as on the command line.
    public static func find(mailbox: String?, unreadOnly: Bool, limit: Int?, account: String?) -> ScriptRequest {
        let limit = min(max(limit ?? CommandLineParser.defaultLimit, 1), CommandLineParser.maxLimit)
        return .list(mailbox: text(mailbox), unreadOnly: unreadOnly, limit: limit, account: text(account))
    }

    public static func mark(_ message: MessageID, read: Bool) -> ScriptRequest {
        read ? .markRead(message) : .markUnread(message)
    }

    public static func star(_ message: MessageID, starred: Bool) -> ScriptRequest {
        starred ? .star(message) : .unstar(message)
    }

    public static func label(_ message: MessageID, name: String, adding: Bool) throws(ScriptError) -> ScriptRequest {
        guard let name = text(name) else { throw ScriptError(code: .usage, message: "Give a label name.") }
        return adding ? .label(message, label: name) : .unlabel(message, label: name)
    }

    // MARK: Level 3

    public static func send(to: [String]?, cc: [String]?, subject: String?, body: String?,
                            account: String?) -> ScriptRequest {
        .send(compose(to: to, cc: cc, subject: subject, body: body, account: account))
    }

    // MARK: Helpers

    private static func compose(to: [String]?, cc: [String]?, subject: String?, body: String?,
                                account: String?) -> Compose {
        Compose(to: addresses(to), cc: addresses(cc), subject: subject ?? "", body: body ?? "",
                account: text(account))
    }

    /// Trimmed, blank entries dropped. Validation is the engine's.
    private static func addresses(_ entries: [String]?) -> [String] { (entries ?? []).compactMap(text) }

    /// Trimmed text, or nil when blank (Shortcuts hands over "" for a field left empty).
    private static func text(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
