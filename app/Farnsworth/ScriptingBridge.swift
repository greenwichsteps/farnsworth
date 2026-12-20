// GRE-655: where Apple events (AppleScript and the farnsworth command line tool) reach the scripting
// engine. A static instance because an `NSScriptCommand` has no other way in, the same precedent as
// `FocusFilterBridge`; `RootContainer.build()` hands it the services and the seams.

import AppKit
import FarnsworthScripting
import FarnsworthUI
import os

/// Owns the one `ScriptingConsent` (Settings reads `ScriptingBridge.shared.consent`; a second instance
/// would be a second owner of the switches) and builds a `ScriptEngine` per request over the seams the
/// newest mailbox window built. The engine is the only permission check: nothing here looks at the
/// switches.
///
/// **The mailbox window may be closed** (red button). Reads need only the store, and the seams outlive
/// the window here, so they run without one. A command that changes mail or opens something needs the
/// live coordinator: the bridge reopens the mailbox window by its id and waits up to 30 s for it to be
/// ready. No test can reach this (it needs a real `NSApplication`); the rules it applies to
/// mail are the engine's, which are tested.
@MainActor final class ScriptingBridge {
    static let shared = ScriptingBridge()
    nonisolated static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "scripting")

    /// How long a command waits for the mailbox window to be ready, and how often it looks.
    static let readyTimeout: Duration = .seconds(30)
    static let pollInterval: Duration = .milliseconds(250)
    /// While the app is still launching nothing has been built yet; a reopen then could open a second
    /// window beside the launch one, so the bridge waits this long before asking for one.
    static let launchGrace: Duration = .seconds(5)

    /// Set by every `build()` run (a reopened window runs it again with fresh seams).
    var services: AppServices?
    var seams: ScriptEngine.Seams?
    /// SwiftUI's `openWindow(id: "mailbox")`, handed over by `build()`. It opens the mailbox window
    /// whatever else is open (Settings, Keyboard Shortcuts, Send Feedback), which the reopen event does
    /// not: macOS sends a Dock click's reopen only when no window is visible.
    var openMailbox: (() -> Void)?
    let consent = ScriptingConsent(store: KeychainScriptingSwitches(), auth: LocalDeviceOwnerAuth())

    /// One reopen in flight at a time, cleared once a mailbox window is up or a wait ends (`ScriptingReopenGate`).
    private var reopenGate = ScriptingReopenGate(launchGrace: ScriptingBridge.launchGrace,
                                                 inFlightLimit: ScriptingBridge.readyTimeout)
    private let clock = ContinuousClock()

    /// One engine per request. The engine checks the request's switch FIRST and only then asks for the
    /// seams, so a switched-off request is refused at once even while a launching window is still
    /// building them (the wait below).
    func run(_ request: ScriptRequest) async -> Result<ScriptResult, ScriptError> {
        let engine = ScriptEngine(consent: consent,
                                  loadSeams: { [weak self] in await self?.readySeams() },
                                  mailbox: { [weak self] in try await self?.readyCoordinator() })
        return await engine.run(request)
    }

    // MARK: Waiting for the mailbox

    /// The ready coordinator, only while its window is up. SwiftUI keeps a closed window's `@State`, so
    /// the session and its coordinator outlive the window (live check 8, 2026-12-03): a command run
    /// against them changed mail with no window, status line or Undo to show for it.
    var coordinator: MailboxCoordinator? {
        guard mailboxUp, case .ready(let coordinator)? = services?.session?.phase else { return nil }
        return coordinator
    }

    /// A mailbox window on screen or in the Dock (`ScriptingReopenGate.isMailboxWindow`).
    private var mailboxUp: Bool {
        NSApp.windows.contains {
            ScriptingReopenGate.isMailboxWindow(identifier: $0.identifier?.rawValue, mailboxID: MailboxWindow.id,
                                                visible: $0.isVisible, minimized: $0.isMiniaturized)
        }
    }

    /// Opens the mailbox window when none is up and waits for it to be ready, for a clicked banner
    /// (`NotificationClicks`). Gives up after `readyTimeout`.
    func bringUpMailbox() async { _ = await waitFor { $0.coordinator != nil } }

    /// Brings a mailbox window that is up to the front, out of the Dock if it was minimized.
    func raiseMailbox() {
        let window = NSApp.windows.first {
            ScriptingReopenGate.isMailboxWindow(identifier: $0.identifier?.rawValue, mailboxID: MailboxWindow.id,
                                                visible: $0.isVisible, minimized: $0.isMiniaturized)
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    private func readySeams() async -> ScriptEngine.Seams? {
        if let seams { return seams }
        return await waitFor { $0.seams != nil } ? seams : nil
    }

    /// The engine's `mailbox`: the live coordinator, reopening the window when there is none. Throws
    /// `ScriptEngine.noAccount` at once when no account is signed in, since waiting cannot fix that.
    private func readyCoordinator() async throws -> MailboxCoordinator? {
        if let coordinator { return coordinator }
        try await refuseWithoutAccount()
        var signedOut = false
        var failed = false
        let ready = await waitFor { bridge in
            switch bridge.services?.session?.phase {
            case .ready?: return bridge.mailboxUp
            case .signedOut?: signedOut = true; return true
            case .failed?: failed = true; return true
            default: return false
            }
        }
        if signedOut { throw ScriptEngine.noAccount }
        if failed || !ready { return nil }
        return coordinator
    }

    /// No account with an address is "no account": the migrated placeholder row alone does not count.
    /// A store that cannot be read says nothing here; the wait decides.
    private func refuseWithoutAccount() async throws {
        guard let store = services?.store, let accounts = try? await store.accounts() else { return }
        if !accounts.contains(where: { $0.email != nil }) { throw ScriptEngine.noAccount }
    }

    /// Polls `done` every 0.25 s for up to 30 s, asking for the mailbox window whenever none exists.
    private func waitFor(_ done: (ScriptingBridge) -> Bool) async -> Bool {
        let start = clock.now
        let deadline = start + Self.readyTimeout
        while clock.now < deadline {
            if mailboxUp { reopenGate.mailboxSeen() }
            if done(self) {
                reopenGate.waitEnded()
                let waited = (clock.now - start).components.seconds
                Self.log.notice("scripting wait outcome=done seconds=\(waited, privacy: .public)")
                return true
            }
            reopenIfNeeded(since: start)
            try? await Task.sleep(for: Self.pollInterval)
        }
        reopenGate.waitEnded()
        Self.log.notice("scripting wait outcome=timeout")
        return false
    }

    /// Opens the mailbox window when none is up, as `ScriptingReopenGate` decides: only when no mailbox
    /// window is shown or in the Dock (a closed one is kept hidden by SwiftUI, session and all), not
    /// while an earlier reopen is still in flight (several commands arriving together open one window),
    /// and not in the first seconds of a launch, when the launch window is still being built. A window
    /// closed again after it came up is reopened by the next request at once.
    ///
    /// By id through `openMailbox` once any window has been built. Before that (nothing to take
    /// `openWindow` from), the Dock-click path: Launch Services sends the running app a reopen event,
    /// which SwiftUI answers by opening the mailbox window when no window is visible.
    private func reopenIfNeeded(since start: ContinuousClock.Instant) {
        guard reopenGate.shouldReopen(hasMailbox: mailboxUp, built: services != nil,
                                      waitStart: start, now: clock.now) else { return }
        NSApp.activate()
        if let openMailbox {
            Self.log.notice("scripting reopen route=window")
            openMailbox()
            return
        }
        Self.log.notice("scripting reopen route=launch")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if error != nil { Self.log.error("scripting reopen failed") }
        }
    }
}
