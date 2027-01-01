import AppKit
import SwiftUI

/// "Farnsworth isn't your default email app." at the top of the reading pane, with Set as Default and a
/// close button, while this copy of the app is not the default email app (GRE-538, parity with other Mac mail apps; founder
/// 2026-11-02). Settings > General > Default email app stays the permanent home of the choice; this only
/// says it exists. Closed, it stays closed (a presentation preference, fine under A-001).
struct DefaultMailAppBanner: View {
    /// Whether it may show at all. Only the app target sets it, so the test runner (never the default
    /// email app) renders no banner in every existing view test.
    @Environment(\.offersDefaultMailApp) private var offers
    @AppStorage(Self.dismissedKey) private var dismissed = false
    @State private var isDefault = true   // until the first read, say nothing
    /// Why the last Set as Default did not make this copy the default (`DefaultMailApp.note`).
    @State private var note: String?

    static let dismissedKey = "defaultMailAppBannerDismissed"

    /// Pure: shown only while this copy is not the default and the user has not closed it.
    static func isShown(offers: Bool, isDefault: Bool, dismissed: Bool) -> Bool {
        offers && !isDefault && !dismissed
    }

    var body: some View {
        Group {
            if Self.isShown(offers: offers, isDefault: isDefault, dismissed: dismissed) {
                DefaultMailAppBar(note: note, onMakeDefault: makeDefault, onDismiss: { dismissed = true })
            }
        }
        .onAppear(perform: refresh)
        // The choice can also change elsewhere (Apple Mail's own setting, the Settings row), so re-read
        // on return. Declining macOS's own confirmation just leaves the banner as it was.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func makeDefault() {
        Task {
            var succeeded = true
            do { try await DefaultMailApp.makeThisAppDefault() } catch { succeeded = false }
            let handler = DefaultMailApp.currentHandler()
            note = DefaultMailApp.note(succeeded: succeeded, handler: handler,
                                       handlerIsFarnsworth: DefaultMailApp.isFarnsworth(handler), app: Bundle.main.bundleURL)
            refresh()
        }
    }

    private func refresh() {
        guard offers else { return }
        isDefault = DefaultMailApp.isDefault(handler: DefaultMailApp.currentHandler(), app: Bundle.main.bundleURL)
    }
}

/// The bar itself, with nothing to read from the system, so a test can render it at any width.
struct DefaultMailAppBar: View {
    @Environment(\.palette) private var palette
    var note: String? = nil
    let onMakeDefault: () -> Void
    let onDismiss: () -> Void

    /// About Farnsworth, not about whichever app has links now, as Chrome's "isn't your default browser"
    /// is (founder, 2026-11-02: "Email links open in Safari." read as a statement about Safari).
    static let message = "Farnsworth isn't your default email app."
    static let action = "Set as Default"

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
            Image(systemName: "envelope")
                .foregroundStyle(palette.textMuted.color)
                .accessibilityHidden(true)
            // The line and the button wrap rather than squeeze: the pane can be 320 pt wide.
            FlowLayout(spacing: Space.s3, lineSpacing: Space.s1) {
                Text(Self.message)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.text.color)
                Button(Self.action, action: onMakeDefault)
                    .buttonStyle(.plain)
                    .font(DSFont.sans(FontSize.sm, weight: .medium))
                    .foregroundStyle(palette.accent.color)
                if let note {
                    Text(note)
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.textMuted.color)
                }
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .foregroundStyle(palette.textMuted.color)
                .help("Don't show this again (Settings > General keeps the choice)")
                .accessibilityLabel("Close")
        }
        .padding(Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct OffersDefaultMailAppKey: EnvironmentKey { static let defaultValue = false }

public extension EnvironmentValues {
    /// Set by the app target only (GRE-538); see `DefaultMailAppBanner.offers`.
    var offersDefaultMailApp: Bool {
        get { self[OffersDefaultMailAppKey.self] }
        set { self[OffersDefaultMailAppKey.self] = newValue }
    }
}
