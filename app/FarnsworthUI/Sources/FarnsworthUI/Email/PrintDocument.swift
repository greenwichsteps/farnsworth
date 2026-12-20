import Foundation

/// One printable HTML document for a whole conversation (GRE-189).
///
/// Pure, and that is most of the feature: the AppKit half is a web view and a print operation, and
/// everything that can be wrong about a printed conversation — a message missing, a body escaped or
/// not escaped, quoted history dropped, a script surviving — is decided here.
///
/// **It prints the WHOLE conversation, not what is on screen.** The pane folds runs of read messages
/// behind a count circle (GRE-447) and hides quoted history behind a "•••", both of which are ways of
/// making a long thread readable on a screen you can scroll. Paper has neither problem, and a printed
/// copy that silently omitted a message would be worse than useless as a record. So every SHOWN message
/// is included, expanded, with its quoted history.
///
/// "Shown" still means the pane's own visibility rule: a conversation open from the Trash prints the
/// trashed messages and one open elsewhere does not (GRE-484), because those are already the messages
/// this conversation consists of.
public enum PrintDocument {
    /// The document handed to the printer.
    ///
    /// The CSP is the reading pane's for `imagePolicy`, which is ONE policy for the whole document: every
    /// message is concatenated into it. So it must come from `imagePolicy(for:)`. It is carried for the
    /// same reason as in the pane rather than because print needs it: a print view is still a web view
    /// loading sender HTML.
    public static func html(subject: String, messages: [ReadingMessage],
                            imagePolicy: ImagePolicy) -> String {
        let body = messages.map(article).joined()
        return "<!doctype html><html><head><meta charset=\"utf-8\">"
            + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(EmailSanitizer.csp(for: imagePolicy))\">"
            + "<style>\(style)</style></head><body>"
            + "<h1 class=\"subject\">\(escape(subject))</h1>"
            + body
            + "</body></html>"
    }

    /// The policy for printing `messages` together: remote images only if EVERY message allows them.
    /// One document holds them all, so one sender's remote image (or `<style>` reaching into another
    /// message) would otherwise load under another message's permission; a thread with the user's own
    /// reply, always remote-allowed, made that the common case (security review, 2026-12-08). A mixed
    /// conversation prints without remote images, even in the messages that allow them.
    public static func imagePolicy(for messages: [ReadingMessage]) -> ImagePolicy {
        !messages.isEmpty && messages.allSatisfy { $0.imagePolicy == .remoteAllowed } ? .remoteAllowed : .embeddedOnly
    }

    private static func article(_ m: ReadingMessage) -> String {
        var head = "<div class=\"from\">\(escape(SenderIdentity.withoutReordering(m.sender)))"
        if !m.senderAddressDisplay.isEmpty {
            head += " <span class=\"addr\">&lt;\(escape(SenderIdentity.withoutReordering(m.senderAddressDisplay)))&gt;</span>"
        }
        head += "</div><div class=\"date\">\(escape(m.date))</div>"
        head += line("To", m.to) + line("Cc", m.cc)
        return "<article>\(head)<div class=\"body\">\(rendered(m.body))</div></article>"
    }

    private static func line(_ label: String, _ people: [Person]) -> String {
        guard !people.isEmpty else { return "" }
        let names = people.map { $0.name.isEmpty ? $0.address : $0.name }.joined(separator: ", ")
        return "<div class=\"recips\"><span class=\"label\">\(label):</span> \(escape(names))</div>"
    }

    /// The FULL body in both cases, quoted history included (the pane folds the quote in its view;
    /// printing never does, or a reply would print with its context silently removed).
    private static func rendered(_ body: RenderBody) -> String {
        switch body {
        case .html(let full):
            // Stripped, never raw. A print view is a web view, so the same backstop applies, and it is
            // the FRAGMENT form because these are concatenated into one document.
            return EmailSanitizer.stripped(full)
        case .plain(let visible, let quoted):
            // Escaped, because plain text is not markup: a message containing "<b>" must print as
            // "<b>" rather than turn the rest of the page bold.
            return "<pre>\(escape(visible + (quoted ?? "")))</pre>"
        case .loading:
            return "<p class=\"label\">(Still downloading from Gmail.)</p>"
        case .unavailable:
            return "<p class=\"label\">(This message couldn't be downloaded from Gmail.)</p>"
        }
    }

    /// Print styling, not screen styling. A page break is allowed between messages and avoided inside
    /// one, and the accent link colour goes black: coloured links cost ink and read worse in grey.
    private static let style = """
    html{font:12px -apple-system,system-ui,sans-serif;color:#000;background:#fff}
    body{margin:0}
    h1.subject{font-size:17px;margin:0 0 12px;padding-bottom:6px;border-bottom:1px solid #999}
    article{border-bottom:1px solid #ccc;padding:10px 0;break-inside:avoid;page-break-inside:avoid}
    .from{font-weight:600}
    .date,.recips{color:#444;font-size:11px}
    .recips .label{color:#777}
    .body{margin-top:8px;overflow-wrap:break-word}
    .body pre{white-space:pre-wrap;font:12px -apple-system,system-ui,sans-serif;margin:0}
    img{max-width:100%}
    a{color:#000}
    """

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
