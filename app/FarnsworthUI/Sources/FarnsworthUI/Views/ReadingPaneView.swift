import SwiftUI
import AppKit

/// The reading pane column: the empty state, or the open conversation (GRE-447 `ConversationView`).
struct ReadingPaneView: View {
    let model: ReadingPaneModel
    let coordinator: MailboxCoordinator

    var body: some View {
        // The trial panel takes the whole pane in place of this content (empty pane and every conversation)
        // until its X is clicked (subscription plan, Task 12; founder, 2026-12-10). See `SubscriptionGate`.
        SubscriptionGate(coordinator: coordinator) {
            Group {
                if coordinator.selectedTargets.count > 1 {
                    // Several rows selected: there is no one conversation to show, and saying so is part
                    // of what the selection MEANS. `selectFromList` has already cleared the pane, so this
                    // arm is what stops the column falling back to "No conversation selected", which would
                    // be false while four rows sit highlighted beside it (GRE-194).
                    EmptyStateView(message: BulkTriage.selectionSummary(count: coordinator.selectedTargets.count,
                                                                        mode: coordinator.listMode),
                                   paintsBackground: false)
                } else if model.messages.isEmpty {
                    EmptyStateView(message: coordinator.listMode.readingPanePrompt, paintsBackground: false)
                } else {
                    ConversationView(model: model, coordinator: coordinator)
                }
            }
        }
        // The pane's colour sits on the GROUP, not on the ScrollView, and that placement is the point.
        // A ScrollView in a split-view column extends into the titlebar strip by design so its content
        // can scroll under the toolbar, and a background attached to it follows that frame, painting
        // the strip too. That is what stopped `toolbarBand` from ever showing over this column
        // (GRE-432): whatever the band drew, the pane's own colour covered. On the Group it stops at
        // the safe area, leaving the strip to the band, while the ScrollView still scrolls under.
        // The same system colour as the message list beside it, so the two content columns read as one
        // ground. TWO surfaces now differ from it rather than one: the sidebar, which macOS 27 paints
        // in its own material and runs to the window's edges, and the toolbar band above these columns,
        // which GRE-470 moved onto `palette.chrome`. The macOS 26 reading of "one ground, one floating
        // panel on top of it" (founder, 2026-09-11) no longer describes this window.
        //
        // Messages no longer sit on cards (GRE-447): they share this ground and are separated by
        // `palette.border` hairlines, which is what fill alone could not do once card and ground were
        // both #FFFFFF in light mode.
        // Fills the column. Without this the Group is only as big as its content, so an EMPTY pane
        // showed the window background instead of this colour.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // "Email links open in Mail." while this copy is not the default (GRE-538). An inset, not an
        // overlay, so it pushes the conversation down rather than covering its first line; it renders
        // nothing when not shown, so the pane is exactly as before.
        .safeAreaInset(edge: .top, spacing: 0) {
            DefaultMailAppBanner().background(Color(nsColor: .windowBackgroundColor))
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
