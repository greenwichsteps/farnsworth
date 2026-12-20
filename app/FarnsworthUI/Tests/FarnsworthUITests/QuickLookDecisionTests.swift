import XCTest
import AppKit
@testable import FarnsworthUI

final class QuickLookDecisionTests: XCTestCase {
    func testShowsWhenNothingIsShowing() {
        XCTAssertEqual(QuickLookDecision.next(showingID: nil, requestedID: "a"), .show)
    }
    func testClosesWhenTheSameAttachmentIsShowing() {
        XCTAssertEqual(QuickLookDecision.next(showingID: "a", requestedID: "a"), .close)
    }
    func testReplacesWhenAnotherAttachmentIsShowing() {
        XCTAssertEqual(QuickLookDecision.next(showingID: "a", requestedID: "b"), .show)
    }
    func testAnUncontrolledPanelIsAborted() {
        XCTAssertEqual(QuickLookDecision.afterShow(controlled: false), .abort)
        XCTAssertEqual(QuickLookDecision.afterShow(controlled: true), .keep)
    }
    func testPanelMustCloseBeforeItsControllerIsReleased() {
        XCTAssertTrue(QuickLookDecision.mustClosePanel(currentIsController: true))
        XCTAssertFalse(QuickLookDecision.mustClosePanel(currentIsController: false))
    }
    func testSpaceClosesThePanelButNothingElseDoes() {
        XCTAssertTrue(QuickLookDecision.isCloseKey(characters: " ", modifiers: []))
        XCTAssertFalse(QuickLookDecision.isCloseKey(characters: " ", modifiers: .command))
        XCTAssertFalse(QuickLookDecision.isCloseKey(characters: "a", modifiers: []))
        XCTAssertFalse(QuickLookDecision.isCloseKey(characters: nil, modifiers: []))
    }
    func testOnlyTheLatestRequestMayShow() {
        var gen = QuickLookGeneration()
        let first = gen.begin()
        let second = gen.begin()
        XCTAssertFalse(gen.isCurrent(first))
        XCTAssertTrue(gen.isCurrent(second))
        gen.invalidate()   // a close during the fetch
        XCTAssertFalse(gen.isCurrent(second))
    }
    func testStagedNamesLoseControlAndFormatScalars() {
        let name = QuickLookStage.safeName("invoice\u{202E}fdp.exe\u{200B}")
        XCTAssertFalse(name.unicodeScalars.contains { $0.properties.generalCategory == .format
            || $0.properties.generalCategory == .control })
        XCTAssertEqual(name, "invoicefdp.exe")
    }
}

@MainActor
final class QuickLookPanelHostTests: XCTestCase {
    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        return w
    }
    private func chain(_ window: NSWindow) -> [NSResponder] {
        var out: [NSResponder] = []
        var r: NSResponder? = window
        while let x = r { out.append(x); r = x.nextResponder }
        return out
    }
    private func controllers(_ window: NSWindow) -> Int { chain(window).filter { $0 is QuickLookPanelController }.count }

    func testHostSplicesTheControllerIntoTheWindowChainOnce() {
        let window = makeWindow(); defer { window.close() }
        let host = QuickLookPanelHost.HostView()
        window.contentView?.addSubview(host)
        XCTAssertEqual(controllers(window), 1)
        XCTAssertTrue((window.nextResponder as? QuickLookPanelController)?.acceptsPreviewPanelControl(nil) == true)
        QuickLookPanelController.install(in: window)   // idempotent
        host.removeFromSuperview(); window.contentView?.addSubview(host)
        XCTAssertEqual(controllers(window), 1)
    }

    func testDroppingTheHostLeavesNoControllerAndRestoresTheChain() {
        let window = makeWindow(); defer { window.close() }
        let before = chain(window).map { ObjectIdentifier($0) }
        var host: QuickLookPanelHost.HostView? = QuickLookPanelHost.HostView()
        window.contentView?.addSubview(host!)
        XCTAssertEqual(controllers(window), 1)
        host?.removeFromSuperview()
        host = nil   // the phase change: host gone, window lives on
        XCTAssertEqual(controllers(window), 0)
        XCTAssertEqual(chain(window).map { ObjectIdentifier($0) }, before)
        XCTAssertNil(QuickLookPanelController.controller(of: window))
    }

    func testDismantleAlsoUnsplicesAndAFreshHostResplices() {
        let window = makeWindow(); defer { window.close() }
        let host = QuickLookPanelHost.HostView()
        window.contentView?.addSubview(host)
        QuickLookPanelHost.dismantleNSView(host, coordinator: ())
        XCTAssertEqual(controllers(window), 0)
        let second = QuickLookPanelHost.HostView()
        window.contentView?.addSubview(second)
        XCTAssertEqual(controllers(window), 1)
        XCTAssertEqual(chain(window).count, chain(window).count)   // walking the chain does not crash
    }

    private final class Sentinel: NSResponder {}

    func testUnspliceWorksWhenSomethingWasSplicedAfterTheController() {
        let window = makeWindow(); defer { window.close() }
        let sentinel = Sentinel()
        window.nextResponder = sentinel   // a non-nil tail to restore
        defer { window.nextResponder = nil }
        QuickLookPanelController.install(in: window)
        let controller = window.nextResponder!
        let x = Sentinel()
        x.nextResponder = controller.nextResponder
        controller.nextResponder = x      // X spliced after the controller: window -> ctl -> X -> sentinel
        QuickLookPanelController.install(in: window)   // re-install: no cycle, no second controller
        XCTAssertEqual(chain(window).count, 4)
        QuickLookPanelController.uninstall(from: window)
        XCTAssertTrue(chain(window).elementsEqual([window, x, sentinel], by: { $0 === $1 }))
        XCTAssertEqual(controllers(window), 0)
        QuickLookPanelController.install(in: window)   // and it can be installed again
        XCTAssertEqual(controllers(window), 1)
        QuickLookPanelController.uninstall(from: window)
        XCTAssertTrue(chain(window).elementsEqual([window, x, sentinel], by: { $0 === $1 }))
    }
}

@MainActor
final class QuickLookPresenterOrderTests: XCTestCase {
    private actor Gate {
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if open { return }; await withCheckedContinuation { waiters.append($0) } }
        func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
    }
    private struct Fetcher: AttachmentFetching {
        let data: Data
        let gate: Gate?
        func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? {
            await gate?.wait(); return data
        }
    }

    func testAnOlderRequestFinishingLastIsStaleAndLeavesTheShownFile() async throws {
        let presenter = QuickLookPresenter.shared
        defer { presenter.stage.cleanup() }
        let a = ReadingAttachment(id: "a", messageID: "m", filename: "a.txt", mimeType: "text/plain", size: 1)
        let b = ReadingAttachment(id: "b", messageID: "m", filename: "b.txt", mimeType: "text/plain", size: 1)
        let gate = Gate()
        let first = Task { await presenter.stageForPreview(attachment: a, accountId: "x",
                                                            fetch: Fetcher(data: Data([1]), gate: gate)) }
        await Task.yield()
        let second = await presenter.stageForPreview(attachment: b, accountId: "x",
                                                     fetch: Fetcher(data: Data([2]), gate: nil))
        guard case .staged(let url) = second else { return XCTFail("latest request must stage") }
        await gate.release()
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome, .stale)
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
        XCTAssertEqual(url.lastPathComponent, "b.txt")
    }
}
