import AppKit
import WebKit

/// Email web views made and warmed ahead of the opens that need them (open probe, 2026-12-30).
///
/// The first load into a new web view attaches a WebKit content process, and attaching one registers
/// every installed font: measured on the main thread at about 50 ms a view on a Mac with 130 user fonts
/// (8 runs, 48 to 55 ms), against about 1 ms for the same call on a view that had already loaded once.
/// Every opened email paid it, once per message on screen, inside the layout that puts the
/// conversation up.
///
/// **Each view is used for ONE email and then released, never recycled.** Before it is taken, a view
/// has loaded only what `EmailWebWarmer` loads: the sanitizer's document for an EMPTY body, with no base
/// URL, page JavaScript off and none of our scripts or handlers. `EmailWebView.makeWebView` then gives it
/// exactly what a freshly made view gets. So nothing of one email can reach another's view: no history,
/// scroll, script state or handler.
///
/// Made from `EmailWebView.makeBaseConfiguration`, the one owner of the configuration's security lines.
@MainActor
final class EmailWebPool {
    static let shared = EmailWebPool(size: 2)

    /// How many views wait: enough for the conversation above and below the open one.
    let size: Int
    private(set) var ready: [PaneScrollingWebView] = []
    private var refill: Task<Void, Never>?

    init(size: Int) { self.size = size }

    /// A warmed view, or nil when none is ready (the caller makes one as before). Taking one starts a refill.
    func take() -> PaneScrollingWebView? {
        let web = ready.isEmpty ? nil : ready.removeFirst()
        scheduleFill()
        return web
    }

    /// Makes views until `size` wait, all at once (tests, and nothing on the open's path).
    func fill() {
        while ready.count < size { ready.append(Self.makeWarm()) }
    }

    /// Refills after the open that took a view has had its turn, ONE view per pause: making one costs the
    /// main thread what it saves an open, so it must never land inside one, nor several back to back.
    func scheduleFill() {
        guard size > 0 else { return }
        refill?.cancel()
        refill = Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.refillPause)
                guard !Task.isCancelled, let self, self.ready.count < self.size else { return }
                self.ready.append(Self.makeWarm())
            }
        }
    }

    /// Long enough for an open to finish laying out; a quick run of arrow keys keeps pushing it back.
    static let refillPause: Duration = .milliseconds(400)

    /// One view, loaded with the empty sanitized document so its content process is attached now.
    static func makeWarm() -> PaneScrollingWebView {
        let web = PaneScrollingWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1),
                                       configuration: EmailWebView.makeBaseConfiguration())
        web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: "", imagePolicy: .embeddedOnly),
                           baseURL: EmailWebView.baseURL)
        return web
    }
}
