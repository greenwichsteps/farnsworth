import SwiftUI

struct SyncingView: View {
    @Environment(\.palette) private var palette
    /// First-run Phase 1 progress; nil (or total 0) shows the indeterminate spinner, e.g. before the
    /// message-ID list has been fetched or on a mailbox small enough that progress never reports.
    var progress: (done: Int, total: Int)? = nil

    var body: some View {
        SessionScaffold {
            if let progress, progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                    .frame(width: 240)
                Text("Syncing your mailbox: \(progress.done.formatted()) of \(progress.total.formatted())")
                    .font(DSFont.sans(FontSize.base))
                    .foregroundStyle(palette.textMuted.color)
            } else {
                ProgressView()
                Text("Syncing your mailbox")
                    .font(DSFont.sans(FontSize.base))
                    .foregroundStyle(palette.textMuted.color)
            }
        }
    }
}
