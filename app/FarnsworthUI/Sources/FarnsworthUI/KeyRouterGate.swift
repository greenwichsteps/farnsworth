import AppKit

/// What has the keyboard in the mailbox window, as far as Gmail's single keys care (GRE-404).
enum ResponderKind: Equatable {
    case list
    case email
    case other

    /// Read at the moment of the key, never cached: the safety of single keys rests on this.
    ///
    /// The email view is recognised by type. The message list's table cannot be: the sidebar is the same
    /// AppKit class with no identifier that reaches it (probed 2026-10-14), so a table counts as the list
    /// only while `RootView`'s focused pane is `.list`. A text field is neither type, so nothing here can
    /// make typing count as a key.
    ///
    /// An email view is `.other` while editable content INSIDE it has focus: the sanitizer keeps an
    /// email's `<input>`, `<textarea>` and `contenteditable`, they take typing with JavaScript off, and
    /// the web view stays first responder throughout (final review, 2026-10-14). WebKit answers a
    /// non-nil `inputContext` only while such content has focus; measured on a real loaded view with
    /// the production configuration (`KeyRouterGateTests`): nil for a plain body, a blurred textarea and
    /// a focused `<select>`, non-nil for a focused `<textarea>`, `<input>` and contenteditable.
    @MainActor
    static func classify(_ responder: NSResponder?, pane: MailboxPane?) -> ResponderKind {
        if let web = responder as? PaneScrollingWebView { return web.inputContext == nil ? .email : .other }
        if responder is NSTableView, pane == .list { return .list }
        return .other
    }
}

/// Whether `MailboxKeyRouter` may look at a key at all. Pure, and tested over every input, because a
/// wrong true here is a keystroke that archives mail.
enum KeyRouterGate {
    static func mayConsider(preset: KeyboardPreset, responder: ResponderKind, isModal: Bool,
                            modifiers: NSEvent.ModifierFlags) -> Bool {
        guard preset == .gmail, responder != .other, !isModal else { return false }
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        return mods.isSubset(of: .shift)
    }
}
