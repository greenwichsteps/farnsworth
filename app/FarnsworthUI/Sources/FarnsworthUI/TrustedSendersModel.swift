import Foundation
import MailStore

/// The list under Settings > General > Trusted senders (GRE-188 §7.4).
///
/// Takes the store on each call because the Settings window can open before the mailbox window has
/// opened the store; the view loads again when it arrives.
@MainActor
@Observable
final class TrustedSendersModel {
    private(set) var senders: [String] = []

    func load(from store: MailStore?) async {
        senders = (try? await store?.trustedSenders()) ?? []
    }

    /// Applies the next time a message renders; a pane already open is not re-blocked (§7.4).
    func remove(_ address: String, from store: MailStore?) async {
        try? await store?.untrustSender(address: address)
        await load(from: store)
    }
}
