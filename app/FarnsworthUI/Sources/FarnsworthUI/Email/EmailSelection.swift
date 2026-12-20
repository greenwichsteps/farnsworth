import WebKit
import MailStore

/// The text selected in a message's email view, for quoting only that in a reply (founder,
/// 2026-09-29, parity with other Mac mail apps: select part of a message, press Reply, and only that part is quoted).
///
/// Each message body's web view registers under its (account, message) pair while on screen. The
/// read runs in the SAME isolated `farnsworth-measure` world `EmailWebView` already measures heights
/// in: the email's own scripts stay off (`allowsContentJavaScript = false`), nothing is injected into
/// the page's world, and no web view setting changes. It only reads `window.getSelection()`.
///
/// Only an HTML body can answer. A plain-text body is SwiftUI `Text`, whose selection is not readable,
/// so Reply quotes the whole of it as before.
@MainActor
final class EmailSelection {
    static let shared = EmailSelection()

    private final class Weak { weak var web: WKWebView?; init(_ web: WKWebView) { self.web = web } }
    private var views: [String: Weak] = [:]

    static func key(_ ref: MessageRef) -> String { "\(ref.accountId)\u{1}\(ref.id)" }

    func register(_ web: WKWebView, for ref: MessageRef) { views[Self.key(ref)] = Weak(web) }

    /// Only if `web` is still the one registered: a newer view for the same message must not be
    /// dropped by an older one being torn down.
    func unregister(_ web: WKWebView, for ref: MessageRef) {
        if views[Self.key(ref)]?.web === web { views[Self.key(ref)] = nil }
    }

    /// The selected text in that message's body, or nil when nothing (or only whitespace) is selected
    /// or the message is not on screen.
    func selectedText(in ref: MessageRef) async -> String? {
        guard let web = views[Self.key(ref)]?.web else { return nil }
        let world = WKContentWorld.world(name: EmailWebView.worldName)
        let raw = try? await web.evaluateJavaScript("window.getSelection().toString()", in: nil, contentWorld: world)
        return Self.quotable(raw as? String)
    }

    /// The Content-IDs of the photos that message's body drew (GRE-553, `EmailVisiblePhotos`), or nil
    /// when the message is not on screen or the view could not say. Either way the HTML rules still
    /// apply (`RichTextImport`); this answer only takes photos away.
    func visiblePhotos(in ref: MessageRef) async -> Set<String>? {
        guard let web = views[Self.key(ref)]?.web else { return nil }
        let world = WKContentWorld.world(name: EmailWebView.worldName)
        let mark = InlineImageHTML.mark(accountId: ref.accountId, messageId: ref.id)
        let raw = try? await web.evaluateJavaScript(EmailVisiblePhotos.script(mark: mark), in: nil, contentWorld: world)
        return EmailVisiblePhotos.contentIDs(raw)
    }

    /// What a selection is worth quoting as: trimmed, and nil when empty.
    nonisolated static func quotable(_ selection: String?) -> String? {
        guard let text = selection?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
