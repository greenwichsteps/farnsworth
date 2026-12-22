import Foundation
import Security

/// A secret store that can tell "no such item" from "could not read it".
public protocol ProbingSecretStore: SecretStore {
    func probe(_ account: String) -> KeychainStore.Probe
}

extension KeychainStore: ProbingSecretStore {}

/// The key that signs queued sends and changes in the mail store (`MailStore.QueueSigner`;
/// security review 2026-12-18 #7.4). 32 random bytes, made on first use and kept ONLY in the
/// data-protection keychain in the app's shared group, where a program running as the user can
/// neither read nor write it (the group is the entitlement's).
///
/// Never the login keychain: any program of the user can plant an item there whose value it
/// knows, and forge MACs with it. A build without the group (an outside, ad-hoc build) therefore
/// gets no durable key; the app then signs with a key for that process only and the queue is not
/// protected across launches on such a build (`QueueKeyLoader`).
///
/// The notification extension carries the group too, so it COULD read the key; it never does,
/// since it writes no queued rows.
///
/// Made ONCE, then only read. A new key would refuse every row already queued, so a key is made
/// only where the keychain answered that there is none, and only when the mail store holds no
/// signed row (`MailStore`, through `QueueProtection.makeKey`); a locked or unreadable keychain,
/// and a stored item that is not a key, are never written over.
public enum QueueSigningKey {
    public static let account = "queue.signingKey"
    static let length = 32

    public enum Outcome: Equatable, Sendable {
        case read(Data)
        /// The keychain answered that there is no key. One may be made (`create`) once the store has
        /// shown it holds no signed row.
        case absent
        /// No durable key this launch (a locked keychain, or a read that failed this once).
        case unavailable
        /// The stored item is not a key. Never replaced: a new key would refuse every queued row.
        case corrupt
        /// This build has no entitlement for the group (an outside, ad-hoc build): permanent.
        case noEntitlement
    }

    public static func load(shared: some ProbingSecretStore = KeychainStore.shared,
                            account: String = account) -> Outcome {
        switch shared.probe(account) {
        case .present:
            guard let stored = shared.get(account) else { return .unavailable }
            guard let key = decode(stored) else { return .corrupt }
            return .read(key)
        case .locked, .other: return .unavailable
        case .missingEntitlement: return .noEntitlement
        case .absent: return .absent
        }
    }

    /// Makes and stores a key, only if the keychain still answers that there is none. Nil when it
    /// could not be made, stored and read back.
    public static func create(shared: some ProbingSecretStore = KeychainStore.shared,
                              account: String = account,
                              random: () -> Data = Self.randomKey) -> Data? {
        guard shared.probe(account) == .absent else { return nil }
        let key = random()
        guard key.count == length else { return nil }
        let value = key.base64EncodedString()
        guard shared.set(value, account: account), shared.get(account) == value else { return nil }
        return key
    }

    static func decode(_ stored: String?) -> Data? {
        guard let stored, let data = Data(base64Encoded: stored), data.count == length else { return nil }
        return data
    }

    public static func randomKey() -> Data {
        var bytes = Data(count: length)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, length, $0.baseAddress!) }
        return status == errSecSuccess ? bytes : Data()
    }
}
