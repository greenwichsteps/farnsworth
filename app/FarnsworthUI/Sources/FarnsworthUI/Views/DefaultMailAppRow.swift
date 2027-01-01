import AppKit
import SwiftUI

/// Whether email links open here, and the one control that changes it (founder, 2026-09-29,
/// parity with other Mac mail apps).
///
/// "Default" means THIS copy of the app: a development build and an installed release share a bundle
/// id, so matching on the id would claim links come here while macOS sends them to the other copy.
public enum DefaultMailApp {
    public static let scheme = "mailto"

    /// Pure, for the test: is `handler` (what macOS opens `mailto:` with) the app at `app`?
    public static func isDefault(handler: URL?, app: URL) -> Bool {
        guard let handler else { return false }
        return handler.standardizedFileURL.resolvingSymlinksInPath().path
            == app.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// What macOS opens `mailto:` links with right now.
    @MainActor
    static func currentHandler() -> URL? {
        guard let probe = URL(string: "\(scheme):") else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: probe)
    }

    /// What to say after Set as Default when this copy still is not the default: macOS refused (or the user
    /// declined its confirmation), or macOS sends links to another copy of Farnsworth, which shares this one's
    /// bundle id (a second download, or one left in Downloads). Nil when it worked.
    static func note(succeeded: Bool, handler: URL?, handlerIsFarnsworth: Bool, app: URL) -> String? {
        if isDefault(handler: handler, app: app) { return nil }
        if succeeded, handlerIsFarnsworth, let handler {
            return "Email links open another copy of Farnsworth, in \(handler.deletingLastPathComponent().lastPathComponent)."
        }
        return "Email links still open in your current email app."
    }

    /// Whether `handler` is a copy of this app, by bundle id.
    @MainActor
    static func isFarnsworth(_ handler: URL?) -> Bool {
        guard let handler, let id = Bundle.main.bundleIdentifier else { return false }
        return Bundle(url: handler)?.bundleIdentifier == id
    }

    /// Asks macOS to make this app the default. macOS confirms with the user itself; nothing changes
    /// without that.
    @MainActor
    static func makeThisAppDefault() async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL,
                                                           toOpenURLsWithScheme: scheme)
    }
}

/// Settings > General > Default email app.
struct DefaultMailAppRow: View {
    @State private var isDefault = false
    @State private var error: String?

    var body: some View {
        LabeledContent("Default email app") {
            if isDefault {
                Text("Farnsworth").foregroundStyle(.secondary)
            } else {
                Button("Make Farnsworth the Default") {
                    Task {
                        do {
                            try await DefaultMailApp.makeThisAppDefault()
                            error = nil
                        } catch {
                            // Includes the user declining macOS's own confirmation.
                            self.error = "Email links still open in your current email app."
                        }
                        refresh()
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        // The choice can also be made elsewhere (Apple Mail's own setting), so re-read on return.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        if let error {
            Text(error).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func refresh() {
        isDefault = DefaultMailApp.isDefault(handler: DefaultMailApp.currentHandler(), app: Bundle.main.bundleURL)
    }
}
