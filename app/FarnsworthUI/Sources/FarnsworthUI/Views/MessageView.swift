import SwiftUI
import MailStore

/// One open message (GRE-447 spec §9.4, §9.5).
///
/// Standalone on purpose: it takes a single `ReadingMessage` and closures and knows nothing about the
/// thread, so non-threaded mode (GRE-448) can show one on its own.
struct MessageView: View {
    @Environment(\.palette) private var palette
    let message: ReadingMessage
    /// The invitation banner's lookups of other copies of this event (GRE-382).
    let store: MailStore
    /// Nil for a message shown on its own (GRE-448 §8.3): there is nothing to collapse it into, so the
    /// header takes no tap and offers no Collapse action.
    let onCollapse: (() -> Void)?
    let onToggleStar: () async -> Void
    /// Reply, the read toggle, trash, the links and View Raw Source, bundled (GRE-476). The visible
    /// Reply button and the ellipsis menu read the same values the right-click menu does, so a
    /// caption or a destination cannot differ between them.
    let menu: MessageMenuActions
    /// GRE-188 §7.2: "Load images" on this message, and then "Always load from" its sender.
    let onLoadImages: () -> Void
    let onAlwaysLoadImages: () async -> Void
    /// After Load images: whether the bar offers Always for the sender, and closing that offer.
    var offersAlwaysLoad = false
    var onCloseAlwaysLoad: () -> Void = {}
    /// The spam bar's Not Spam (GRE-523). Required, not optional: a bar drawn with no action behind
    /// its button would be a dead control.
    let onNotSpam: () async -> Void
    /// The sender token's menu (GRE-480): compose to this address, and search for it.
    let onNewMessageTo: (String) -> Void
    let onSearchFor: (String) -> Void
    /// The download-failed alert going up (true) or down (false), for `isModalPresented` (GRE-443).
    let onAttachmentAlert: (Bool) -> Void
    /// GRE-571: Copy and Open from the sign-in bar. Defaulted so renders and tests need not pass them.
    var onCopyCode: (String) -> Void = { _ in }
    var onOpenLink: (URL) -> Void = { _ in }
    /// This message's subject when it differs from the conversation's title, else nil
    /// (`ReadingPaneModel.ownSubject`). Shown under the sender, as another Mac mail app does.
    var ownSubject: String? = nil
    @State private var showQuote = false
    /// Whether the email view found quoted history to fold (GRE-275): reported by the web view once it
    /// has read the document, so the "•••" appears then, as the height does.
    @State private var hasQuote = false
    /// Which recipient lines the user has expanded, keyed by label ("To:", "Cc:", "Bcc:"). Local to the
    /// open message: expanding one message's recipients says nothing about another's.
    @State private var expandedRecipients: Set<String> = []

    var body: some View {
        // s2, not s3: the header, the bars and the body read as one block (founder, 2026-09-28, against
        // another Mac mail app: "we are wasting a lot of vertical space ... towards the top of the reading pane").
        VStack(alignment: .leading, spacing: Space.s2) {
            // The menu goes on the HEADER, never on the whole message: the body is a `WKWebView` and
            // wrapping it would take the right-click away from WebKit's own Copy menu (GRE-476).
            header.modifier(MessageContextMenu(message: message, actions: menu))
            // Open messages only: a collapsed row is `CollapsedMessageRow`, which has no bar (§7.2).
            // Spam first, as another Mac mail app orders them: it is also why the images below are blocked.
            if SpamBar.isShown(for: message) { SpamBar(onNotSpam: onNotSpam) }
            // GRE-574: never with the spam bar (Spam offers no Unsubscribe), above the images bar.
            if UnsubscribeBar.isShown(for: message), !menu.isUnsubscribeBarClosed, let onUnsubscribe = menu.onUnsubscribe {
                UnsubscribeBar(done: menu.isUnsubscribed, onClose: menu.onCloseUnsubscribeBar, onUnsubscribe: onUnsubscribe)
            }
            if RemoteImagesBar.isShown(for: message) {
                RemoteImagesBar(step: RemoteImagesBar.blockedStep(for: message), onLoad: onLoadImages)
            } else if offersAlwaysLoad {
                RemoteImagesBar(step: .offerAlways(senderAddress: message.senderAddress),
                                onAlways: onAlwaysLoadImages, onClose: onCloseAlwaysLoad)
            }
            // No spacing between the banner and the body: the banner may draw nothing (Calendar off) and
            // brings its own gap when it does draw. The sign-in bar sits here for the same reason.
            VStack(alignment: .leading, spacing: 0) {
                // A sign-in code or link, for 15 minutes after arrival (GRE-571). Re-checked every 30 s,
                // since the pane is not rebuilt on a timer. Added only while the message can still be
                // fresh when this body is evaluated (I1), so an old message carries no timer at all, and
                // in this spacing-0 stack, so an empty one (expired, or nothing found) leaves no gap.
                if message.loginWords != nil, let context = message.loginContext, Date() < LoginCode.expires(context) {
                    TimelineView(.periodic(from: .now, by: 30)) { tick in
                        if let offer = message.loginOffer(now: tick.date) {
                            LoginCodeBar(offer: offer, onCopy: onCopyCode, onOpen: onOpenLink)
                                .padding(.bottom, Space.s2)
                        }
                    }
                }
                if let invite = message.invite, InvitationBanner.isShown(for: invite) {
                    InvitationBanner(invite: invite, accountId: message.accountId, messageId: message.id, store: store)
                }
                bodyContent
            }
            if !message.attachments.isEmpty {
                AttachmentList(attachments: message.attachments, accountId: message.accountId,
                              onModalChange: onAttachmentAlert)
            }
        }
        // Less above than below: above is the subject or the previous row's hairline,
        // which already separates; below is what keeps one open message from running into the next.
        .padding(.top, Space.s2)
        .padding(.bottom, Space.s3)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: Space.s3) {
            SenderAvatar(name: message.sender, address: message.senderAddress)
            VStack(alignment: .leading, spacing: Space.s1) {
                // GRE-450: the full timestamp first, the numeric date when the pane is too narrow for it,
                // then the sender's address on its own line, so it is never cut (review 7 #3).
                ViewThatFits(in: .horizontal) {
                    senderLine(date: message.date)
                    senderLine(date: message.dateCompact)
                    senderLine(date: message.dateCompact, addressBelow: true)
                }
                if let ownSubject {
                    Text(ownSubject)
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.text.color)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The lines under the name: recipients on the left, actions on the right. With no
                // recipients the actions still sit here, on a line of their own (spec §9.4). When anyone
                // would be cut off beside the actions, the people go under them at full width
                // (`RecipientsAndActionsLayout`; founder, 2026-12-05). Neighbouring tokens overlap by
                // their hover padding, which only ever shows on one of them, so the space after a comma
                // is one ordinary gap rather than two paddings (founder, 2026-12-07).
                RecipientsAndActionsLayout(itemSpacing: -AddressToken.hoverInset) {
                    actions.recipientRole(.actions)
                    recipientLine("To:", message.to)
                    recipientLine("Cc:", message.cc)
                    recipientLine("Bcc:", message.bcc)
                }
            }
        }
        .modifier(CollapsesOnTap(onCollapse: onCollapse))
    }

    /// The sender and the timestamp on one line, at a given form of the date (GRE-450).
    ///
    /// Three of these go into a `ViewThatFits`, widest first, so the date shortens to `5/2/26` before the
    /// name loses a character. `ViewThatFits` measures each candidate at its IDEAL width, which here is
    /// the whole token plus the whole date, so the swap happens while everything still fits rather than
    /// after something has already truncated.
    ///
    /// **Dragging the window narrow shows the date collapse, expand, and collapse again.** That is the
    /// SIDEBAR, not this: it auto-collapses at 760pt (re-expands at 820) and hands roughly 220pt back to
    /// the two content columns, so the pane genuinely gets wider at one point on the way in and the full
    /// timestamp genuinely fits again. The date is reading its own column's width, which is the right
    /// input. Apple Mail has the same shape for the same reason. Founder saw it and chose to leave it
    /// (2026-09-21); fixing it would mean teaching the date about the sidebar. That makes it slightly eager, and eager is
    /// the right side to err on, because the founder's rule is that the name is worth more than the
    /// minute is. When even the short date leaves no room, the `<address>` moves under the name instead of
    /// being cut: a long name written by a stranger must not be able to push the real address out of sight.
    private func senderLine(date: String, addressBelow: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
            AddressToken(person: Person(name: message.sender,
                                        address: message.senderAddressDisplay),
                         showsAddress: true, addressBelow: addressBelow,
                         onNewMessage: onNewMessageTo, onSearch: onSearchFor,
                         // The same captured action as the message menu (GRE-577).
                         block: menu.blockAction, onBlock: menu.onBlock)
                // The name's text lines up with "To:" under it; the hover pill hangs outside
                // (founder, 2026-12-05).
                .padding(.leading, -AddressToken.hoverInset)
            Spacer(minLength: Space.s2)
            Text(date)
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.textMuted.color)
                .lineLimit(1)
                // Below the last candidate's width the name is what gives. Without this the two share
                // the shortfall and the name truncates while the date still had characters to spare.
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// A recipient line: the label, then one token per person (GRE-483).
    ///
    /// This used to be a single `Text` of joined names with two-line truncation. Tokens cannot truncate
    /// as one string, so the list is capped by `RecipientDisplay` and the remainder sits behind a
    /// "+N more" that expands in place, which keeps the header a predictable height on a mailing list
    /// while leaving everyone reachable (founder decision, 2026-09-18).
    @ViewBuilder
    private func recipientLine(_ label: String, _ people: [Person]) -> some View {
        if !people.isEmpty {
            let split = RecipientDisplay.split(people, expanded: expandedRecipients.contains(label))
            // The same size as the message text, which is the rule the founder set on
            // 2026-09-22 ("the header must not read as a caption of itself"). What changed on
            // 2026-09-23 is the SIZE both of them settled on, not the rule.
            Text(label)
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.text.color)
                .recipientRole(.label)
            ForEach(Array(split.shown.enumerated()), id: \.element.id) { index, person in
                AddressToken(person: person, showsAddress: false,
                             onNewMessage: onNewMessageTo, onSearch: onSearchFor,
                             trailingComma: RecipientDisplay.takesComma(at: index, shown: split.shown.count,
                                                                        hidden: split.hidden))
                    .recipientRole(.item(inset: AddressToken.hoverInset))
            }
            if split.hidden > 0 {
                Button("+\(split.hidden) more") { expandedRecipients.insert(label) }
                    .buttonStyle(.plain)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.accent.color)
                    .recipientRole(.item(inset: 0))
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 0) {
            if message.isDraft { DraftChip().padding(.trailing, Space.s1) }
            else if message.isSent { SentChip().padding(.trailing, Space.s1) }
            if let onTrashDraft = menu.onTrashDraft {
                let direction: TrashAction = message.isInTrash ? .putBack : .trash
                Button(action: onTrashDraft) { Image(systemName: DraftTrashButton.icon(direction)) }
                    .buttonStyle(IconButtonStyle(palette: palette))
                    .help(DraftTrashButton.caption(direction))
                    .accessibilityLabel(DraftTrashButton.caption(direction))
            }
            StarButton(isStarred: message.isStarred, starredColor: palette.accent.color,
                       emptyColor: palette.textMuted.color, action: onToggleStar)
                .padding(Space.s2)
            Button(action: menu.onReply) { Image(systemName: "arrowshape.turn.up.left") }
                .buttonStyle(IconButtonStyle(palette: palette))
                .help("Reply")
                .accessibilityLabel("Reply")
            // The SAME items as the right-click menu (GRE-476). It used to be a hand-made short list
            // of three, which is how a surface drifts from the one beside it.
            Menu {
                MessageMenuItems(message: message, actions: menu)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
            .accessibilityLabel("More")
        }
        // The buttons keep their 8pt pad, which is their hover pill and their click target, but the
        // row stops claiming it as HEIGHT: at full height it was ~30pt against an 18pt To: line and
        // stretched the whole header (founder, 2026-09-28). The pill draws past the row's frame.
        .padding(.vertical, -Space.s1)
    }

    @ViewBuilder
    private var bodyContent: some View {
        switch message.body {
        case .plain(let visible, let quoted):
            // Addresses and web links are links, as in an HTML email (`PlainTextLinks`).
            Text(PlainTextLinks.attributed(visible))
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.text.color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let quoted {
                quoteToggle
                if showQuote {
                    Text(PlainTextLinks.attributed(quoted))
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.textMuted.color)
                        .textSelection(.enabled)
                }
            }
        case .html(let html):
            // Sender HTML is authored for light, so it always renders light: the web view pins a light
            // appearance, and the email sits on white with no padding. In dark mode that reads as a
            // rounded white block edge to edge; in light mode nothing is visible. The rounding applies in
            // both themes, so the email sits in the same place either way (spec §9.5; founder, 2026-09-14).
            EmailMessageView(html: html, imagePolicy: message.imagePolicy,
                             selectionRef: MessageRef(accountId: message.accountId, id: message.id),
                             quoteShown: $showQuote, onHasQuote: { hasQuote = $0 })
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: Radius.md))
            if hasQuote { quoteToggle }
        case .loading:
            // Said, not implied: an empty pane or the previous email reads as the app stalling
            // (founder, 2026-09-29). Everything else about the message is already on screen.
            LoadingBodyLine()
        case .unavailable:
            // Reopening the conversation tries the download again: the body is still missing, so the
            // open flow fetches it.
            Text("This message couldn't be downloaded from Gmail. Open it again to retry.")
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.textMuted.color)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var quoteToggle: some View {
        Button(action: { showQuote.toggle() }) {
            Image(systemName: "ellipsis")
                .padding(.horizontal, Space.s2)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(palette.surfaceRaised.color)
                    .overlay(RoundedRectangle(cornerRadius: Radius.sm).stroke(palette.border.color, lineWidth: 1)))
        }
        .buttonStyle(.plain)
        .help(showQuote ? "Hide quoted text" : "Show quoted text")
    }
}

/// Collapse-on-tap for an open message's header, or nothing at all when there is nothing to collapse
/// into (GRE-448 §8.3). The gesture and the accessibility action are withheld together, so VoiceOver
/// never offers a Collapse that does nothing.
private struct CollapsesOnTap: ViewModifier {
    let onCollapse: (() -> Void)?

    func body(content: Content) -> some View {
        if let onCollapse {
            // Tapping the header anywhere outside its buttons closes the message (spec §7).
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: onCollapse)
                // A plain stack is not an accessibility element, so an action on it is never offered.
                // `.contain` makes it one while keeping the star, Reply and More buttons reachable inside it.
                .accessibilityElement(children: .contain)
                .accessibilityAction(named: "Collapse", onCollapse)
        } else {
            content.accessibilityElement(children: .contain)
        }
    }
}

/// "Loading from Gmail…" while a body downloads, and, past `slowAfter`, a line that says it is taking
/// a while (2026-11-10 review: during a first sync a body was refused and retried for 1 min 45 s under
/// a line that never changed, which reads as a message that will not open). Gmail's refusals are retried
/// inside the client, so the pane cannot see them; how long it has waited is what it can say.
struct LoadingBodyLine: View {
    @Environment(\.palette) private var palette
    @State private var slow = false
    static let slowAfter: Duration = .seconds(8)

    static func text(slow: Bool) -> String {
        slow ? "Still loading. Gmail is slow to answer, so this can take a minute." : "Loading from Gmail…"
    }

    var body: some View {
        HStack(spacing: Space.s2) {
            ProgressView().controlSize(.small)
            Text(Self.text(slow: slow))
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.textMuted.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: Self.slowAfter)
            if !Task.isCancelled { slow = true }
        }
    }
}
