import SwiftUI
import AppKit

/// Tells the coordinator when the message list actually SCROLLS, which is what refills the automatic
/// paging budget (`MailListModel.autoPagesLeft`, review I1). A row appearing cannot say this on its
/// own: rows appear when inserted too, and a filter that leaves the list short makes every new page's
/// rows appear at once, which would page the whole mailbox with nobody scrolling.
///
/// Watches the clip view of the message list's own table (found the way `ListLayoutProbe` finds it)
/// and reports a change of its vertical origin. Any scroll counts: trackpad, scroller, and the table's
/// own scrolling as the keyboard walks the selection, so arrowing down keeps paging too. Content
/// growing below the viewport does not move the origin, so a page landing is not a scroll.
struct ListScrollObserver: NSViewRepresentable {
    let onScroll: @MainActor () -> Void

    func makeNSView(context: Context) -> ListScrollObserverView { ListScrollObserverView() }

    func updateNSView(_ view: ListScrollObserverView, context: Context) {
        view.onScroll = onScroll
        view.attachIfNeeded()
    }

    static func dismantleNSView(_ view: ListScrollObserverView, coordinator: ()) { view.detach() }
}

final class ListScrollObserverView: NSView {
    var onScroll: (@MainActor () -> Void)?
    private weak var clip: NSClipView?
    private var observer: NSObjectProtocol?
    private var lastY: CGFloat?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        // The table may not exist yet on this pass; the next turn, and every `updateNSView`, retry.
        DispatchQueue.main.async { [weak self] in self?.attachIfNeeded() }
    }

    func attachIfNeeded() {
        guard clip == nil, window != nil,
              let found = ListLayoutProbeView.table(for: self)?.enclosingScrollView?.contentView else { return }
        clip = found
        lastY = found.bounds.origin.y
        found.postsBoundsChangedNotifications = true
        // Posted on the main thread; `queue: .main` makes that a guarantee for `assumeIsolated`.
        observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                                          object: found, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.boundsChanged() }
        }
    }

    private func boundsChanged() {
        guard let clip else { return }
        let y = clip.bounds.origin.y
        defer { lastY = y }
        guard let lastY, abs(y - lastY) > 0.5 else { return }
        onScroll?()
    }

    func detach() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        clip = nil
        lastY = nil
    }
}
