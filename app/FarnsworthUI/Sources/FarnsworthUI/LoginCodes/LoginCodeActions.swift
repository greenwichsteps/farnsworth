import AppKit
import WebKit

/// What Copy and Open do (GRE-571). One owner each, so the notification, the row and the bar cannot
/// differ.
public enum LoginCodeActions {
    /// nspasteboard.org's convention: clipboard managers that honour it do not record the item.
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    public static func copy(_ code: String, to board: NSPasteboard = .general) {
        board.clearContents()
        // This Mac only: Universal Clipboard would otherwise carry the code to the user's other devices
        // (privacy review L3, 2026-11-11).
        board.prepareForNewContents(with: .currentHostOnly)
        board.declareTypes([.string, concealedType], owner: nil)
        board.setString(code, forType: .string)
        board.setString("", forType: concealedType)
    }

    /// The URL a user click may open, by the email view's own rule (`EmailWebView.decide`), and web
    /// only: that rule also lets a click compose mail or dial, which a sign-in link never should (M9).
    static func openable(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        if case .openExternally(let target) = EmailWebView.decide(navigationType: .linkActivated, url: url) {
            return target
        }
        return nil
    }
}
