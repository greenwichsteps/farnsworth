import SwiftUI
import AppKit
import QuickLookUI

/// What a Quick Look request does, decided apart from AppKit so it can be tested.
enum QuickLookDecision: Equatable {
    case show, close

    /// Same attachment already showing: close (Space again, as in Finder). Otherwise show/replace.
    static func next(showingID: String?, requestedID: String) -> QuickLookDecision {
        showingID == requestedID ? .close : .show
    }

    /// A bare Space while the panel is key closes it.
    static func isCloseKey(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        return characters == " " && mods.isEmpty
    }
}

extension QuickLookDecision {
    enum AfterShow: Equatable { case keep, abort }
    /// A panel no window's controller took has nothing to show: close it and clean the stage.
    static func afterShow(controlled: Bool) -> AfterShow { controlled ? .keep : .abort }
    /// The panel must not outlive its controller: close it before the controller is released.
    static func mustClosePanel(currentIsController: Bool) -> Bool { currentIsController }
}

/// Only the latest requested preview may show; a close during a fetch invalidates it.
struct QuickLookGeneration {
    private var value = 0
    var current: Int { value }
    mutating func begin() -> Int { value += 1; return value }
    mutating func invalidate() { value += 1 }
    func isCurrent(_ ticket: Int) -> Bool { ticket == value }
}

/// GRE-576: shows one staged attachment in the system Quick Look panel. Quick Look renders in its own
/// sandboxed process; nothing here opens the file in another app.
///
/// The panel finds `QuickLookPanelController` (in the window's responder chain) through the standard
/// `acceptsPreviewPanelControl` handshake; that controller makes this object the panel's data source
/// and delegate in `begin` and takes it back in `end`, where the staged file is deleted.
@MainActor
final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()

    let stage = QuickLookStage()
    private var generation = QuickLookGeneration()
    private var shownID: String?
    /// True between a controller's begin and end: some window's controller really took the panel.
    private var controlled = false
    private var quitObserver: NSObjectProtocol?
    /// Read by the data-source methods, which AppKit may call off the main actor.
    private let itemBox = ItemBox()

    private final class ItemBox: @unchecked Sendable {
        private let lock = NSLock()
        private var url: URL?
        var value: URL? { get { lock.lock(); defer { lock.unlock() }; return url }
                          set { lock.lock(); url = newValue; lock.unlock() } }
    }

    private override init() {
        super.init()
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [stage] _ in
            stage.cleanup()
        }
    }

    private static var swept = false
    /// Once at app launch (the first mailbox window): a crashed run's staging directories go.
    static func sweepAtLaunch() {
        guard !swept else { return }
        swept = true
        shared.stage.sweepStaleSiblings()
    }

    var isShowing: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible && itemBox.value != nil
    }

    /// Stages the attachment and shows it, or closes the panel if this attachment is already showing.
    /// Returns false when the bytes could not be fetched.
    func toggle(attachment: ReadingAttachment, accountId: String, fetch: any AttachmentFetching,
                window: NSWindow? = nil) async -> Bool {
        let id = attachment.messageID + "/" + attachment.id
        if QuickLookDecision.next(showingID: isShowing ? shownID : nil, requestedID: id) == .close {
            close(); return true
        }
        let url: URL
        switch await stageForPreview(attachment: attachment, accountId: accountId, fetch: fetch) {
        case .failed: return false
        case .stale: if !isShowing { stage.cleanup() }; return true
        case .staged(let u): url = u
        }
        let ticket = generation.current
        shownID = id
        itemBox.value = url
        // The panel goes to the key window's controller: make the chip's window key first, so a
        // preview asked of a background window does not open an empty panel.
        if let window, !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        let panel = QLPreviewPanel.shared()!
        if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
        // Control is handed over by the panel; if no controller took it, never leave an empty panel.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation.isCurrent(ticket), self.shownID == id else { return }
            if QuickLookDecision.afterShow(controlled: self.controlled) == .abort { self.close() }
        }
        return true
    }

    enum StageOutcome: Equatable { case staged(URL), stale, failed }

    /// Fetches and stages one attachment, unless a newer request or a close happened meanwhile (then
    /// nothing is staged, so the file on screen stays). Split out so the out-of-order case is testable.
    func stageForPreview(attachment: ReadingAttachment, accountId: String,
                         fetch: any AttachmentFetching) async -> StageOutcome {
        let ticket = generation.begin()
        let url = await AttachmentPreviewPreparer.prepare(
            attachment: attachment, accountId: accountId, fetch: fetch, stage: stage,
            shouldStage: { [weak self] in self?.generation.isCurrent(ticket) ?? false })
        if let url { return .staged(url) }
        return generation.isCurrent(ticket) ? .failed : .stale
    }

    func close() {
        generation.invalidate()
        if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().orderOut(nil) }
        // orderOut ends panel control through the controller; this covers a panel nobody controlled.
        panelEnded()
    }

    /// Called by the controller's `begin`.
    func panelBegan(_ panel: QLPreviewPanel) {
        controlled = true
        panel.dataSource = self
        panel.delegate = self
    }

    /// Called by the controller's `end`, and by `close`. Deletes the staged file.
    func panelEnded() {
        controlled = false
        itemBox.value = nil
        shownID = nil
        if QLPreviewPanel.sharedPreviewPanelExists() {
            let panel = QLPreviewPanel.shared()!
            if panel.dataSource === self { panel.dataSource = nil; panel.delegate = nil }
        }
        stage.cleanup()
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        itemBox.value == nil ? 0 : 1
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        itemBox.value as NSURL?
    }

    /// Space while the panel is key closes it (Finder-like); the panel stays key until then.
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown,
              QuickLookDecision.isCloseKey(characters: event.characters, modifiers: event.modifierFlags)
        else { return false }
        Task { @MainActor in QuickLookPresenter.shared.close() }
        return true
    }
}

/// The panel's controller, spliced into the mailbox window's responder chain (after the window itself,
/// before the window's old next responder), so any first responder in the window finds it.
///
/// `NSResponder.nextResponder` is unsafe_unretained, so the WINDOW retains the controller (associated
/// object) and it is removed from the chain again before the host goes away: the chain never points at
/// a freed object. Install is idempotent; there is never a second controller in one chain.
final class QuickLookPanelController: NSResponder {
    private static var key: UInt8 = 0

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { QuickLookPresenter.shared.panelBegan(panel) }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { QuickLookPresenter.shared.panelEnded() }
    }

    static func controller(of window: NSWindow) -> QuickLookPanelController? {
        objc_getAssociatedObject(window, &key) as? QuickLookPanelController
    }

    /// Bounded walk of the window's chain (a cycle can never hang it).
    private static func chain(of window: NSWindow) -> [NSResponder] {
        var out: [NSResponder] = []
        var r: NSResponder? = window
        while let x = r, out.count < 64 { out.append(x); r = x.nextResponder }
        return out
    }

    @MainActor static func install(in window: NSWindow) {
        let controller = controller(of: window) ?? QuickLookPanelController()
        objc_setAssociatedObject(window, &key, controller, .OBJC_ASSOCIATION_RETAIN)
        // Anywhere in the chain counts: something spliced after us must not make us splice twice.
        guard !chain(of: window).contains(where: { $0 === controller }) else { return }
        controller.nextResponder = window.nextResponder
        window.nextResponder = controller
    }

    @MainActor static func uninstall(from window: NSWindow) {
        guard let controller = controller(of: window) else { return }
        // The panel must never keep a controller we are about to release.
        if QLPreviewPanel.sharedPreviewPanelExists(),
           QuickLookDecision.mustClosePanel(currentIsController: (QLPreviewPanel.shared().currentController as AnyObject?) === controller) {
            QuickLookPresenter.shared.close()
        }
        // Unsplice at the controller's actual predecessor, wherever it is.
        let nodes = chain(of: window)
        if let i = nodes.firstIndex(where: { $0 === controller }), i > 0 {
            nodes[i - 1].nextResponder = controller.nextResponder
        }
        controller.nextResponder = nil
        objc_setAssociatedObject(window, &key, nil, .OBJC_ASSOCIATION_RETAIN)
    }
}

/// Zero-sized host that installs a `QuickLookPanelController` on the window it lands in, and takes it
/// out again when it leaves that window or is dismantled (the mailbox view is rebuilt on a phase change
/// while the window lives on).
struct QuickLookPanelHost: NSViewRepresentable {
    func makeNSView(context: Context) -> HostView { HostView() }
    func updateNSView(_ view: HostView, context: Context) {}
    static func dismantleNSView(_ view: HostView, coordinator: ()) { view.leave() }

    final class HostView: NSView {
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { leave() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            QuickLookPresenter.sweepAtLaunch()
            QuickLookPanelController.install(in: window)
        }

        func leave() {
            if let window { QuickLookPanelController.uninstall(from: window) }
        }
    }
}
