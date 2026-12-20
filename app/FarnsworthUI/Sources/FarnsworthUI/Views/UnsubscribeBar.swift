import SwiftUI

/// "This message is from a mailing list." with Unsubscribe, under an open newsletter's header (GRE-574;
/// Apple Mail and another Mac mail app put it there). The `SpamBar` construction, so the bars read as one family:
/// one compact line that wraps rather than squeezes, because the pane can be 320 pt wide and vertical
/// space at the top of the pane is precious (founder, 2026-09-28).
///
/// Never drawn in Spam or on your own mail: `ReadingMessage.unsubscribe` is nil there.
///
/// Once the user has unsubscribed from this message this session, it says "Unsubscribed." with no
/// button (`MailboxCoordinator.hasUnsubscribed`), rather than offering it again as if nothing happened.
struct UnsubscribeBar: View {
    var done = false
    var onClose: (() -> Void)? = nil
    let onUnsubscribe: () -> Void

    static func isShown(for message: ReadingMessage) -> Bool { message.unsubscribe != nil }

    static func caption(done: Bool) -> String { done ? "Unsubscribed." : "This message is from a mailing list." }
    static func offersButton(done: Bool) -> Bool { !done }

    var body: some View {
        NoticeBar(systemImage: done ? "checkmark.circle" : "envelope", text: Self.caption(done: done), onClose: onClose) {
            // Asks first: the coordinator's alert names the sender and what will happen.
            if Self.offersButton(done: done) {
                Button("Unsubscribe", action: onUnsubscribe)
                    .buttonStyle(NoticeBarButtonStyle())
                    .help("Stop getting mail from this list")
            }
        }
    }
}
