import AppKit

/// The "nothing is attached" question as an `NSAlert`, built here so its buttons can be checked.
///
/// NSAlert, not SwiftUI's `.alert`, so the default can be set: the question defaults to the safe answer
/// (GRE-575 review I1). Cancel is the blue default and takes Return; Send Anyway takes a click.
enum AttachmentAlert {
    static let cancelTitle = "Cancel"
    static let sendTitle = "Send Anyway"

    static func make() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "You mentioned an attachment, but nothing is attached."
        alert.informativeText = "Send anyway?"
        let cancel = alert.addButton(withTitle: cancelTitle)
        alert.addButton(withTitle: sendTitle)
        // AppKit gives a button titled Cancel the Escape key and then assigns Return to no button, so
        // neither button was blue and Return did nothing (founder, live, 2026-11-10).
        cancel.keyEquivalent = "\r"
        return alert
    }

    /// True when `response` is the Send Anyway button.
    static func isSend(_ response: NSApplication.ModalResponse) -> Bool { response == .alertSecondButtonReturn }

    @MainActor
    static func present(over window: NSWindow?, onSend: @escaping @MainActor () -> Void,
                        onCancel: @escaping @MainActor () -> Void) {
        let alert = make()
        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { isSend($0) ? onSend() : onCancel() }
        if let window {
            alert.beginSheetModal(for: window) { response in Task { @MainActor in finish(response) } }
        } else {
            finish(alert.runModal())
        }
    }
}
