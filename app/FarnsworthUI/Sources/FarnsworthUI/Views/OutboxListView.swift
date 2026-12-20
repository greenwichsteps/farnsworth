import SwiftUI

/// Middle-column pane shown when the sidebar selection is `.outbox`. Lists queued/sending/failed
/// sends with Retry (failed/queued) and Cancel (confirmed first, never while sending) actions,
/// mirroring `MailRowView`'s palette usage.
struct OutboxListView: View {
    @Environment(\.palette) private var palette
    let coordinator: MailboxCoordinator

    var body: some View {
        List(coordinator.outboxList.entries) { entry in
            OutboxRowView(entry: entry, coordinator: coordinator)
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
