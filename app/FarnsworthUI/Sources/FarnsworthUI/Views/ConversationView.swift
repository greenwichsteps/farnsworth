import SwiftUI
import MailStore

/// The open conversation (GRE-447): the header, then the rows `ConversationLayout` decides, separated by
/// hairlines. Replaces the GRE-187 stack of bordered cards.
///
/// The chip × and the message stars go through the coordinator's `...InOpenConversation` methods, which
/// act on the conversation this view is drawing. The selection can already point at a newer thread
/// whose load has not committed, so nothing here reads `selectedTarget`.
struct ConversationView: View {
    @Environment(\.palette) private var palette
    let model: ReadingPaneModel
    let coordinator: MailboxCoordinator
    var body: some View {
        ScrollViewReader { proxy in
            scroller
                // Presented from the COORDINATOR, not from local state, so `isModalPresented` reads
                // it directly and cannot be left stuck true when this view is torn down with the
                // sheet up. The binding only ever writes nil: opening is the menu's job.
                .sheet(item: Binding(get: { coordinator.rawSourceMessageID.map(RawSourceRequest.init) },
                                     set: { if $0 == nil { coordinator.dismissRawSource() } })) {
                    RawSourceSheet(messageID: $0.messageID, accountId: $0.accountId)
                }
                // Only when a load COMMITS a conversation (GRE-478). Keying this on the message array
                // would re-scroll when a message is merely removed, so throwing a draft away would yank
                // the pane to the bottom. The hop to the next runloop turn is because the rows for the
                // conversation that just committed have not been laid out yet in this pass, so a
                // `scrollTo` here would anchor against the PREVIOUS conversation's geometry.
                // GRE-577: whether each sender is blocked, read from the accounts' Gmail filters at most
                // every five minutes, so the menus can say Block or Unblock.
                .task(id: model.committedLoads) {
                    await coordinator.refreshBlockedSenders(accountIds: Set(model.messages.map(\.accountId)))
                }
                .onChange(of: model.committedLoads) {
                    guard let anchor = model.openingAnchorID else { return }
                    Task { @MainActor in
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
        }
    }

    private var scroller: some View {
        let items = model.layoutItems
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ConversationHeader(
                    subject: model.subject,
                    chips: model.labelChips,
                    allExpanded: model.allExpanded,
                    showsExpandAll: !model.isSingleMessage,
                    onRemoveChip: { chip in
                        Task { await coordinator.removeLabelFromOpenConversation(labelID: chip.id) }
                    },
                    onToggleAll: { model.setAllExpanded(!model.allExpanded) })
                    .padding(.bottom, Space.s2)
                    // Newest first opens scrolled here (`openingAnchorID`).
                    .id(ReadingPaneModel.conversationTopID)
                // No rule under the subject (founder, 2026-11-28, another Mac mail app's way): the title sits with
                // the first message, and rules separate messages only. This replaces spec §5 ruling R8.

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    // A fold draws its own double rule, so no hairline touches it.
                    if index > 0, !items[index - 1].isFold, !item.isFold {
                        Rectangle().fill(palette.border.color).frame(height: 1)
                    }
                    row(for: item)
                }
            }
            // Less on top than at the sides: the subject sits right under the toolbar, and the full
            // s5 there read as dead space beside another Mac mail app (founder, 2026-09-28).
            .padding(.horizontal, Space.s5)
            .padding(.top, Space.s4)
            .padding(.bottom, Space.s5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // GRE-469 established that this app asks before discarding written content, and a draft in a
        // thread is written content. The pending id lives on the coordinator so the dialog joins
        // `isModalPresented` (GRE-440 lesson 2), not in local @State.
        .confirmationDialog("Move this draft to Trash?", isPresented: trashConfirmation) {
            // The id is read HERE, synchronously, and handed to `trashDraft`. Confirming dismisses the
            // dialog, which clears `draftPendingTrash` through the binding below before this Task's body
            // runs, so re-reading it inside the Task would find nil and do nothing.
            //
            // The account comes from THIS message's own `ReadingMessage.accountId` (final review, GRE-205
            // unification), read here too in the SAME synchronous moment, rather than from
            // `reading.accountID` inside the `Task` or from the pane-level value: a pane-level "current
            // account" and a per-message one are the same fact told two ways, and `model.message(id)` is
            // the one that cannot disagree with the draft actually being trashed. Reading it after the
            // `Task {}` hop would also race a conversation switch the user makes between pressing this
            // button and the Task actually running.
            Button("Move to Trash", role: .destructive) {
                guard let id = coordinator.draftPendingTrash, let message = model.message(id) else { return }
                Task { await coordinator.trashDraft(messageID: id, accountID: message.accountId) }
            }
            Button("Cancel", role: .cancel) { coordinator.cancelTrashDraft() }
        } message: {
            Text("You can restore it from Trash later.")
        }
        // GRE-574: confirm, then the method, then the archive question (founder, 2026-11-06), as an
        // NSAlert sheet (`UnsubscribeAlert`), whose first button takes Return: Cancel, wherever the other
        // button sends something out (review M8). The dialog lives on the coordinator so it joins
        // `isModalPresented`.
        .modifier(UnsubscribeAlertPresenter(coordinator: coordinator))
        // GRE-577 (founder, 2026-11-06): confirm before blocking, with the offer for existing mail.
        // Coordinator state, so it joins `isModalPresented`; the request is read synchronously and
        // handed to `confirmBlock`, since confirming clears `blockPending` through the binding.
        .confirmationDialog(blockTitle, isPresented: blockConfirmation, presenting: coordinator.blockPending) { request in
            Button("Block") { Task { await coordinator.confirmBlock(request, moveExisting: false) } }
            Button("Block and Move Existing Mail to Trash") {
                Task { await coordinator.confirmBlock(request, moveExisting: true) }
            }
            Button("Cancel", role: .cancel) { coordinator.cancelBlock() }
        } message: { _ in
            Text("Future messages will go to Trash.")
        }
    }

    private var blockTitle: String {
        coordinator.blockPending.map { "Block \($0.address)?" } ?? ""
    }

    private var blockConfirmation: Binding<Bool> {
        Binding(get: { coordinator.blockPending != nil },
                set: { if !$0 { coordinator.cancelBlock() } })
    }

    /// What a draft row's own trash control does, in whichever direction applies (GRE-481).
    ///
    /// Trashing asks first, because it discards written content (the GRE-469 rule). Putting back does
    /// NOT ask: restoring is not destructive, and a confirmation on an undo is friction for nothing.
    /// Nil on anything that is not a draft, which is what keeps the control and its context menu off
    /// every other row.
    private func draftBinAction(_ message: ReadingMessage, _ id: String) -> (() -> Void)? {
        guard message.isDraft else { return nil }
        if message.isInTrash {
            // `message.accountId`, not `model.accountID` (GRE-205, final review unification): `message`
            // is already the exact row this control belongs to, captured by value into this closure at
            // BUILD time (the same synchronous-capture reasoning as the confirmation dialog above), so
            // there is nothing left to look up and nothing for a pane-level account to disagree with.
            return { Task { await coordinator.putBackDraft(messageID: id, accountID: message.accountId) } }
        }
        return { coordinator.requestTrashDraft(messageID: id) }
    }

    /// Everything the per-message menu can do, for one message (GRE-476 item 2).
    ///
    /// Built once here and handed to BOTH the collapsed row and the open message, so the right-click
    /// menu, the header's ellipsis and the visible Reply button all act on the same values. The
    /// triage entries target `.message(id)`, not the open conversation: this menu is about one
    /// message, which is what `MailTarget` exists to be able to say (GRE-448).
    private func menuActions(_ message: ReadingMessage, _ id: String) -> MessageMenuActions {
        // Decided ONCE, here, and carried into the menu with its caption. Recomputing either of these
        // where the menu draws is what let "Mark as Read" mark a message unread and "Trash Message"
        // restore one (whole-branch review, findings 1 and 2).
        let trash: TrashAction = message.isInTrash ? .putBack : .trash
        return MessageMenuActions(
            // `message.accountId`, not a lookup: `ReadingMessage` already carries it, so
            // `ComposeModel.Intent` can be built straight from what this menu was already handed
            // (fix round 1 on GRE-205 Task 8).
            onReply: { coordinator.compose(.reply(parentID: id, accountId: message.accountId)) },
            onReplyAll: { coordinator.compose(.replyAll(parentID: id, accountId: message.accountId)) },
            onForward: { coordinator.compose(.forward(parentID: id, accountId: message.accountId)) },
            onForwardAsAttachment: { coordinator.compose(.forwardAsAttachment(parentID: id, accountId: message.accountId)) },
            // `message.accountId` (GRE-205, final review unification), same as the compose actions
            // above: `message` is captured by value at the moment this menu is built, not re-read inside
            // the `Task`, and it is the one account this message could possibly belong to -- no guard,
            // because there is nothing left that could be missing.
            onToggleRead: {
                Task { await coordinator.toggleRead(.message(account: message.accountId, id: id)) }
            },
            onTrashMessage: {
                Task { await coordinator.trashMessage(trash, messageID: id, accountID: message.accountId) }
            },
            onViewRawSource: { coordinator.requestRawSource(messageID: id, accountId: message.accountId) },
            // This message alone, and its own image policy: the user allows images per message, so a
            // printed single message shows exactly what they were looking at.
            onPrint: {
                ConversationPrinter.print(subject: model.subject, messages: [message],
                                          imagePolicy: message.imagePolicy)
            },
            onExportPDF: {
                ConversationPrinter.exportPDF(subject: model.subject, messages: [message],
                                              imagePolicy: message.imagePolicy)
            },
            readAction: .readToggle(isUnread: message.isUnread),
            trashAction: trash,
            onTrashDraft: draftBinAction(message, id),
            // GRE-577: decided once, here, with its caption; the message's own account.
            blockAction: coordinator.blockAction(for: message),
            onBlock: { action in Task { await coordinator.perform(action) } },
            // GRE-574: only where the pane decided the message offers it.
            onUnsubscribe: message.unsubscribe == nil ? nil : {
                coordinator.requestUnsubscribe(messageID: id, accountID: message.accountId)
            },
            isUnsubscribed: coordinator.hasUnsubscribed(messageID: id, accountID: message.accountId),
            onCloseUnsubscribeBar: { coordinator.hideUnsubscribeBar(messageID: id, accountID: message.accountId) },
            isUnsubscribeBarClosed: coordinator.isUnsubscribeBarHidden(messageID: id, accountID: message.accountId))
    }

    /// The dialog is presented whenever a draft is pending, and any dismissal clears it. Written as a
    /// derived binding rather than `@State` so there is one source of truth: the same value that makes
    /// `isModalPresented` true.
    private var trashConfirmation: Binding<Bool> {
        Binding(get: { coordinator.draftPendingTrash != nil },
                set: { if !$0 { coordinator.cancelTrashDraft() } })
    }

    /// A message shown on its own (GRE-448) cannot close: the pane holds only this message, so there is
    /// nothing to collapse it into (spec §8.3).
    private func collapseAction(_ id: String) -> (() -> Void)? {
        model.isSingleMessage ? nil : { model.toggleExpanded(id) }
    }

    @ViewBuilder
    private func row(for item: ConversationItem) -> some View {
        switch item {
        case .fold(let ids):
            FoldRow(count: ids.count) { model.reveal(ids) }
        case .collapsed(let id):
            if let message = model.message(id) {
                // `message.accountId` throughout (GRE-205, final review unification): `message` is read
                // synchronously at this render and captured by value into the closures below, which is
                // what makes it safe against `StarButton`'s own `Task {}` wrapper -- the value cannot
                // change out from under a closure that already captured it, whether it comes from this
                // message or from the pane. Reading it from the message itself, rather than a
                // separately-tracked pane-level account, removes a second fact that could disagree.
                CollapsedMessageRow(message: message,
                                    // A draft is not a message to read, it is work to resume, so its
                                    // row reopens compose on that exact draft rather than expanding
                                    // a body the user cannot edit in place (GRE-468).
                                    onOpen: {
                                        if message.isDraft { coordinator.compose(.editDraft(messageID: id, accountId: message.accountId)) }
                                        else { model.toggleExpanded(id) }
                                    },
                                    onToggleStar: {
                                        await coordinator.toggleStarInOpenConversation(messageID: id, accountId: message.accountId)
                                    },
                                    menu: menuActions(message, id))
            }
        case .expanded(let id):
            if let message = model.message(id) {
                MessageView(message: message, store: coordinator.store,
                            onCollapse: collapseAction(id),
                            onToggleStar: {
                                await coordinator.toggleStarInOpenConversation(messageID: id, accountId: message.accountId)
                            },
                            menu: menuActions(message, id),
                            // The message drawn here, never the selection (GRE-188 §7.2).
                            onLoadImages: { model.loadImages(messageID: id) },
                            onAlwaysLoadImages: { await model.alwaysLoadImages(from: message.senderAddress) },
                            offersAlwaysLoad: model.offersAlwaysLoad(messageID: id),
                            onCloseAlwaysLoad: { model.closeAlwaysLoadOffer(messageID: id) },
                            // The conversation on screen, never the selection (GRE-523).
                            onNotSpam: { await coordinator.notSpamOpenConversation() },
                            // From the account whose mail this is (GRE-512): you are viewing that mailbox.
                            onNewMessageTo: { coordinator.compose(.new(to: $0, accountId: message.accountId)) },
                            onSearchFor: { address in Task { await coordinator.submitSearch(address) } },
                            onAttachmentAlert: { up in
                                up ? coordinator.viewDidPresentModal() : coordinator.viewDidDismissModal()
                            },
                            onCopyCode: { coordinator.copyLoginCode($0) },
                            onOpenLink: { coordinator.openLoginLink($0) },
                            ownSubject: ReadingPaneModel.ownSubject(message.subject, title: model.subject))
            }
        }
    }
}

/// One raw-source request. `sheet(item:)` needs an `Identifiable`, and a bare `MessageRef?` is not one.
struct RawSourceRequest: Identifiable, Equatable {
    let ref: MessageRef
    var messageID: String { ref.id }
    var accountId: String { ref.accountId }
    var id: MessageRef { ref }

    init(_ ref: MessageRef) { self.ref = ref }
}
