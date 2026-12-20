import FarnsworthScripting
import Foundation
import MailStore

/// Turns what a script typed (an address, a Gmail id) into the store's account and message (GRE-655).
///
/// A Gmail id is unique only within its account, so an id with no account that matches in two is an
/// error (`.ambiguous`), never a guess, and an id in a named account is looked up in that account only:
/// a request naming one account must never read or change the other's mail.
struct ScriptTargetResolver {
    let store: MailStore

    /// How results name an account: its address. Only accounts with one are ever in scope (`signedIn`),
    /// so the id fallback is never reached; it keeps this total.
    static func address(_ account: Account) -> String { account.email ?? account.id }

    /// The accounts a script can use: those with an address. The migrated "primary" row every store
    /// starts with has none until an account signs in, so a fresh install's placeholder is never listed,
    /// matched or counted as "the only account". None at all is `.notReady`.
    func signedIn() async throws -> [Account] {
        let all = try await store.accounts().filter { $0.email != nil }
        guard !all.isEmpty else { throw ScriptEngine.noAccount }
        return all
    }

    /// The accounts a request covers: the named one, or every account when none is named.
    func scope(_ address: String?) async throws -> [Account] {
        let all = try await signedIn()
        guard let address else { return all }
        return [try Self.match(address, in: all)]
    }

    /// Exactly one account: the named one, or the only one there is. Several and none named is a usage
    /// error naming them, since only the caller can say which mailbox it meant.
    func single(_ address: String?) async throws -> Account {
        let all = try await signedIn()
        if let address { return try Self.match(address, in: all) }
        switch all.count {
        case 1: return all[0]
        default:
            let names = all.map(Self.address).joined(separator: ", ")
            throw ScriptError(code: .usage, message: "Name an account with --account: \(names).")
        }
    }

    /// The message with this Gmail id, in the named account or in whichever single account holds it.
    func message(_ ref: MessageID) async throws -> (account: Account, message: Message) {
        let hits = try await find(ref) { account in
            try await store.message(id: ref.id, accountId: account.id)
        }
        return try Self.one(hits, ref, kind: "message")
    }

    /// Every message of a thread, oldest first. `ref.id` may name a message in the thread or the thread
    /// itself (the `thread` field of `list` and `search` output). Within one account a message id is
    /// tried first; ACROSS accounts both readings count, so an id that is a message in one account and a
    /// thread in another is ambiguous rather than silently the first account's.
    func thread(_ ref: MessageID) async throws -> (account: Account, messages: [Message]) {
        let hits = try await find(ref) { account -> [Message]? in
            if let message = try await store.message(id: ref.id, accountId: account.id) {
                return try await store.messages(inThread: message.threadId, accountId: account.id)
            }
            let messages = try await store.messages(inThread: ref.id, accountId: account.id)
            return messages.isEmpty ? nil : messages
        }
        return try Self.one(hits, ref, kind: "message or thread")
    }

    private func find<T>(_ ref: MessageID, _ lookup: (Account) async throws -> T?) async throws -> [(Account, T)] {
        var hits: [(Account, T)] = []
        for account in try await scope(ref.account) {
            if let hit = try await lookup(account) { hits.append((account, hit)) }
        }
        return hits
    }

    private static func one<T>(_ hits: [(Account, T)], _ ref: MessageID, kind: String) throws -> (Account, T) {
        switch hits.count {
        case 1: return hits[0]
        case 0: throw ScriptError(code: .notFound, message: "No \(kind) with id \(ref.id).")
        default:
            let names = hits.map { address($0.0) }.joined(separator: ", ")
            throw ScriptError(code: .ambiguous,
                              message: "The id \(ref.id) is in more than one account (\(names)). Name one with --account.")
        }
    }

    /// Case-insensitive address match.
    private static func match(_ address: String, in accounts: [Account]) throws -> Account {
        let wanted = address.trimmingCharacters(in: .whitespaces)
        if let hit = accounts.first(where: { $0.email?.caseInsensitiveCompare(wanted) == .orderedSame }) {
            return hit
        }
        throw ScriptError(code: .notFound, message: "No account \(wanted) is signed in to Farnsworth.")
    }
}
