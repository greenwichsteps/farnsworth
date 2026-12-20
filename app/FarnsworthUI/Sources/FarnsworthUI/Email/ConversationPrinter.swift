import AppKit
import WebKit

/// Prints the open conversation (GRE-189).
///
/// A print view is still a web view loading sender HTML, so it is configured exactly like the reading
/// pane's: JavaScript off, the non-persistent data store, the policy's content rule list, a nil base
/// URL, and a navigation delegate that allows only the in-memory load. Nothing here may be the one
/// place where a message gets to run.
///
/// `PrintDocument` builds the page and is where every decision about WHAT is printed lives; this is
/// placement, and is untested for the same reason the rest of AppKit's print machinery is: it opens a
/// panel. What it does not do is decide anything.
@MainActor
public enum ConversationPrinter {
    /// Held only while a print job is in flight. A `WKWebView` that nobody retains is deallocated
    /// before `didFinish` arrives, so the page would never reach the printer; the delegate clears this
    /// when the operation returns.
    private static var inFlight: PrintJob?

    public static func print(subject: String, messages: [ReadingMessage], imagePolicy: ImagePolicy) {
        run(subject: subject, messages: messages, imagePolicy: imagePolicy, saveTo: nil)
    }

    /// Export as PDF (GRE-442). The SAME document and the same locked-down view as printing: the only
    /// difference is that the print operation is told to save rather than to open a print panel, which
    /// is what `NSPrintInfo.jobDisposition` is for. Writing a second renderer would be a second place
    /// for a message to be omitted or a script to survive.
    public static func exportPDF(subject: String, messages: [ReadingMessage], imagePolicy: ImagePolicy) {
        guard !messages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = Self.fileName(for: subject)
        panel.canCreateDirectories = true
        // Asked BEFORE the web view is built, so a cancelled save costs no render and leaves nothing
        // in flight to clean up.
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(subject: subject, messages: messages, imagePolicy: imagePolicy, saveTo: url)
    }

    private static func run(subject: String, messages: [ReadingMessage],
                            imagePolicy: ImagePolicy, saveTo: URL?) {
        guard !messages.isEmpty else { return }
        let job = PrintJob(subject: subject, saveTo: saveTo)
        inFlight = job
        job.start(html: PrintDocument.html(subject: subject, messages: messages,
                                           imagePolicy: imagePolicy),
                  imagePolicy: imagePolicy) { inFlight = nil }
    }

    /// A subject is a mail header, not a file name: it can be empty, hundreds of characters, or carry
    /// a "/" that the file system reads as a directory separator.
    static func fileName(for subject: String) -> String {
        let cleaned = subject
            .components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "Conversation" : String(cleaned.prefix(80))
        return base + ".pdf"
    }
}

@MainActor
private final class PrintJob: NSObject, WKNavigationDelegate {
    private let subject: String
    /// Where a PDF export writes, or nil to open the print panel.
    private let saveTo: URL?
    private var web: WKWebView?
    private var whenDone: (() -> Void)?

    init(subject: String, saveTo: URL?) {
        self.subject = subject
        self.saveTo = saveTo
    }

    func start(html: String, imagePolicy: ImagePolicy, whenDone: @escaping () -> Void) {
        self.whenDone = whenDone
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = EmailWebStore.shared

        // Sized to the paper rather than to a window: WebKit lays out to the view's width, and a
        // zero-width view paginates into nothing.
        let paper = NSPrintInfo.shared
        let width = paper.paperSize.width - paper.leftMargin - paper.rightMargin
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 1),
                            configuration: config)
        web.navigationDelegate = self
        // Never in a window, so nothing can force click it; off anyway, as in the reading pane (review
        // 7-display-security #1), so no preview can load what the print policy does not allow.
        web.allowsLinkPreview = false
        self.web = web

        func load() { web.loadHTMLString(html, baseURL: nil) }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: EmailContentRuleList.identifier(for: imagePolicy),
            encodedContentRuleList: EmailContentRuleList.json(for: imagePolicy)
        ) { list, _ in
            MainActor.assumeIsolated {
                // The document carries its own CSP, which blocks independently, so a compile failure
                // is not an exposure and must not stop the user printing (GRE-186).
                if let list { web.configuration.userContentController.add(list) }
                load()
            }
        }
    }

    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
        // A COPY, not `NSPrintInfo.shared`: a PDF export sets `jobDisposition` and a saving URL, and
        // mutating the shared instance would leave the next ordinary print silently saving to that
        // same file instead of opening a panel.
        let info = NSPrintInfo(dictionary: NSPrintInfo.shared.dictionary() as! [NSPrintInfo.AttributeKey: Any])
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        if let saveTo {
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = saveTo
        }
        let operation = web.printOperation(with: info)
        operation.jobTitle = subject.isEmpty ? "Conversation" : subject
        operation.view?.frame = NSRect(origin: .zero, size: info.paperSize)
        if saveTo != nil {
            // No panel: the user already chose the file.
            operation.showsPrintPanel = false
            operation.showsProgressPanel = false
            operation.run()
        } else {
            operation.runModal(for: NSApp.keyWindow ?? NSWindow(),
                               delegate: nil, didRun: nil, contextInfo: nil)
        }
        finish()
    }

    nonisolated func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finish() }
    }
    nonisolated func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                             withError error: Error) {
        MainActor.assumeIsolated { finish() }
    }

    /// Only the initial in-memory load. A printed page has no links to follow, and a sender must not be
    /// able to navigate this view anywhere.
    nonisolated func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                             decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        MainActor.assumeIsolated {
            let url = action.request.url
            if action.navigationType == .other, url == nil || url?.scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    private func finish() {
        web?.navigationDelegate = nil
        web = nil
        whenDone?()
        whenDone = nil
    }
}
