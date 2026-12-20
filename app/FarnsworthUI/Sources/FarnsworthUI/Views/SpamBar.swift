import SwiftUI

/// "This message is Spam." inside an open message, under its header, with Not Spam beside it (GRE-523,
/// another Mac mail app's shape). Before it, Not Spam was reachable from the menu bar alone.
///
/// A `NoticeBar`, as every bar under the header is, so they read as one family.
struct SpamBar: View {
    let onNotSpam: () async -> Void

    /// Carrying Gmail's `SPAM` label, which is the same fact that blocks its images (GRE-188 §7.1).
    static func isShown(for message: ReadingMessage) -> Bool { message.isInSpam }

    var body: some View {
        NoticeBar(systemImage: "exclamationmark.octagon", text: "This message is Spam.") {
            // Captioned from `SpamAction`, so this and the menu bar's item cannot word it differently.
            Button(SpamAction.notSpam.label.title) { Task { await onNotSpam() } }
                .buttonStyle(NoticeBarButtonStyle())
                .help("Move to the Inbox")
        }
    }
}
