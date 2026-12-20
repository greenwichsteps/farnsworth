import SwiftUI

/// Remote images inside an open message, under its header (GRE-188 §7.2), in two steps (founder,
/// 2026-11-28): while they are blocked the bar offers only Load images, so it stays one short line;
/// once loaded it offers "Always load from" the sender, with a close button. The blocked bar has no
/// close: nothing else on screen can load that message's images.
struct RemoteImagesBar: View {
    enum Step: Equatable {
        case blocked
        /// Blocked, and Gmail could not verify the sender (security review L2): says why a trusted
        /// sender's images did not load.
        case unconfirmed
        /// Loaded with Load images; the sender can still be trusted for good.
        case offerAlways(senderAddress: String)
    }

    let step: Step
    var onLoad: () -> Void = {}
    var onAlways: () async -> Void = {}
    var onClose: () -> Void = {}

    /// Shown only while a message's remote images are blocked and it references some (§7.2).
    static func isShown(for message: ReadingMessage) -> Bool {
        message.imagePolicy == .embeddedOnly && message.hasRemoteImages
    }

    /// Which blocked bar a message gets.
    static func blockedStep(for message: ReadingMessage) -> Step {
        message.senderAuthenticated == false ? .unconfirmed : .blocked
    }

    static func caption(_ step: Step) -> String {
        switch step {
        case .blocked: "Remote images hidden."
        case .unconfirmed: "Remote images hidden. Gmail could not verify the sender."
        case .offerAlways: "Images loaded."
        }
    }

    static let alwaysTitle = "Always load from this sender"

    var body: some View {
        switch step {
        case .blocked, .unconfirmed:
            NoticeBar(systemImage: "photo", text: Self.caption(step)) {
                Button("Load images", action: onLoad)
                    .buttonStyle(NoticeBarButtonStyle())
            }
        case .offerAlways(let senderAddress):
            NoticeBar(systemImage: "photo", text: Self.caption(step), onClose: onClose) {
                // "this sender", not the address (founder, 2026-11-28): the bar sits on that sender's
                // message, so it is unambiguous; the exact address it will trust is in the help.
                Button(Self.alwaysTitle) { Task { await onAlways() } }
                .buttonStyle(NoticeBarButtonStyle())
                .help("Always load images from \(senderAddress)")
            }
        }
    }
}
