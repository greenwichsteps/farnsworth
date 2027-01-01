import SwiftUI
import WebKit
import MailStore

/// SwiftUI entry point: renders one message's HTML at its content height.
struct EmailMessageView: View {
    let html: String
    let imagePolicy: ImagePolicy
    /// What to claim before the web view has measured itself.
    ///
    /// 240 suits a message and is badly wrong for a signature: the compose sheet sized itself to that
    /// guess and grew 257pt taller than it needed, which pushed its own header off the top of the
    /// window (founder, 2026-09-23 — "the padding at the top of the compose page is a bit weird").
    /// Measured with `NSHostingView.fittingSize`: 465pt without the signature block, 722 with it.
    var initialHeight: CGFloat = 240
    /// Whether a vertical wheel gesture belongs to whatever is scrolling BEHIND this view.
    ///
    /// True in a conversation, where the pane scrolls and the message is one item in it. False where
    /// there is nothing behind it to scroll, because then forwarding sends the gesture nowhere and the
    /// view looks broken: the founder had to drag the signature preview's scrollbar by hand.
    var forwardsScrolling = true
    /// The message this body belongs to, so Reply can quote what is selected in it (`EmailSelection`).
    /// Nil where there is no message to reply to (the signature preview).
    var selectionRef: MessageRef? = nil
    /// Whether the quoted history is shown (GRE-275). Nil, with `onHasQuote` nil: this view never folds
    /// (the signature preview).
    var quoteShown: Binding<Bool>? = nil
    /// Told whether the email has a quote to fold, once the web view has read it (`EmailQuoteFold`).
    var onHasQuote: ((Bool) -> Void)? = nil
    @State private var height: CGFloat

    init(html: String, imagePolicy: ImagePolicy, initialHeight: CGFloat = 240,
         forwardsScrolling: Bool = true, selectionRef: MessageRef? = nil,
         quoteShown: Binding<Bool>? = nil, onHasQuote: ((Bool) -> Void)? = nil) {
        self.html = html
        self.imagePolicy = imagePolicy
        self.initialHeight = initialHeight
        self.forwardsScrolling = forwardsScrolling
        self.selectionRef = selectionRef
        self.quoteShown = quoteShown
        self.onHasQuote = onHasQuote
        _height = State(initialValue: initialHeight)
    }

    var body: some View {
        EmailWebView(html: html, imagePolicy: imagePolicy, height: $height,
                     forwardsScrolling: forwardsScrolling, selectionRef: selectionRef,
                     quoteShown: quoteShown, onHasQuote: onHasQuote)
            .frame(height: height)
    }
}

/// A WKWebView locked down as a sandbox for untrusted email HTML: JavaScript off,
/// all remote loads blocked (rule list AND the sanitizer's injected CSP) except images
/// when the message's `imagePolicy` allows them (GRE-188), links opened externally,
/// in-memory load with a nil base URL. An isolated-world script reports content height
/// without running the email's own scripts.
struct EmailWebView: NSViewRepresentable {
    let html: String
    let imagePolicy: ImagePolicy
    @Binding var height: CGFloat
    /// See `EmailMessageView.forwardsScrolling`.
    var forwardsScrolling = true
    /// See `EmailMessageView.selectionRef`. Registration only: no setting below depends on it.
    var selectionRef: MessageRef? = nil
    /// See `EmailMessageView.quoteShown` / `onHasQuote`.
    var quoteShown: Binding<Bool>? = nil
    var onHasQuote: ((Bool) -> Void)? = nil
    /// Whether this view folds quoted history at all.
    var folds: Bool { quoteShown != nil || onHasQuote != nil }

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    // MARK: Security lines (pinned by EmailWebViewSecurityTests, GRE-275 Task 1)

    /// The isolated world every script of ours runs in. The email's own scripts never run (JS off).
    static let worldName = "farnsworth-measure"
    /// The body's height, read through the DOCUMENT's own `body` getter: a sender's `<img name="body">`
    /// is a named property on Document and shadows `document.body` in every world, which measured the
    /// image and clipped the email to its height (open since GRE-275's final review).
    /// Plus the horizontal scroll bar's thickness when the email is wider than the pane and the bar takes
    /// space (classic scroll bars): without it the view is that much short and the email scrolls
    /// vertically inside the pane as well (live 2026-11-06). The viewport's height less its client
    /// height is that thickness, 0 with overlay bars or no overflow. `scrollingElement` is read through
    /// Document's own getter like `body` (a test with `<img name="scrollingElement">` could not make the
    /// plain read fail, so this is consistency, not a proven fix).
    static let bodyHeight = "((p) => Object.getOwnPropertyDescriptor(p, 'body').get.call(document).scrollHeight"
        + " + Math.max(0, window.innerHeight"
        + " - Object.getOwnPropertyDescriptor(p, 'scrollingElement').get.call(document).clientHeight))(Document.prototype)"
    static let heightScript = "window.webkit.messageHandlers.height.postMessage(\(bodyHeight));"
    /// Every user script installed, in order. The quote fold first, so the height posted at document end
    /// is the folded one (GRE-275); then read-only, in every view (nothing in an email takes typing,
    /// `EmailReadOnly`), AFTER the fold because the fold creates spans and the pin must reach them; then
    /// the height; then the sideways position for the pinned bar (`EmailHorizontalScroll`). A view that does
    /// not fold gets read-only, the height and the position.
    static func installedScripts(folds: Bool) -> [String] {
        folds ? [EmailQuoteFold.script, EmailReadOnly.script, heightScript, EmailHorizontalScroll.script]
            : [EmailReadOnly.script, heightScript, EmailHorizontalScroll.script]
    }
    /// An in-memory load: no base URL, so a relative URL in an email resolves to nothing.
    static let baseURL: URL? = nil

    /// The web view's configuration: page JavaScript off, the shared non-persistent store, and our
    /// scripts only in `worldName`, at document end, main frame only.
    static func makeConfiguration(handler: WKScriptMessageHandler, folds: Bool = false) -> WKWebViewConfiguration {
        let config = makeBaseConfiguration()
        install(on: config.userContentController, handler: handler, folds: folds)
        return config
    }

    /// The configuration without our scripts: what `EmailWebPool` makes its views from, before they are
    /// adopted. Everything here is a security line, and this is its one owner.
    static func makeBaseConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        // Cookies, caches and HSTS from an allowed remote image must not outlive this run of the
        // app, or one "Always load" would become a durable tracking handle (GRE-188, ruling T7-1).
        config.websiteDataStore = EmailWebStore.shared
        return config
    }

    /// Our scripts, only in `worldName`, at document end, main frame only, and their message handlers.
    static func install(on controller: WKUserContentController, handler: WKScriptMessageHandler, folds: Bool) {
        let world = WKContentWorld.world(name: worldName)
        for source in installedScripts(folds: folds) {
            controller.addUserScript(
                WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        }
        // WebKit holds a message handler strongly and its content controller outlives the web view, so a
        // handler added directly lived until quit, and the coordinator with it, holding the whole email
        // (memory pass 2026-12-04). The controller holds only this weak go-between.
        let weakHandler = WeakScriptMessageHandler(handler)
        controller.add(weakHandler, contentWorld: world, name: "height")
        controller.add(weakHandler, contentWorld: world, name: EmailHorizontalScroll.messageName)
        if folds {
            controller.add(weakHandler, contentWorld: world, name: EmailQuoteFold.messageName)
        }
    }

    /// The web view for one email: a warmed one from `pool` when there is one, else a new one, with our
    /// scripts and handlers installed either way (open probe, 2026-12-30). A pooled view has loaded only
    /// the empty sanitized document and holds none of our scripts until here (`EmailWebPool`).
    static func makeWebView(handler: WKScriptMessageHandler, folds: Bool,
                            pool: EmailWebPool = .shared) -> PaneScrollingWebView {
        if let web = pool.take(), web.configuration.userContentController.userScripts.isEmpty {
            install(on: web.configuration.userContentController, handler: handler, folds: folds)
            return web
        }
        return PaneScrollingWebView(frame: .zero, configuration: makeConfiguration(handler: handler, folds: folds))
    }

    /// What a navigation in an email may do.
    static func decide(navigationType: WKNavigationType, url: URL?) -> EmailNavigationDecision {
        // Allow only the initial in-memory load; open every real navigation externally.
        if navigationType == .other, url == nil || url?.scheme == "about" { return .allow }
        // Only a user click opens externally; every other navigation is cancelled silently. This
        // closes the auto-redirect vector (e.g. a meta-refresh that slips past the backstop
        // sanitizer must NOT auto-launch the browser).
        if navigationType == .linkActivated, let url, ["http", "https", "mailto", "tel"].contains(url.scheme) {
            return .openExternally(url)
        }
        return .cancel
    }

    func makeNSView(context: Context) -> PaneScrollingWebView {
        context.coordinator.onHasQuote = onHasQuote
        context.coordinator.quoteShown = quoteShown?.wrappedValue ?? false
        let web = Self.makeWebView(handler: context.coordinator, folds: folds)
        // Senders author for light. Pinning the appearance is what stops `prefers-color-scheme: dark`
        // matching, so a dark-aware newsletter keeps the light design every other email has (GRE-447 §9.5).
        web.appearance = NSAppearance(named: .aqua)
        web.navigationDelegate = context.coordinator
        // A resize reflows the email, so its measured height is stale (GRE-265). The web view holds
        // the closure and the closure holds the coordinator WEAKLY; the coordinator holds no web view
        // of its own, so there is no cycle in either direction.
        web.onResize = { [weak coordinator = context.coordinator] in coordinator?.reflowed($0) }
        web.forwardsScrolling = forwardsScrolling
        if let selectionRef {
            EmailSelection.shared.register(web, for: selectionRef)
            context.coordinator.selectionRef = selectionRef
        }
        context.coordinator.load(web, html: html, imagePolicy: imagePolicy)
        return web
    }

    static func dismantleNSView(_ web: PaneScrollingWebView, coordinator: Coordinator) {
        if let ref = coordinator.selectionRef { EmailSelection.shared.unregister(web, for: ref) }
        // The controller outlives the view (see `makeConfiguration`); leave it nothing of this email.
        let controller = web.configuration.userContentController
        controller.removeAllScriptMessageHandlers()
        controller.removeAllUserScripts()
        controller.removeAllContentRuleLists()
        coordinator.loadedHTML = nil
    }

    func updateNSView(_ web: PaneScrollingWebView, context: Context) {
        // A view SwiftUI reuses for another message must answer for that one, not the one it was made for.
        if context.coordinator.selectionRef != selectionRef {
            if let old = context.coordinator.selectionRef { EmailSelection.shared.unregister(web, for: old) }
            if let selectionRef { EmailSelection.shared.register(web, for: selectionRef) }
            context.coordinator.selectionRef = selectionRef
        }
        if context.coordinator.loadedHTML != html || context.coordinator.loadedPolicy != imagePolicy {
            context.coordinator.load(web, html: html, imagePolicy: imagePolicy)
        }
        context.coordinator.onHasQuote = onHasQuote
        // Show or hide the quote in place (GRE-275): no reload, and the height comes back with it. A load
        // in flight is covered too: `didFinish` re-applies the state to the new document.
        if let shown = quoteShown?.wrappedValue, shown != context.coordinator.quoteShown {
            context.coordinator.applyQuote(web, shown: shown)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        @Binding var height: CGFloat
        var loadedHTML: String?
        var loadedPolicy: ImagePolicy?
        /// What this view registered under with `EmailSelection`, to unregister on teardown.
        var selectionRef: MessageRef?
        /// Whether the quote is shown, as last asked for; re-applied after every load (GRE-275).
        var quoteShown = false
        var onHasQuote: ((Bool) -> Void)?
        private var reflow = EmailReflow()
        private var remeasure: Task<Void, Never>?
        init(height: Binding<CGFloat>) { self._height = height }

        // Compile each policy's rule list once, then load. If compilation fails, load still
        // proceeds: the sanitizer's CSP (default-src 'none', img-src per policy) independently
        // blocks every remote load the policy does not allow, so a compile failure is not an
        // exposure. Every load replaces the web view's lists with its policy's one list, so a
        // policy change swaps the list and reloads (GRE-188 §6.2). Planning measured the swap
        // taking effect on the same web view in both directions.
        nonisolated(unsafe) private static var ruleLists: [ImagePolicy: WKContentRuleList] = [:]   // main-thread-only
        func load(_ web: WKWebView, html: String, imagePolicy: ImagePolicy) {
            // A different document: the old one's "has a quote" no longer applies until the new one
            // reports its own (final-review minor 4). Not for an image-policy reload of the same email,
            // or "Load images" would flicker the toggle. Sent next turn: this runs inside a view update.
            if let loadedHTML, loadedHTML != html, let onHasQuote {
                DispatchQueue.main.async { onHasQuote(false) }
            }
            loadedHTML = html
            loadedPolicy = imagePolicy
            let doc = EmailSanitizer.document(fromEmailHTML: html, imagePolicy: imagePolicy)
            func go(_ list: WKContentRuleList?) {
                let controller = web.configuration.userContentController
                controller.removeAllContentRuleLists()
                if let list { controller.add(list) }
                web.loadHTMLString(doc, baseURL: EmailWebView.baseURL)
            }
            if let list = Self.ruleLists[imagePolicy] { go(list); return }
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: EmailContentRuleList.identifier(for: imagePolicy),
                encodedContentRuleList: EmailContentRuleList.json(for: imagePolicy)
            ) { list, _ in
                MainActor.assumeIsolated {   // completion runs on main
                    Self.ruleLists[imagePolicy] = list
                    // A newer load may have replaced this one while its list compiled. Only the newest
                    // request loads, so a late callback cannot bring back an older document or policy.
                    guard self.loadedHTML == html, self.loadedPolicy == imagePolicy else { return }
                    go(list)
                }
            }
        }

        // The measuring user script runs at `.atDocumentEnd`, which Apple documents as running
        // before subresources finish loading. Before GRE-188 no image ever loaded, so that first
        // height was final. Now images arrive afterwards (`data:` always, remote once allowed) and
        // make the content taller than the frame, and `PaneScrollingWebView` forwards vertical
        // scrolling to the pane, so the overflow is unreachable and the bottom of the email would
        // be cut off. So measure again once the load finishes, assigning `height` exactly as the
        // message handler does. Probed on this configuration with content JavaScript off: an image
        // carrying no width or height reported 131 at document end and 549 at `didFinish`, still
        // 549 a second later.
        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor [weak self] in
                await self?.measure(web)
                // A reload folds at document end; the user had opened the quote, so open it again.
                if self?.quoteShown == true { self?.applyQuote(web, shown: true) }
            }
        }

        /// Shows or hides the folded quote and takes the new height (GRE-275).
        func applyQuote(_ web: WKWebView, shown: Bool) {
            quoteShown = shown
            Task { @MainActor [weak self] in
                let world = WKContentWorld.world(name: EmailWebView.worldName)
                guard let n = try? await web.evaluateJavaScript(
                    EmailQuoteFold.setHidden(!shown), in: nil, contentWorld: world) as? NSNumber else { return }
                self?.height = EmailHeight.clamped(n.doubleValue)
                await Self.readPosition(web)   // an opened quote can be the wide part
            }
        }

        /// The one place a height is read out of the page, shared by the load and by a resize, so the
        /// two cannot drift into measuring different things in different worlds.
        private func measure(_ web: WKWebView) async {
            // The same isolated world the user script measures in, so the email's own scripts
            // are never involved. `WKContentWorld.world(name:)` was measured to return the same
            // world object for the same name, so this is that world and not a new one.
            let world = WKContentWorld.world(name: EmailWebView.worldName)
            guard let n = try? await web.evaluateJavaScript(
                EmailWebView.bodyHeight, in: nil, contentWorld: world) as? NSNumber else { return }
            height = EmailHeight.clamped(n.doubleValue)
            await Self.readPosition(web)
        }

        /// Reads the page's sideways position for the pinned bar. Wherever the height is read, because the
        /// same events change the width (images arriving, a resize, the quote shown) without a scroll event.
        static func readPosition(_ web: WKWebView) async {
            guard let pane = web as? PaneScrollingWebView,
                  let value = try? await web.evaluateJavaScript(
                    EmailHorizontalScroll.read, in: nil, contentWorld: .world(name: EmailWebView.worldName)),
                  let position = EmailHorizontalScroll.Position(message: value) else { return }
            pane.pagePosition(position)
        }

        /// The web view changed size. Measure again if its WIDTH moved (GRE-265).
        ///
        /// Deferred rather than immediate, for two reasons that want the same thing. WebKit reflows
        /// asynchronously, so reading `scrollHeight` in the same turn as the frame change reports the
        /// layout the email just stopped having. And a live window drag delivers a frame change per
        /// displayed frame: each one cancels the last, so a drag costs ONE measurement when it
        /// settles instead of one per frame. The email keeps its old height while the drag is in
        /// flight, which is the same bargain the list already makes with its 15s date refresh.
        func reflowed(_ web: PaneScrollingWebView) {
            guard reflow.needsMeasure(atWidth: web.bounds.width) else { return }
            remeasure?.cancel()
            remeasure = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                await self?.measure(web)
            }
        }

        nonisolated func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
            MainActor.assumeIsolated {
                if m.name == "height", let n = m.body as? NSNumber {
                    height = EmailHeight.clamped(n.doubleValue)
                    OpenProbe.shared.bodyLaidOut()   // timing only, off unless asked for (`OpenProbe`)
                }
                if m.name == EmailHorizontalScroll.messageName, let web = m.webView as? PaneScrollingWebView,
                   let position = EmailHorizontalScroll.Position(message: m.body) {
                    web.pagePosition(position)
                }
                if m.name == EmailQuoteFold.messageName {
                    let hasQuote = (m.body as? Bool) ?? false
                    onHasQuote?(hasQuote)
                    // A reload folds at document end. Re-open a quote the user had opened HERE, before
                    // images load: `didFinish` waits for every image, and until then the quote would be
                    // hidden and the pane shrunk (review finding 1). `didFinish` stays as the backstop.
                    if hasQuote, quoteShown, let web = m.webView { applyQuote(web, shown: true) }
                }
            }
        }

        nonisolated func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            MainActor.assumeIsolated {
                switch EmailWebView.decide(navigationType: action.navigationType, url: action.request.url) {
                case .allow: decisionHandler(.allow)
                case .openExternally(let url): NSWorkspace.shared.open(url); decisionHandler(.cancel)
                case .cancel: decisionHandler(.cancel)
                }
            }
        }
    }
}

/// What a navigation inside an email may do (`EmailWebView.decide`).
enum EmailNavigationDecision: Equatable {
    case allow, cancel, openExternally(URL)
}

/// The email web view, differing from `WKWebView` only in where scroll-wheel events go (GRE-447).
///
/// It is sized to its content height, so it never has anything to scroll vertically, yet it consumed
/// every wheel and trackpad event over it and the conversation stopped scrolling under the pointer.
/// A scroll gesture is routed as a whole (R19): `routing` remembers ONE decision per gesture, so a
/// swipe whose early, noisy events briefly cross the 1:1 delta ratio cannot split between here and
/// the pane mid-gesture. Vertical-dominant gestures go up the responder chain to the pane's scroll
/// view; horizontal-dominant ones stay here, because a wide newsletter still overflows sideways in a
/// narrow pane (ruling R16). A plain mouse wheel (no gesture/momentum phase) is still decided per event.
/// Passes script messages on to a handler it holds weakly (see `EmailWebView.makeConfiguration`).
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var handler: WKScriptMessageHandler?
    init(_ handler: WKScriptMessageHandler) { self.handler = handler }
    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        handler?.userContentController(u, didReceive: m)
    }
}

final class PaneScrollingWebView: WKWebView {
    private var routing = EmailScrollRouting()
    /// When false this view keeps every wheel event for itself. See `EmailMessageView`.
    var forwardsScrolling = true

    /// Called whenever the view's size changes, so the email can be measured again at its new width
    /// (GRE-265). `setFrameSize` rather than `layout()`: SwiftUI sets a representable's frame
    /// directly, and an NSView whose frame is assigned is not guaranteed to be asked to lay out,
    /// while this is called for every route a size can change by.
    var onResize: ((PaneScrollingWebView) -> Void)?

    /// No link preview (review 7-display-security #1): a force click or Look Up on a link loads the
    /// sender's page in a preview WebKit makes itself, which never reaches `EmailWebView.decide`, so the
    /// sender saw a visit the reader never chose. Set here so every email view has it.
    override init(frame: NSRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        allowsLinkPreview = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onResize?(self)
        layoutPinnedScroller()
    }

    // MARK: The pinned sideways bar (`EmailHorizontalScroll`)

    /// Where the page is scrolled to sideways, as it last reported.
    private(set) var position = EmailHorizontalScroll.Position()
    /// The bar drawn at the bottom of the pane while a wide email runs past it, on its strip. Made on first need.
    private(set) var pinnedScroller: NSScroller?
    private(set) var pinnedStrip: PinnedScrollerStrip?
    /// When the pinned bar last moved the page. The page's own reports of that move arrive afterwards,
    /// one per frame, and each would snap the knob back to where the page had got to while the user's
    /// drag is already further on; so for a moment after a move the knob keeps the user's place.
    private var movedByBarAt: Date?
    private var observedClip: NSClipView?

    /// The page reported where it is scrolled to (a scroll, a resize, or a fresh measure).
    func pagePosition(_ new: EmailHorizontalScroll.Position) {
        if let movedByBarAt, Date().timeIntervalSince(movedByBarAt) < 0.25 {
            position = EmailHorizontalScroll.Position(left: position.left, width: new.width, client: new.client)
        } else {
            position = new
        }
        layoutPinnedScroller()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let clip = window == nil ? nil : enclosingScrollView?.contentView
        guard clip !== observedClip else { return }
        let center = NotificationCenter.default
        if let observedClip {
            center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: observedClip)
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: observedClip)
        }
        observedClip = clip
        if let clip {
            // The pane scrolling moves which part of this view is visible without touching this view.
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(paneMoved), name: NSView.boundsDidChangeNotification, object: clip)
            center.addObserver(self, selector: #selector(paneMoved), name: NSView.frameDidChangeNotification, object: clip)
        }
        layoutPinnedScroller()
    }

    @objc private func paneMoved(_ note: Notification) { layoutPinnedScroller() }

    /// Shows, places and sets the pinned bar, or hides it. Only in a conversation (`forwardsScrolling`):
    /// the signature preview scrolls itself and its own bar is always reachable.
    func layoutPinnedScroller() {
        let style = NSScroller.preferredScrollerStyle
        let thickness = NSScroller.scrollerWidth(for: .regular, scrollerStyle: style)
        let frame = forwardsScrolling && window != nil
            ? EmailHorizontalScroll.pinnedFrame(bounds: bounds, visible: visibleRect, thickness: thickness,
                                                overflows: position.overflows)
            : nil
        guard let frame else { pinnedStrip?.isHidden = true; return }
        let strip = pinnedStrip ?? makePinnedScroller()
        let bar = strip.scroller
        bar.scrollerStyle = style
        strip.frame = frame
        bar.frame = strip.bounds
        bar.knobProportion = CGFloat(position.knobProportion)
        bar.doubleValue = position.knobValue
        bar.isEnabled = true
        strip.isHidden = false
        // WebKit adds views of its own as the page loads; the bar must stay above them to take clicks.
        if subviews.last !== strip { addSubview(strip, positioned: .above, relativeTo: nil) }
    }

    private func makePinnedScroller() -> PinnedScrollerStrip {
        let strip = PinnedScrollerStrip()
        strip.scroller.target = self
        strip.scroller.action = #selector(pinnedScrolled(_:))
        addSubview(strip)
        pinnedStrip = strip
        pinnedScroller = strip.scroller
        return strip
    }

    /// Whether `point` (in this view) is on the pinned bar.
    func pinnedBarContains(_ point: NSPoint) -> Bool {
        guard let strip = pinnedStrip, !strip.isHidden else { return false }
        return strip.frame.contains(point)
    }

    /// WebKit sets the cursor for the whole view from the page under the pointer, so over the bar it showed
    /// the text cursor of the email beneath (live 2026-11-09). Over the bar the page is not asked.
    override func mouseMoved(with event: NSEvent) {
        if pinnedBarContains(convert(event.locationInWindow, from: nil)) {
            NSCursor.arrow.set()
            return
        }
        super.mouseMoved(with: event)
    }

    @objc private func pinnedScrolled(_ bar: NSScroller) {
        let left: Double
        switch bar.hitPart {
        case .knob, .knobSlot: left = position.left(forKnob: bar.doubleValue)
        case .decrementPage: left = position.left(paging: false)
        case .incrementPage: left = position.left(paging: true)
        default: return
        }
        moveFromPinnedBar(to: left)
    }

    /// Scrolls the page sideways to `left` because the pinned bar was used.
    func moveFromPinnedBar(to left: Double) {
        position.left = left
        movedByBarAt = Date()
        pinnedScroller?.doubleValue = position.knobValue
        evaluateJavaScript(EmailHorizontalScroll.scrollTo(left), in: nil,
                           in: .world(name: EmailWebView.worldName)) { _ in }
    }

    /// The menu bar first, for every ⌘ shortcut, while THIS view has focus (founder, 2026-09-30: select
    /// text in an email, press ⌘R, nothing happens). WKWebView claims EVERY key equivalent while it is
    /// first responder, so Reply, Archive, New Message and the rest were dead once you had clicked or
    /// selected inside an email. Edit > Copy and Select All still reach this view: their menu items send
    /// `copy:` and `selectAll:` to the first responder, which is this view. A shortcut no menu item has
    /// falls through to WebKit; one whose item is DISABLED is consumed without firing, as everywhere on
    /// the Mac (review, 2026-10-02, corrected).
    ///
    /// Only while focused (review, 2026-10-02): AppKit offers a key equivalent to every view in the
    /// window, and an email view also sits in the compose window as the signature preview, so an
    /// unfocused one must leave the keys to the focused view and the window's own buttons.
    /// Key handling only: no security setting of the view is touched.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command),
           NSApplication.shared.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if forwardsScrolling,
           routing.forwardsToPane(phase: event.phase, momentumPhase: event.momentumPhase,
                                   deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY),
           let next = nextResponder {
            next.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// The pinned bar on a solid strip (live 2026-11-09). With overlay scroll bars an NSScroller draws only
/// its knob, and the email showed through it. White because emails are always drawn light (the web view's
/// appearance is pinned to aqua), with a hairline along the top like the edge of a scroll bar's track.
final class PinnedScrollerStrip: NSView {
    // Wider than tall: NSScroller fixes its orientation from the frame it is MADE with, and a zero frame
    // made a vertical one that drew a lone knob in the corner (live 2026-11-09).
    let scroller = NSScroller(frame: NSRect(x: 0, y: 0, width: 100, height: 15))
    static let fill = NSColor.white
    static let edge = NSColor(white: 0, alpha: 0.1)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 15))
        scroller.controlSize = .regular
        scroller.autoresizingMask = [.width, .height]
        scroller.setAccessibilityLabel("Scroll the email sideways")
        addSubview(scroller)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { true }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Self.fill.setFill()
        bounds.fill()
        Self.edge.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}
