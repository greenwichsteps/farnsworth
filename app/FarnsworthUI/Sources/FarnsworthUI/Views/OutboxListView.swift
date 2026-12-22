import SwiftUI

/// Middle-column pane shown when the sidebar selection is `.outbox`. Lists queued/sending/failed
/// sends with Retry (failed/queued) and Cancel (confirmed first, never while sending) actions,
/// mirroring `MailRowView`'s palette usage. A row that failed the queue's check shows "Needs your
/// OK" with Open Draft and Discard instead (fix round 2026-12-20: fail visible).
struct OutboxListView: View {
    @Environment(\.palette) private var palette
    let coordinator: MailboxCoordinator

    var body: some View {
        VStack(spacing: 0) {
            List(coordinator.outboxList.entries) { entry in
                if entry.needsYourOK {
                    NeedsYourOKRowView(entry: entry, draftGone: coordinator.outboxList.goneDrafts.contains(entry.id),
                                       openDraft: {
                                           Task {
                                               await coordinator.outboxList.openDraft(
                                                   id: entry.id, accounts: coordinator.scopedAccounts) { id, account in
                                                       coordinator.compose(.editDraft(messageID: id, accountId: account))
                                                   }
                                           }
                                       },
                                       discard: {
                                           Task { await coordinator.outboxList.discard(id: entry.id, accounts: coordinator.scopedAccounts) }
                                       })
                } else {
                    OutboxRowView(entry: entry, coordinator: coordinator)
                }
            }
            if let notice = coordinator.outboxList.notice {
                Text(notice)
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(palette.danger.color)
                    .padding(Space.s2)
            }
        }
    }
}

/// A send the queue's check refused (`MailStore.QueueSigner`): never sent from here. Open Draft opens
/// the draft as Gmail has it in compose, where the user sees the real recipients and text and sends
/// it the normal way; Discard drops the row and keeps the draft in Drafts. The recipient and subject
/// shown come from the row, which another program may have written, so nothing is sent on them.
struct NeedsYourOKRowView: View {
    @Environment(\.palette) private var palette
    let entry: OutboxUIEntry
    let draftGone: Bool
    let openDraft: () -> Void
    let discard: () -> Void
    @State private var confirmingDiscard = false

    var body: some View {
        // One column, buttons under the text: the list can be as narrow as `MailboxColumns.listMin`.
        VStack(alignment: .leading, spacing: Space.s1) {
            Text(OutboxModel.needsYourOK)
                .font(DSFont.sans(FontSize.xs, weight: .medium))
                .padding(.horizontal, Space.s2)
                .background(Capsule().fill(palette.danger.color.opacity(0.12)))
                .foregroundStyle(palette.danger.color)
            Text(entry.to)
                .font(DSFont.sans(FontSize.sm, weight: .medium))
                .foregroundStyle(palette.text.color)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(entry.subject.isEmpty ? "(no subject)" : entry.subject)
                .font(DSFont.sans(FontSize.sm, weight: .regular))
                .foregroundStyle(palette.textMuted.color)
                .lineLimit(1)
            Text(draftGone ? OutboxModel.draftGoneExplanation : OutboxModel.needsYourOKExplanation)
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(palette.textMuted.color)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s1) {
                if !draftGone {
                    Button("Open Draft", action: openDraft)
                        .buttonStyle(.bordered)
                }
                Button("Discard") { confirmingDiscard = true }
                    .buttonStyle(.bordered)
                    .tint(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Space.s1)
        .confirmationDialog(OutboxModel.discardConfirmationTitle, isPresented: $confirmingDiscard) {
            Button("Discard", role: .destructive, action: discard)
            Button("Keep", role: .cancel) {}
        } message: {
            Text(OutboxModel.discardConfirmationMessage)
        }
    }
}

private struct OutboxRowView: View {
    @Environment(\.palette) private var palette
    let entry: OutboxUIEntry
    let coordinator: MailboxCoordinator
    @State private var confirmingCancel = false

    private var canRetry: Bool { entry.status == "failed" || entry.status == "queued" }

    var body: some View {
        HStack(alignment: .top, spacing: Space.s2) {
            VStack(alignment: .leading, spacing: Space.s1) {
                HStack {
                    Text(entry.to)
                        .font(DSFont.sans(FontSize.sm, weight: .medium))
                        .foregroundStyle(palette.text.color)
                    Spacer()
                    Text(entry.status)
                        .font(DSFont.sans(FontSize.xs, weight: .medium))
                        .padding(.horizontal, Space.s2)
                        .background(Capsule().fill(palette.accentTint.color))
                        .foregroundStyle(palette.accent.color)
                }
                Text(entry.subject.isEmpty ? "(no subject)" : entry.subject)
                    .font(DSFont.sans(FontSize.sm, weight: .regular))
                    .foregroundStyle(palette.textMuted.color)
                    .lineLimit(1)
                if let error = entry.error {
                    Text(error)
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(palette.danger.color)
                        .lineLimit(2)
                }
            }
            Spacer()
            VStack(spacing: Space.s1) {
                if canRetry {
                    Button("Retry") {
                        Task { await coordinator.outboxList.retry(id: entry.id, accounts: coordinator.scopedAccounts) }
                    }
                    .buttonStyle(.bordered)
                }
                // Not on a row being sent, and only after asking (review 3-compose-send #8): Cancel
                // deletes the message for good, not to Trash.
                if OutboxModel.canCancel(entry) {
                    Button("Cancel") { confirmingCancel = true }
                        .buttonStyle(.bordered)
                        .tint(.red)
                }
            }
        }
        .padding(.vertical, Space.s1)
        .confirmationDialog(OutboxModel.cancelConfirmationTitle, isPresented: $confirmingCancel) {
            Button("Delete Message", role: .destructive) {
                Task { await coordinator.outboxList.cancel(id: entry.id, accounts: coordinator.scopedAccounts) }
            }
            Button("Keep", role: .cancel) {}
        } message: {
            Text(OutboxModel.cancelConfirmationMessage)
        }
    }
}
