import AppKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The compose sheet's content: To/Cc/Bcc/Subject rows, the rich-text body editor + its format
/// toolbar, and a Send button. Recipient/subject rows are editable for every intent, including
/// `.reply`/`.replyAll`: `ComposeModel.prefill` seeds `to`/`cc`/`subject` from
/// `MailComposing.replyContext` (honoring Reply-To), and `send()` enqueues the (possibly
/// user-edited) fields to the durable outbox with the resolved threading headers (GRE-288b,
/// GRE-297) — `.queued`, not `.sent`, is the terminal state that dismisses this sheet.
///
/// `editor` is held in `@State` here and passed to BOTH `RichTextEditor` and
/// `RichTextFormatToolbar` so they share the same live `NSTextView` handle (a fresh default
/// controller per render would desync the toolbar from the editor it is meant to drive).
struct ComposeWindow: View {
    @Environment(\.palette) private var palette
    /// GRE-208: the From menu's account dots. Injected by `RootView` with the mailbox's own owner.
    @Environment(\.accountColors) private var accountColors
    /// Closes the compose WINDOW. Not `\.dismiss`, which does not reach a hand-built `NSWindow`
    /// and fails silently when it does not — see `CloseComposeAction`.
    @Environment(\.closeCompose) private var dismiss
    @Bindable private var model: ComposeModel
    @State private var editor = RichTextEditingController()
    /// This compose window, for Message > Send (`FrontCompose`).
    @State private var windowBox = WindowBox()
    /// Whether a drag is currently over the window, for the drop highlight.
    @State private var isDropTarget = false
    /// Whether Cc and Bcc are on show. Off by default; a row holding anything is shown anyway.
    @State private var revealsCcBcc = false
    @FocusState private var toFieldFocused: Bool
    @FocusState private var ccFieldFocused: Bool
    @FocusState private var bccFieldFocused: Bool
    /// Whether the formatting bar is on show (GRE-547, Mail's Aa). Remembered on this Mac: how the
    /// window looks, not part of any message (A-001).
    @AppStorage("compose.showsFormatBar") private var showsFormatBar = true
    /// The photo library picker (GRE-547 Attach > Photos…), and what was picked in it.
    @State private var showsPhotoLibrary = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    /// Whether this window is in front: coming back to it asks Gmail whether the draft changed there
    /// (GRE-198, live check 2026-11-04).
    @Environment(\.controlActiveState) private var activeState
    /// "Saved" in place of Save Draft for a moment after it (or ⌘S) saved, since the window stays open.
    @State private var showsSaved = false

    /// Whether the quoted original is folded behind "•••" (app/compose-quote-design.md §2).
    @State private var quoteFold: QuoteFold

    init(model: ComposeModel) {
        self.model = model
        _quoteFold = State(initialValue: QuoteFold(folded: model.quoteStartsFolded))
    }

    var body: some View {
        mainBody
            .background(WindowCapture(box: windowBox))
            // A new compose window is made key as it opens, possibly before the observers below exist,
            // so it also registers once it has appeared if it is already in front.
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                if let window = windowBox.window, window.isKeyWindow {
                    FrontCompose.shared.became(window, canSend: model.canSend) { sendFromMenu() }
                }
            }
            // Message > Send acts on whichever compose window is key (founder, 2026-11-10).
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                guard let window = windowBox.window, (note.object as? NSWindow) === window else { return }
                FrontCompose.shared.became(window, canSend: model.canSend) { sendFromMenu() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                guard let window = windowBox.window, (note.object as? NSWindow) === window else { return }
                FrontCompose.shared.left(window)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                guard let window = windowBox.window, (note.object as? NSWindow) === window else { return }
                FrontCompose.shared.left(window)
                // This window's copies of large files (GRE-293). A close still saving the draft keeps
                // its bytes: the mapping outlives the copy's name.
                model.releaseStagedFiles()
            }
            // Message > Send's copy of `canSend` follows the model's (GRE-293 fix round 1), so the
            // menu bar observes one Bool rather than every keystroke.
            .onChange(of: model.canSend) { _, now in
                guard let window = windowBox.window else { return }
                FrontCompose.shared.update(window, canSend: now)
            }
            // ⇧⌘D, Apple Mail's Send, for hands that know it. ⌘Return is on the menu item.
            .background(
                Button("") { sendFromMenu() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            )
    }

    /// Send from the menu bar or ⇧⌘D: the Send button's own rule, `ComposeModel.canSend` (never while
    /// a send is in flight, the draft is moving to another account, or the message is over Gmail's
    /// size limit, GRE-293).
    private func sendFromMenu() {
        guard model.canSend else { return }
        Task { await model.requestSend(archiving: false) }
    }

    private var mainBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            recipientRows
            Divider()
            if case .failed(let message) = model.sendState {
                errorBanner(message)
            }
            // A reopened draft whose Gmail id could not be found (GRE-512 final review, C2), or a save
            // Gmail refused. Shown EVEN under a failed send (review 2026-09-28, C1): it used to be
            // hidden there, so after a failed send a failed Save kept the window open with only the old
            // send failure on screen, and Save seemed to do nothing. Not repeated when it IS that failure.
            if let message = model.draftSaveError, model.sendState != .failed(message) {
                errorBanner(message)
            }
            // Over Gmail's size limit (GRE-293): said while attaching, not first on Send. Not twice
            // when Send was pressed anyway and failed with these same words.
            if let tooLarge = model.attachmentSizeNotice, model.sendState != .failed(tooLarge) {
                errorBanner(tooLarge)
            }
            // The From addresses could not be read, so Send waits (review 3-compose-send #3). Not
            // twice when Send was pressed anyway and failed with these same words.
            if let fromUnknown = model.fromUnavailableNotice, model.sendState != .failed(fromUnknown) {
                errorBanner(fromUnknown)
            }
            // The original of a reply or forward could not be downloaded (review 3-compose-send #1).
            if let missing = model.originalUnavailableNotice {
                errorBanner(missing)
            }
            if model.draftConflict != nil {
                draftConflictBanner
            }
            if let notice = model.draftCleanupNotice {
                noticeLine(notice)
            }
            // A From change that did not happen (GRE-518 item 4): a notice, never the send-failure
            // banner above, because nothing was being sent.
            if let notice = model.moveNotice {
                noticeLine(notice)
            }
            if model.isReadOnlyDraft {
                readOnlyDraftBanner
            }
            if showsFormatBar {
                RichTextFormatToolbar(controller: editor)
                Divider()
            }
            // 80, not 240. The editor is the one part of this window that can yield, and every other
            // part is fixed, so its floor IS the window's floor: at 240 an empty compose demanded
            // 465pt against a declared 440pt minimum, and on a short window the sheet was taller than
            // the space it had. A centred stack loses the same from each end, so the founder lost the
            // header off the top and the signature off the bottom at once (2026-09-23, screenshot).
            // It still expands to fill whatever is there; this only says what it will accept.
            RichTextEditor(text: $model.body, controller: editor, quoteFold: quoteFold)
                .frame(minHeight: 80)
                .disabled(model.isReadOnlyDraft)
                // Files dropped on the text that are not photos attach, as anywhere else (GRE-546).
                .onAppear { editor.onDropFiles = { urls in attach(urls) } }
            // Show or hide the quoted original (founder, 2026-09-30: folded by default, like Gmail).
            if QuoteDisplay.quoteRange(in: model.body) != nil {
                HStack {
                    Button(quoteFold.folded ? "•••" : "Hide Quoted Text") { quoteFold.folded.toggle() }
                        .buttonStyle(.borderless)
                        .help(quoteFold.folded ? "Show the quoted message" : "Hide the quoted message")
                        .accessibilityLabel(QuoteDisplay.foldControlLabel(folded: quoteFold.folded))
                    Spacer()
                }
                .padding(.horizontal, Space.s3)
            }
            // Attachments ABOVE the signature preview (founder, 2026-09-28, second screenshot). The
            // preview is only a preview (the whole signature is sent regardless), so on the smallest
            // window it is the one allowed to lose its last lines; the attachments never are.
            if !model.attachments.isEmpty {
                Divider()
                attachmentChips
            }
            if model.hasSignature && model.includeSignature {
                Divider()
                signatureBlock
            }
        }
        // Top-aligned, so that if the window is EVER shorter than even this can manage, what spills
        // is the bottom of the body and not the header. Send, Save Draft and Cancel all live up there
        // and none of them has another route; the last line of a draft you can scroll to does.
        // 320, down from 440, because 440 was a minimum this window could not itself meet. The
        // alignment belongs on THIS frame and not on one inside it: a `.frame` with the default
        // centre alignment re-centres whatever it is handed, so an inner top alignment is undone by
        // the outer one and the content goes on losing both ends.
        // No `minHeight` here (founder, 2026-09-28, screenshot): a frame's `minHeight` REPLACES its
        // content's minimum, so the window reported 320pt however much the sheet needed and could be
        // dragged short enough to cut the attachments off the bottom. Without it the minimum is the
        // content's own: every fixed part, the body at its 80pt floor, the signature preview at 36,
        // and the attachment strip whole. `ComposeWindowPresenter` makes the window honour it.
        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.surface.color)
        // Dropping files anywhere on the window attaches them (parity with other Mac mail apps, and what every
        // mail client does). On the WINDOW rather than on the attachment row, because a window with
        // no attachments yet has no row to aim at — which is exactly when someone drags a file.
        //
        // Not while a read-only draft is open: those cannot be edited at all (GRE-296), and a drop
        // that silently did nothing would be worse than one that is refused.
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isReadOnlyDraft, model.sendState != .sending else { return false }
            attach(urls)
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(palette.accent.color, lineWidth: 2)
                    .padding(Space.s2)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: model.sendState) { _, newValue in
            if newValue == .queued { dismiss() }
        }
        .onChange(of: model.attachmentPrompt) { _, pending in
            guard pending != nil else { return }
            AttachmentAlert.present(over: NSApp.keyWindow, onSend: {
                guard let pending = model.takeAttachmentPrompt() else { return }
                Task { await model.perform(pending) }
            }, onCancel: { model.cancelAttachmentPrompt() })
        }
        .onChange(of: model.to) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.cc) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.bcc) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.subject) { _, _ in model.scheduleAutosave() }
        .onChange(of: model.body) { _, _ in model.scheduleAutosave() }
        .onChange(of: activeState) { _, state in
            if state == .key { Task { await model.checkGmailForChanges() } }
        }
        // Known to quitting (review 3-compose-send #7), which saves what is open before it lets go.
        .onAppear { OpenComposeWindows.shared.opened(model) }
        .onDisappear {
            OpenComposeWindows.shared.closed(model)
            Task { await model.finalizeOnClose() }
        }
        // Escape, Cancel, ⌘W and the red button now all go to the SAME place: the window's own
        // close, where `ComposeCloseGuard` asks. Escape used to raise a SwiftUI dialog of its own
        // while the red button closed silently, which is two answers to one question.
        //
        // Measured on the real sheet WITH THE NSTEXTVIEW AS FIRST RESPONDER: `.onKeyPress` sees
        // Escape, and returning `.handled` suppresses SwiftUI's default dismissal. With the To
        // field's NSTextField focused the behaviour is UNMEASURED; the field editor may consume it
        // first. No interactiveDismissDisabled, no key monitor, and no hidden button (GRE-440: a
        // backstop puts two claimants on every key).
        .onKeyPress(.escape) {
            // `isSendCommitted` mirrors the guard inside `ComposeModel.discardChanges`, so the two
            // cannot drift. A committed send has nothing left to ask about: the draft belongs to the
            // outbox, and Discard would write the pre-session content over the very message it is
            // about to send.
            if model.isSendCommitted { dismiss(); return .handled }
            dismiss.requestingConfirmation()
            return .handled
        }
        // The prompt itself lives on the window, not here. See `ComposeCloseGuard`.
        //
        // The `...WaitingForMove` variants (fix round 2, item 2): this close path is not gated by a
        // disabled button, so Escape/the red button/⌘W can reach it while an account switch is still
        // moving a draft. `model.saveDraftNow()`/`model.discardChanges()` refuse outright in that
        // state (correct for a live button click, which is disabled for exactly this state anyway),
        // which would otherwise mean Save silently drops the user's edits and Discard silently leaves
        // the switched-to draft behind. These wait for the move to finish, then perform the same save
        // or discard the user actually asked for.
        .background(ComposeCloseGuard(isDirty: model.isDirty && !model.isSendCommitted,
                                      save: { await model.saveDraftWaitingForMove() },
                                      discard: { await model.discardThenFinalize() },
                                      beginDiscard: { model.beginDiscardOnClose() })
                        .frame(width: 0, height: 0))
        // Land where the user would type: the body for a reply, forward or reopened draft, the To
        // field for a new compose, because a recipient comes before a message.
        //
        // `.task` fires before the sheet's content is attached to a window, and makeFirstResponder
        // needs `tv.window != nil`. Rather than guess a fixed delay, poll the real condition:
        // `editor.textView` (the RichTextEditor's NSTextView) is unconditionally in this VStack for
        // every intent, and its window is a reliable proxy for "the whole sheet, To field included,
        // is now attached"; both focus paths below wait on that one signal. Bounded at 40 attempts
        // x 5ms (200ms) so a window that never arrives (should never happen; the sheet always gets
        // one) gives up instead of spinning forever; both `editor.focus()` and setting
        // `toFieldFocused` are no-ops/harmless if the window still isn't there when we give up, so
        // the give-up path costs nothing worse than "focus didn't land".
        .task {
            var attempt = 0
            while editor.textView?.window == nil, attempt < 40 {
                try? await Task.sleep(for: .milliseconds(5))
                attempt += 1
            }
            // Caret at the TOP of the body, never the end: a reply is written above the quoted original
            // (GRE-482). Applies to a reopened draft too, whose body also carries the quote below the
            // user's own text; the cost is that resuming a long draft lands at the start of what you
            // wrote rather than the end, which is the lesser of the two wrong places to be.
            if model.startsBlank { toFieldFocused = true } else { editor.focus(caretAtStart: true) }
        }
        // Its own task, after the window is up: autocomplete is a convenience and compose must never
        // wait for it.
        .task { await model.loadAddressBook() }
    }

    /// The alias picker. A `Menu` rather than a `Picker` because `ComposeModel.selectedIdentity` is
    /// deliberately not settable: choosing an address also swaps the signature (and, across accounts,
    /// the sending account and a saved draft), and that belongs in one method rather than behind a
    /// binding.
    ///
    /// `identityGroups` is ALREADY scoped correctly for the intent (GRE-512 spec 2.4): a reply,
    /// reply-all, forward, forward-as-attachment or reopened draft carries just its own account's
    /// group, so this view never has to ask which intent it is drawing for. A single group with one
    /// address renders no section header, matching the picker's pre-multi-account look; more than one
    /// group gets one, named with the account title, so an alias shared by two accounts is still
    /// distinguishable.
    private var fromPicker: some View {
        Menu {
            ForEach(model.identityGroups, id: \.accountId) { group in
                if model.identityGroups.count > 1 {
                    Section(group.accountTitle) { fromPickerRows(group) }
                } else {
                    fromPickerRows(group)
                }
            }
        } label: {
            Text(model.selectedIdentity.map(Self.identityLabel) ?? "")
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.text.color)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        // `|| model.isMovingAccount` (fix round 1, C2): a second pick while one is still in flight is
        // refused by the model too, but disabling the row here is what stops the picker from even
        // looking like a live choice mid-move.
        .disabled(model.sendState == .sending || model.isReadOnlyDraft || model.isMovingAccount)
    }

    @ViewBuilder
    private func fromPickerRows(_ group: (accountId: String, accountTitle: String, identities: [SendAsIdentity])) -> some View {
        ForEach(group.identities) { identity in
            Button { Task { await model.selectIdentity(identity, accountId: group.accountId) } } label: {
                // GRE-208: with several accounts on offer, each address carries its account's dot;
                // the chosen one shows a checkmark instead. `AccountMenuLabel` asks macOS 27 to draw
                // either (GRE-742).
                AccountMenuLabel(Self.identityLabel(identity),
                                 color: model.identityGroups.count > 1 ? accountColors?.colors[group.accountId] : nil,
                                 systemImage: identity == model.selectedIdentity && group.accountId == model.sendingAccountId
                                     ? "checkmark" : nil)
            }
        }
    }

    /// `Name <address>` when Gmail has a name for the alias, the bare address otherwise. The address
    /// is always shown: on an account with several aliases the name is often the same on all of them,
    /// and the address is the part that decides where the reply goes.
    static func identityLabel(_ identity: SendAsIdentity) -> String {
        guard let name = identity.displayName, !name.isEmpty else { return identity.email }
        return "\(name) <\(identity.email)>"
    }

    private var header: some View {
        // `s2`, not `s3`: the leading group (GRE-547) has to fit beside Send & Archive and Send on a
        // reply at the window's 520 pt minimum, and every label below is `fixedSize`, so a squeeze
        // shows as overflow in `ComposeFooterFitTests` instead of a wrapped "Se / nd".
        HStack(spacing: Space.s2) {
            // No "Compose" heading any more. The window's own title bar says what this is, and a
            // second copy inside the content cost a whole row on a window that had just been
            // measured clipping itself. Another Mac mail app and Apple Mail both leave it to the title bar.
            // Mail's leading group (GRE-547): the formatting bar, emoji, and what can be attached.
            Button { showsFormatBar.toggle() } label: { Image(systemName: "textformat") }
                .buttonStyle(IconButtonStyle(palette: palette))
                .foregroundStyle(showsFormatBar ? palette.accent.color : palette.text.color)
                .help(showsFormatBar ? "Hide the formatting bar" : "Show the formatting bar")
            Button {
                // Into the text: the Character Viewer types into whatever has focus.
                editor.focus()
                NSApp.orderFrontCharacterPalette(nil)
            } label: { Image(systemName: "face.smiling") }
                .buttonStyle(IconButtonStyle(palette: palette))
                .help("Emoji & Symbols")
                // VoiceOver read the symbol's own name, "Smiling Face" (VoiceOver pass, 2026-11-11).
                .accessibilityLabel("Emoji & Symbols")
                .disabled(model.isReadOnlyDraft || model.sendState == .sending)
            attachMenu
            Spacer()
            // `|| model.isMovingAccount` on Save Draft, Cancel, Send-and-Archive and Send (fix round
            // 1, C2): Cancel dismisses the window right after its action, so clicking it while a move
            // is in flight would close the sheet out from under a background write that has not
            // finished yet, not merely no-op.
            // Save Draft (and ⌘S, Apple Mail's) saves and stays open (founder, 2026-11-04: a manual
            // save does not close a document). With nothing new it still asks Gmail whether the draft
            // changed there, and while that question stands it only keeps asking.
            Button {
                Task {
                    guard await model.saveDraftByHand() else { return }
                    showsSaved = true
                    try? await Task.sleep(for: .seconds(1.5))
                    showsSaved = false
                }
            } label: {
                // Both laid out, one shown, so the row does not shift when the word changes.
                ZStack {
                    Text("Save Draft").opacity(showsSaved ? 0 : 1)
                    Text("Saved").opacity(showsSaved ? 1 : 0)
                }
            }
                .buttonStyle(.plain)
                .fixedSize()
                .foregroundStyle(palette.textMuted.color)
                .help("Save the draft to Gmail (⌘S)")
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.sendState == .sending || model.isReadOnlyDraft || model.isMovingAccount)
            Button("Cancel") { dismiss.requestingConfirmation() }
            .buttonStyle(.plain)
            .fixedSize()
            .foregroundStyle(palette.textMuted.color)
            .disabled(model.sendState == .sending || model.isMovingAccount)
            if model.canSendAndArchive {
                // Words, not an icon: `arrow.down.to.line` read as Download (founder, 2026-11-02). The
                // secondary of the two sends, outlined beside Send's fill, and offered only on a reply.
                Button {
                    Task { await model.requestSend(archiving: true) }
                } label: {
                    Text("Send & Archive")
                        .font(DSFont.sans(FontSize.sm, weight: .medium))
                        .foregroundStyle(palette.accent.color)
                        .padding(.horizontal, Space.s3)
                        .padding(.vertical, Space.s2)
                        .overlay(RoundedRectangle(cornerRadius: Radius.sm).stroke(palette.accent.color, lineWidth: 1))
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .help("Send, then archive the conversation (⇧⌘↩)")
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(!model.canSend)
            }
            Button {
                Task { await model.requestSend(archiving: false) }
            } label: {
                Text(model.sendState == .sending ? "Sending…" : "Send")
                    .font(DSFont.sans(FontSize.sm, weight: .medium))
                    .foregroundStyle(palette.onAccent.color)
                    .fixedSize()
                    .padding(.horizontal, Space.s4)
                    .padding(.vertical, Space.s2)
                    .background(RoundedRectangle(cornerRadius: Radius.sm).fill(palette.accent.color))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)   // ⌘⏎ send (Apple Mail and others)
            // `canSend` (GRE-293), the one predicate every Send route reads. Not off on `.failed`:
            // `ComposeModel.send()` resets to `.sending` at the top, so re-clicking Send from
            // `.failed` retries the drafted body rather than stranding the user with a dead button.
            .disabled(!model.canSend)
        }
        .padding(Space.s4)
    }

    @ViewBuilder
    /// To, Subject, and a From line that also carries the signature control. Cc and Bcc are behind a
    /// button on the To row.
    ///
    /// Compacted at the founder's request (2026-09-23, "more compact", after another Mac mail app), and the
    /// height is not cosmetic: five always-present rows were about 60pt of permanent cost on every
    /// compose, on a window that had just been measured clipping its own header on a short screen.
    /// Another Mac mail app shows To, Subject and a From-plus-Signature line, with Cc and Bcc revealed on
    /// demand; Apple Mail does the same. Most messages address one person.
    ///
    /// A row that HAS content is always shown, whatever the toggle says: a reply-all prefills Cc, and
    /// hiding a recipient the user is about to send to would be the worst possible saving.
    private var recipientRows: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            row(label: "To") {
                HStack(spacing: Space.s2) {
                    recipientField($model.to, focus: $toFieldFocused, label: "To")
                    ccBccToggle
                }
            }
            if showsCc { row(label: "Cc") { recipientField($model.cc, focus: $ccFieldFocused, label: "Cc") } }
            if showsBcc { row(label: "Bcc") { recipientField($model.bcc, focus: $bccFieldFocused, label: "Bcc") } }
            row(label: "Subject") { field($model.subject, label: "Subject") }
            if model.canChooseIdentity || model.hasSignature { fromAndSignatureRow }
        }
        .padding(.horizontal, Space.s4)
        .padding(.vertical, Space.s3)
    }

    /// Shown when asked for, and whenever there is something in it to see.
    private var showsCc: Bool { revealsCcBcc || !model.cc.isEmpty }
    private var showsBcc: Bool { revealsCcBcc || !model.bcc.isEmpty }

    private var ccBccToggle: some View {
        Button(revealsCcBcc ? "Cc/Bcc" : "Cc/Bcc") { revealsCcBcc.toggle() }
            .buttonStyle(.plain)
            .font(DSFont.sans(FontSize.xs, weight: .medium))
            .foregroundStyle(revealsCcBcc ? palette.accent.color : palette.textMuted.color)
            .fixedSize()
            .help(revealsCcBcc ? "Hide Cc and Bcc" : "Show Cc and Bcc")
            .disabled(model.sendState == .sending)
    }

    /// One line for both, because they answer the same question: which of my identities is this from,
    /// and does it carry that identity's signature. Keeping them apart cost a whole row.
    private var fromAndSignatureRow: some View {
        row(label: "From") {
            HStack(spacing: Space.s3) {
                if model.canChooseIdentity {
                    fromPicker
                } else {
                    Text(model.selectedIdentity.map(Self.identityLabel) ?? "")
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.text.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if model.hasSignature { signaturePicker }
                Spacer(minLength: 0)
            }
        }
    }

    private func row<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: Space.s3) {
            Text(label)
                .font(DSFont.sans(FontSize.xs, weight: .medium))
                .foregroundStyle(palette.textMuted.color)
                .frame(width: 48, alignment: .leading)
            content()
        }
    }

    /// A recipient field, with the sending account's correspondents offered as the user types
    /// (founder, 2026-09-29), in the app's own list so long addresses show in full (GRE-532).
    private func recipientField(_ text: Binding<String>, focus: FocusState<Bool>.Binding, label: String) -> some View {
        RecipientField(text: text, focus: focus, disabled: model.sendState == .sending, label: label,
                       suggestions: { model.suggestions(for: $0) })
    }

    private func field(_ text: Binding<String>, label: String) -> some View {
        TextField("", text: text)
            .textFieldStyle(.plain)
            .font(DSFont.sans(FontSize.sm))
            .foregroundStyle(palette.text.color)
            .accessibilityLabel(label)   // see `RecipientField.label`
            .disabled(model.sendState == .sending)
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            // Selectable, so an error can be copied out to report or search (founder, 2026-11-03).
            .textSelection(.enabled)
            .font(DSFont.sans(FontSize.xs))
            .foregroundStyle(palette.onAccent.color)
            .padding(.horizontal, Space.s4)
            .padding(.vertical, Space.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.danger.color)
    }

    /// A non-blocking line (C4): a leftover copy in Drafts is worth knowing about, never a failure.
    private func noticeLine(_ message: String) -> some View {
        Text(message)
            // Selectable, so an error can be copied out to report or search (founder, 2026-11-03).
            .textSelection(.enabled)
            .font(DSFont.sans(FontSize.xs))
            .foregroundStyle(palette.textMuted.color)
            .padding(.horizontal, Space.s4).padding(.vertical, Space.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.bg.color)
    }

    /// The draft changed in Gmail while open here (GRE-198). Nothing is written to it until one of the
    /// two is chosen; closing first keeps both (`ComposeModel.draftConflict`).
    private var draftConflictBanner: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            Text(ComposeModel.draftConflictMessage)
                .textSelection(.enabled)
                .foregroundStyle(palette.text.color)
            if let error = model.draftConflictError {
                Text(error)
                    .textSelection(.enabled)
                    .foregroundStyle(palette.danger.color)
            }
            HStack(spacing: Space.s2) {
                Button("Use Gmail's Version") { Task { await model.useGmailVersion() } }
                Button("Keep Mine") { Task { await model.keepMine() } }
            }
            .controlSize(.small)
            .disabled(model.sendState == .sending || model.isMovingAccount || model.isResolvingConflict)
        }
        .font(DSFont.sans(FontSize.xs))
        .padding(.horizontal, Space.s4).padding(.vertical, Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accentTint.color)
    }

    private var readOnlyDraftBanner: some View {
        Text(model.readOnlyDraftNotice ?? "")
            // Selectable, so an error can be copied out to report or search (founder, 2026-11-03).
            .textSelection(.enabled)
            .font(DSFont.sans(FontSize.xs))
            .foregroundStyle(palette.textMuted.color)
            .padding(.horizontal, Space.s4).padding(.vertical, Space.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.bg.color)
    }

    /// Everything that adds to the message, in one place (founder, 2026-11-03: two menus both put
    /// photos in the text). Attach Files… adds files BELOW the message; the two Insert items put a
    /// photo IN the text where the caret is (GRE-546); and, on a reply whose original has files,
    /// Include Original Attachments (GRE-547; Apple Mail's Include Attachments).
    private var attachMenu: some View {
        Menu {
            Button("Attach Files…") { addAttachmentsFromPanel() }
            Divider()
            Button("Insert Photo…") { editor.choosePhotos() }
                .disabled(model.isReadOnlyDraft)
            Button("Insert from Photos Library…") { showsPhotoLibrary = true }
                .disabled(model.isReadOnlyDraft)
            if model.canIncludeOriginalAttachments {
                Divider()
                Button("Include Original Attachments") { Task { await model.includeOriginalAttachments() } }
            }
        } label: {
            Image(systemName: "paperclip")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .help("Attach files or insert photos")
        .disabled(model.sendState == .sending || model.isReadOnlyDraft)
        .photosPicker(isPresented: $showsPhotoLibrary, selection: $pickedPhotos, matching: .images)
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task { await insertLibraryPhotos(items) }
        }
    }

    /// Photos from the library go into the text where the caret is, like an inserted file (GRE-546).
    private func insertLibraryPhotos(_ items: [PhotosPickerItem]) async {
        var photos: [InlinePhoto] = []
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            if let photo = InlinePhoto.inserted(data: data, filename: "Photo.\(ext)") { photos.append(photo) }
        }
        guard let tv = editor.textView, !photos.isEmpty else { return }
        editor.focus()
        tv.insertPhotos(photos, replacing: tv.selectedRange())
    }

    /// Opens a file picker and appends each chosen file as a `ComposeAttachment`
    /// (`ComposeModel.attachFiles`: a large file is copied and mapped, not read, GRE-293). A file that
    /// fails to read is skipped (best-effort), so one bad file does not block the rest.
    private func addAttachmentsFromPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK else { return }
        attach(panel.urls)
    }

    /// Reading a file into a `ComposeAttachment`, shared by the picker and by dropping onto the
    /// window. One place, so the two routes cannot disagree about the MIME type or about what
    /// happens to a file that will not read.
    ///
    /// A file that cannot be read is SKIPPED rather than failing the whole drop: dragging five files
    /// and getting none because one of them is on an unmounted volume is the worse behaviour.
    /// Directories and web URLs are skipped too (`ComposeAttachment.reading(fileAt:stagingIn:)`).
    private func attach(_ urls: [URL]) {
        model.attachFiles(urls)
    }



    /// The Gmail signature this message will carry (GRE-199), shown rather than appended silently.
    ///
    /// It sits BELOW the editor rather than inside it, which is the whole design: the editor
    /// serialises through `RichTextHTML`'s allowlist and a real signature — the founder's is a table
    /// of font tags around a remote logo — does not survive that. Out here it is carried verbatim.
    /// See `ComposeAssembly`.
    ///
    /// The cost, stated plainly because another Mac mail app does not pay it: the signature cannot be edited
    /// for one message, only included or not. Editing it inline would mean an HTML-native composer,
    /// which is a separate and much larger decision.
    @ViewBuilder
    /// Whether this message carries the signature. It sits on the From line, beside the address it
    /// belongs to, because in Gmail a signature belongs to an address; it used to sit next to the
    /// PREVIEW, which put a control about identity at the bottom of the window.
    private var signaturePicker: some View {
        Menu {
            Button { model.includeSignature = true } label: {
                Label("Signature", systemImage: model.includeSignature ? "checkmark" : "")
            }
            Button { model.includeSignature = false } label: {
                Label("None", systemImage: model.includeSignature ? "" : "checkmark")
            }
        } label: {
            Label(model.includeSignature ? "Signature" : "No signature", systemImage: "signature")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Choose whether this message carries your Gmail signature")
        .disabled(model.sendState == .sending || model.isReadOnlyDraft)
    }

    /// The signature as it will actually be sent.
    ///
    /// A preview rather than editable text, which is where this differs from another Mac mail app: they put the
    /// signature into the body and let you type over it. Ours cannot, because `RichTextHTML` speaks a
    /// small whitelist and the founder's signature is a table wrapped around a remote image, none of
    /// which survives a round trip through the editor (see `ComposeAssembly`). Showing it unedited is
    /// the honest option.
    private var signatureBlock: some View {
        HStack(alignment: .top, spacing: Space.s2) {
            if model.includeSignature, let html = model.signatureHTML {
                // `.remoteAllowed`, unlike every other use of this view, and the distinction is the
                // point: this is not sender HTML. It is the user's OWN signature, read from their own
                // Gmail settings over the authenticated API, so the tracking-pixel reasoning behind
                // GRE-188's default does not apply — an attacker who could set it already has the
                // account. Blocking would show the founder a signature with its logo missing, which
                // is exactly the thing this work exists to preserve. Every other guard (JavaScript
                // off, the CSP, the rule list, the nil base URL) is unchanged.
                // NO height cap. A capped web view scrolls internally, and `PaneScrollingWebView`
                // hands its wheel events to `nextResponder` (GRE-447) — which in the conversation is
                // the surrounding scroll view and here is nothing at all. The wheel went nowhere and
                // the only way down was to drag the scrollbar (founder, 2026-09-23). A signature is
                // small by nature, so letting it size to its content removes the scroll rather than
                // fixing it.
                // Starts at a signature's size rather than a message's, and keeps its own wheel:
                // there is no scroll view behind it to hand the gesture to, so forwarding sent it
                // nowhere and the scrollbar was the only way down (founder, 2026-09-23). The cap
                // stops an unusually tall signature from pushing the sheet past the screen, which is
                // what put the header off the top in the first place.
                EmailMessageView(html: html, imagePolicy: .remoteAllowed,
                                 initialHeight: 72, forwardsScrolling: false)
                    // Yields down to 36 on a short window, so the attachment strip below it keeps its
                    // full height (founder, 2026-09-28). Top-aligned and CLIPPED: the web view sizes
                    // itself to its content with a fixed frame, so without the clip a squeezed preview
                    // still drew at full height and spilled over the header and the strip. A preview
                    // that shows its first line is fine; what is sent is the whole signature.
                    .frame(minHeight: 36, maxHeight: 132, alignment: .top)
                    .clipped()
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.s3)
        .padding(.vertical, Space.s2)
    }

    private var attachmentChips: some View {
        ComposeAttachmentStrip(attachments: model.attachments,
                               canRemove: model.sendState != .sending,
                               remove: { model.removeAttachment(id: $0) })
    }
}

/// The attachments under the body, every one of them fully visible (founder, 2026-09-28, screenshot).
///
/// It used to be a horizontal `ScrollView` with its indicators hidden. A scroll view takes whatever
/// height it is offered, so on a short window it was squeezed and the chips were cut through the
/// middle, visible only by dragging the window taller; and with no scroller and a mouse wheel that
/// scrolls vertically, the chips past the right edge could not be reached at all. Now the chips WRAP,
/// and the strip keeps its own height, so the body, which has a floor and scrolls, is what gives way.
/// Past two lines it stops growing and scrolls VERTICALLY, which a mouse wheel does, so a message
/// with many attachments cannot push the strip off the bottom of a short window.
struct ComposeAttachmentStrip: View {
    @Environment(\.palette) private var palette
    let attachments: [ComposeAttachment]
    let canRemove: Bool
    let remove: (UUID) -> Void

    /// Two full lines of chips, ending before a third line begins (12 top padding + 32 + 8 + 32, plus
    /// a little of the gap), so a third line is never shown as a sliver. Past this the strip scrolls.
    static let maxHeight: CGFloat = 90

    var body: some View {
        HeightCap(maxHeight: Self.maxHeight) {
            // The scroller is always drawn when a third line exists, so an attachment below the
            // fold is visibly there rather than silently hidden.
            ScrollView(.vertical) { chips }
                .scrollIndicators(.visible)
                .clipped()
        }
    }

    private var chips: some View {
        FlowLayout(spacing: Space.s2, lineSpacing: Space.s2) {
            ForEach(attachments) { att in
                HStack(spacing: Space.s2) {
                    // The file's own type icon (GRE-516); it was one generic `doc` for every file.
                    FileTypeIcon(filename: att.filename, mimeType: att.mimeType)
                    // One line, shortened in the middle: a long filename keeps its extension, and a
                    // chip never grows wider than the strip.
                    Text(att.filename)
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(palette.text.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(att.data.count), countStyle: .file))
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(palette.textMuted.color)
                        .fixedSize()
                    Button {
                        remove(att.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(palette.textMuted.color)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRemove)
                    .help("Remove \(att.filename)")
                }
                .padding(.horizontal, Space.s3)
                .padding(.vertical, Space.s2)
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(palette.bg.color)
                        .overlay(RoundedRectangle(cornerRadius: Radius.sm).stroke(palette.border.color))
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s4)
        .padding(.vertical, Space.s3)
    }
}

/// Sizes its one subview to the height it wants at the offered width, capped at `maxHeight`, and
/// never to less, whatever height it is offered: the "never squeezed" half of the attachment strip.
struct HeightCap: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let wanted = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? wanted.width, height: min(wanted.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
