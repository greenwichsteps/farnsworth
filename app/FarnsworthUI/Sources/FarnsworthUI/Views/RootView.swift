import SwiftUI
import MailStore

public struct RootView: View {
    @Environment(\.colorScheme) private var scheme
    /// `mailto:` links waiting to open (founder, 2026-09-29). Nil where nothing delivers any: tests,
    /// previews, and a host without the app delegate.
    @Environment(MailtoInbox.self) private var mailtoInbox: MailtoInbox?
    @Environment(\.composing) private var composing
    @Environment(\.selfAddress) private var selfAddress
    @Environment(\.outbox) private var outbox
    @Environment(\.bodyFetch) private var bodyFetch
    @Environment(\.attachmentFetch) private var attachmentFetch
    /// The window's undo manager, which is what makes ⌘Z work WITHOUT this app declaring the key
    /// (GRE-414). Edit > Undo already exists and routes through the responder chain, so a compose
    /// sheet's text view keeps its own undo while a triage action is pending here. Declaring ⌘Z in
    /// `MailboxCommands` instead would have fired over the sheet and taken typing undo with it, which
    /// is GRE-440 lesson 2 pointed at the one key a text editor cannot do without.
    @Environment(\.undoManager) private var undoManager
    /// Which pane owns the arrow keys. Held HERE because it spans two sibling columns; see
    /// `MailboxPane` for why it is one value and not a `Bool` in each of them.
    @FocusState private var focusedPane: MailboxPane?
    /// Settings > General > Organize by conversation (GRE-448). Pushed into the coordinator when the
    /// window appears and whenever it changes; nothing else here reads it.
    @AppStorage(ListMode.storageKey) private var organizeByConversation = ListMode.organizeByConversationDefault
    /// Settings > General > Load remote images (GRE-188 §7.4), pushed into the reading pane the same way.
    @AppStorage(RemoteImageSetting.storageKey) private var loadRemoteImages = RemoteImageSetting.defaultValue
    @AppStorage(MarkReadSetting.storageKey) private var markRead = MarkReadSetting.defaultValue
    @AppStorage(KeyboardPreset.storageKey) private var keyboardPreset = KeyboardPreset.defaultValue
    /// Settings > Undo Send, pushed into the coordinator for the unsubscribe email (GRE-574).
    @AppStorage(UndoSendDelay.storageKey) private var undoSendDelay = UndoSendDelay.defaultSeconds
    @Environment(\.palette) private var palette
    @Environment(\.sendAs) private var sendAs
    @Environment(\.rawSource) private var rawSourceFetcher
    /// The app's one address book of photos (GRE-381): refreshed by `ContactsLoop` below, and handed
    /// on to each compose window, which inherits nothing.
    @Environment(\.contactPhotos) private var contactPhotos
    /// One per window, holding the compose windows this mailbox opened.
    @State private var composeWindows = ComposeWindowPresenter()
    private let coordinator: MailboxCoordinator
    public init(coordinator: MailboxCoordinator) { self.coordinator = coordinator }

    /// GRE-428. Driven by `SidebarCollapsePolicy` as the window resizes, and by the ⌃⌘S toggle.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The last suggestion the policy actually made, so a threshold is applied ONCE on crossing it
    /// rather than on every layout pass. That is what lets a manual toggle inside the dead band stick.
    @State private var lastSuggestion: NavigationSplitViewVisibility?
    /// The sidebar column's trailing edge, so the toolbar band can stop there and leave the sidebar
    /// running to the top of the window. On macOS 27 the system draws the titlebar strip above the
    /// sidebar in the sidebar's own material, so stopping short of it is what makes the two read as
    /// one surface. It has to be measured rather than assumed: the column is user-resizable, and a
    /// hardcoded guess left the message list's ground showing in the strip (GRE-470).
    @State private var sidebarTrailing: CGFloat = 0

    public var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(coordinator: coordinator, focusedPane: $focusedPane)
                // No sidebar button anywhere in the window (founder call, another Mac mail app's treatment): the
                // sidebar manages itself by width, and the manual override lives only in the View menu
                // (`SidebarCommands`, wired in the app target). NavigationSplitView installs its own
                // toggle by default, and this removal must sit on the SIDEBAR CONTENT — on the split
                // view itself it compiles and silently does nothing (verified: the button stayed).
                .toolbar(removing: .sidebarToggle)
                // `navigationSplitViewColumnWidth`, not `.frame(minWidth:)`: it is what lets the split
                // view COLLAPSE the sidebar when the window is narrower than the three minimums
                // together, which is how Apple Mail and another Mac mail app get slim. A bare frame minimum only
                // pins a floor (200+300+400 = a 900pt window that would not narrow — founder, 2026-09-09).
                .navigationSplitViewColumnWidth(min: MailboxColumns.sidebarMin,
                                                ideal: MailboxColumns.sidebarIdeal,
                                                max: MailboxColumns.sidebarMax)
                .background {
                    GeometryReader { geo in
                        Color.clear.onChange(of: geo.frame(in: .named("fwSplit")).maxX,
                                             initial: true) { _, x in sidebarTrailing = x }
                    }
                }
        } content: {
            Group {
                // `&& !isSearching`: selecting the Outbox exits search mode, but that only covers the
                // instant of selection. Typing one more character afterwards put search mode straight
                // back on, rebuilding results behind a pane that cannot show them — and Enter paid for
                // a Gmail round trip and an ingest to render into it. Deciding here, on both, means the
                // search results are shown whenever they exist.
                if coordinator.selection == .outbox && !coordinator.isSearching {
                    OutboxListView(coordinator: coordinator)
                } else {
                    MailListView(coordinator: coordinator, focusedPane: $focusedPane)
                }
            }
            .navigationSplitViewColumnWidth(min: MailboxColumns.listMin,
                                            ideal: MailboxColumns.listIdeal,
                                            max: MailboxColumns.listMax)
            // The status bar's fallback home. It belongs at the bottom of the sidebar and lives there
            // whenever the sidebar is on screen — but the sidebar auto-collapses below 760pt and ⌃⌘S
            // hides it, and the window floor is 540, so that is an ordinary window size and not an
            // edge case. It cost nothing while the bar only confirmed things; Undo Send put a real
            // control on it, and a window size that silently removes the only way to take a message
            // back is not one we can ship (review NN1). Both placements can draw for the length of the
            // 0.28s collapse animation, which is what `.clipped()` bounds.
            .overlay {
                if columnVisibility != .all {
                    MailboxStatusBar(coordinator: coordinator, leadingInset: MailboxColumns.listContentLeading)
                }
            }
            .toolbarBand(palette)
        } detail: {
            // The action strip that used to sit here became the window toolbar (GRE-432), and the
            // hidden buttons that carried its accelerators became the menu bar (GRE-440), so this
            // column is now just the reading pane.
            ReadingPaneView(model: coordinator.reading, coordinator: coordinator)
            // 320. It was 400 only because the seven-control action strip lived INSIDE this column and
            // would not compress — at 300 the leading Archive button was sheared off by the pane edge.
            // GRE-432 moved that strip into the window toolbar, where macOS owns overflow, so the pane
            // now only has to hold a readable message. That is what took the three-column floor from
            // 770 to 690 and the window's own floor from 621 to 540.
            //
            // NOT yet verified that a rendered message is comfortable at 320 — see the live-verify note
            // on GRE-428 about the detail pane clipping rather than the window collapsing.
            .frame(minWidth: MailboxColumns.detailMin)
            // Clipped to its own bounds. Unlike the list column, the DETAIL column's content extends
            // into the titlebar strip — which is why the band never showed here however it was drawn:
            // the pane was painting over it, and moving the colour off the ScrollView did not help
            // because the whole column extends, not just the scroll view. Clipping hands the strip
            // back to the band.
            .clipped()
            .toolbarBand(palette)
        }
        .background {
            GeometryReader { geo in
                Color.clear.onChange(of: geo.size.width, initial: true) { _, width in
                    // `initial: true` hands over whatever the FIRST geometry pass reports, which can be
                    // zero or a transient during window restore or a fullscreen change. Every such
                    // value is below the collapse threshold, so it would collapse the sidebar and latch
                    // — and the real width then re-expands it through the animation, as a visible flap
                    // at launch (review M10).
                    guard width > 1 else { return }
                    guard let suggestion = SidebarCollapsePolicy.visibility(forWidth: width) else { return }
                    guard suggestion != lastSuggestion else { return }   // apply on the CROSSING only
                    lastSuggestion = suggestion
                    // Slide, don't snap. The width change arrives continuously during a drag but the
                    // crossing fires once, so this animates a single transition rather than fighting
                    // the drag frame by frame.
                    withAnimation(.easeInOut(duration: 0.28)) { columnVisibility = suggestion }
                }
            }
        }
        .coordinateSpace(.named("fwSplit"))
        // A collapsed sidebar stops reporting geometry, so the tracked edge would keep its last
        // expanded value and leave a gap. Gate on the visibility the collapse policy sets.
        //
        // GRE-470 measured a full-width band on macOS 27 and reverted to this inset. The measurement
        // is on `SplitToolbarBand` in `WindowChrome.swift`.
        .modifier(SplitToolbarBand(palette: palette,
                                   leadingInset: MailboxColumns.bandInset(
                                       sidebarTrailing: sidebarTrailing,
                                       sidebarVisible: columnVisibility == .all)))
        // The window needs a NAME even though the unified toolbar must not draw one: it is how the
        // Window menu and a minimised Dock tile identify it, and `.navigationTitle("")` left both
        // blank (GRE-432 review). `WindowChrome` sets `titleVisibility = .hidden`, which keeps the
        // name and drops the titlebar text — the toolbar already names the mailbox in its title slot.
        .navigationTitle("Farnsworth")
        .hidingWindowTitle()
        // Hands the coordinator to the menu bar. `Commands` live on the `App`, outside this view tree,
        // so a focused value is the only channel.
        //
        // `focusedSceneValue`, NOT `focusedValue`. The plain one is scoped to the view that currently
        // holds KEYBOARD focus, so it was nil whenever focus sat in the list, the search field or the
        // web view — which is always. The Go menu, whose whole body is inside `if let mailbox`,
        // rendered EMPTY (founder, 2026-09-11), and every Message item was permanently disabled. The
        // scene variant is scoped to the WINDOW, which is what "the active mailbox" actually means,
        // and it still goes nil when no mailbox window is frontmost — so the disabling behaviour the
        // menu relies on during onboarding, syncing and the failure card is unchanged.
        .focusedSceneValue(\.mailbox, coordinator)
        // A hairline under the toolbar, drawn by AppKit across the non-sidebar region only — see
        // `WindowChrome` for why `toolbarBackground` cannot do this.
        .background(WindowChrome().frame(width: 0, height: 0))
        // Gmail's single keys (GRE-404): one monitor for this window, consulted at every key.
        .background(MailboxKeyRouterHost(coordinator: coordinator).frame(width: 0, height: 0))
        // GRE-576: Quick Look's panel controller, in this window's responder chain.
        .background(QuickLookPanelHost().frame(width: 0, height: 0))

        .toolbar {
            MailboxToolbar(coordinator: coordinator, palette: palette,
                           title: MailboxTitle.of(selection: coordinator.selection,
                                                  rowCount: coordinator.list.rows.count,
                                                  isSearching: coordinator.isSearching,
                                                  truncatedAt: coordinator.searchTruncatedAt,
                                                  mode: coordinator.listMode,
                                                  activity: coordinator.searchActivity,
                                                  query: coordinator.searchQuery,
                                                  filter: coordinator.list.filter,
                                                  moreBeyond: coordinator.list.mayHaveMore
                                                      || coordinator.list.isLoadingMore,
                                                  searchPlace: coordinator.searchPlace,
                                                  gmailFailed: coordinator.searchGmailFailed))
        }
        // Window-toolbar search (GRE-389), Apple Mail placement. Typing filters via the LOCAL index
        // only; Enter runs the full hybrid query, which may reach Gmail and ingest hits that were
        // never synced. Clearing the field returns to the selected mailbox.
        // Bound to the COORDINATOR, not to local state (GRE-436). The coordinator is what ends a
        // search, and a view holding the text had no way to hear that: picking a mailbox reloaded the
        // list and left the field reading "invoice" over the Inbox, with `.onChange` unable to correct
        // it because the text had not changed.
        .searchable(text: Binding(get: { coordinator.searchQuery },
                                  set: { coordinator.updateSearchQuery($0) }),
                    placement: .toolbar, prompt: "Search all mail")
        // SwiftUI's own suggestion list under the field (GRE-202). A bespoke token field the way
        // another Mac mail app draws it would mean rebuilding the toolbar's search control, and `.searchable`
        // already supports this.
        .searchSuggestions {
            ForEach(coordinator.searchSuggestions) { suggestion in
                // `.searchCompletion` replaces the WHOLE field, which is why a suggestion carries
                // the whole query: completing `from:le` has to keep what was typed before it.
                HStack {
                    Text(suggestion.title)
                    if let detail = suggestion.detail {
                        Spacer()
                        Text(detail).foregroundStyle(.secondary)
                    }
                }
                .searchCompletion(suggestion.query)
            }
        }
        // `searchFocused` is macOS 15+ and the deployment target is 14.0, so ⌘F moves focus where the
        // API exists and is a no-op below it. The menu item stays enabled either way rather than
        // appearing broken on an older system — on 14 the field is still reachable by click.
        .modifier(SearchFocusOnRequest(requests: coordinator.searchFocusRequests))
        // A mailbox reached from the Go menu or Go to Folder puts the arrows on its mail. Observed
        // here because `focusedPane` is owned by this view and a `Commands` body cannot reach a
        // `@FocusState` (the same reason `searchFocusRequests` exists).
        .onChange(of: coordinator.listFocusRequests) { _, _ in focusedPane = .list }
        // Go to Folder… (⇧⌘O). The coordinator holds the flag because the menu bar raises it from
        // outside this view tree; the binding only ever WRITES false, since opening is the menu's job.
        .sheet(isPresented: Binding(get: { coordinator.isPickingFolder },
                                    set: { if !$0 { coordinator.dismissFolderPicker() } })) {
            GoToFolderView(coordinator: coordinator)
        }
        // GRE-384: the Account Added sheet. Coordinator state, so it is in `isModalPresented`. The
        // binding never writes: Continue is the only way out, and it clears the coordinator's state.
        // `item:`, keyed on the account (final review M3): moving from one account's sheet to the
        // next is a change of identity, which SwiftUI re-presents; `isPresented:` saw it as
        // false-then-true on one modifier and could drop the second sheet.
        .modifier(AccountSetupPresenter(coordinator: coordinator))
        // The label sheets: Rename, Delete confirmation, New Label (GRE-513). Hosted HERE, on the
        // always-mounted root of the mailbox window, rather than on `SidebarView`: the sidebar
        // auto-collapses below 760pt and ⌃⌘S can hide it outright, and a modifier attached to a view
        // that can leave the hierarchy loses its sheet along with it. See `LabelSheets` below.
        .modifier(LabelSheets(coordinator: coordinator))
        // GRE-635: "Show it anyway?" for an account a Focus paused. Here, on the always-mounted root, for
        // the reason `LabelSheets` is: the scope popup lives in the sidebar, which can be collapsed, and
        // a banner click or Spotlight can raise the question with no sidebar at all.
        .modifier(PausedAccountAlert(coordinator: coordinator))
        // Registered when the coordinator records one, rather than pushed by each action, so there is
        // one place that knows how to reverse anything and one place that knows how to offer it.
        .onChange(of: coordinator.pendingUndo) { _, pending in
            guard let undoManager else { return }
            TriageUndoRegistration.apply(pending, to: undoManager, target: coordinator)
        }
        .onSubmit(of: .search) {
            Task { await coordinator.submitSearch(coordinator.searchQuery) }
        }
        .environment(\.palette, scheme == .dark ? .dark : .light)
        .task {
            coordinator.reading.remoteImageSetting = loadRemoteImages
            coordinator.undoSendSeconds = undoSendDelay
            coordinator.sendAs = sendAs
            // The stored mode; a no-op for the default (conversations), which `start()` loaded in.
            // `start()` itself is NOT called here: `SessionModel.enterData` already ran it before this
            // view existed, and a second run reset the selection, wiping a click made in the first
            // second or two (overnight perf P5). It is once-only now anyway.
            await coordinator.setListMode(ListMode(organizeByConversation: organizeByConversation))
        }
        .onChange(of: organizeByConversation) { _, organize in
            Task { await coordinator.setListMode(ListMode(organizeByConversation: organize)) }
        }
        // Applies to the next message rendered; the pane already open keeps its policy (GRE-188 §7.4).
        .onChange(of: loadRemoteImages) { _, setting in coordinator.reading.remoteImageSetting = setting }
        .onChange(of: undoSendDelay) { _, seconds in coordinator.undoSendSeconds = seconds }
        // Applies from the next message opened (founder, 2026-09-29).
        .modifier(MarkReadPusher(setting: markRead, coordinator: coordinator))
        // Settings > Viewing (founder, 2026-12-01): what opens after an archive, and which end of a
        // conversation is on top.
        .modifier(ViewingPusher(coordinator: coordinator))
        // GRE-404: the preset and which pane has the keyboard, for `MailboxKeyRouter`.
        .modifier(KeyboardStatePusher(preset: keyboardPreset, pane: focusedPane, coordinator: coordinator))
        // Foreground-aware background sync while the mailbox is on screen (GRE-284): a
        // `SyncScheduler` drives `syncNow()` immediately on becoming active, on a 15s cadence
        // while active, a 60s cadence while inactive, and paused (no polling) while the display
        // or system sleeps.
        .task {
            // A view `.task` is cancelled by SwiftUI on teardown (including window close), which
            // guarantees the scheduler is stopped — the reliable lifecycle the old 60s `.task` had.
            // A fresh `.task` per appearance is inherently idempotent.
            let source = LiveAppActivitySource()
            // Labels are listed when the scheduler says this is a catch-up (becoming active), not on
            // the 15s poll (GRE-485).
            let scheduler = SyncScheduler(source: source,
                                          sync: { await coordinator.syncNow(reconcilingLabels: $0) },
                                          asleepChanged: { coordinator.syncAsleep($0) })
            // GRE-284 step 3: the notification extension stays quiet exactly while this runs.
            coordinator.syncStarted()
            scheduler.start()   // after `syncStarted`, so starting asleep clears the beat it wrote
            await withTaskCancellationHandler {
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }   // suspend until cancelled
            } onCancel: {
                Task { @MainActor in scheduler.stop(); source.stop(); coordinator.syncStopped() }
            }
        }
        // The background download of older mail (progressive sync, 2026-09-25). Cancelled with the
        // view, which is what stops it on window close; see `BackfillLoop`.
        .task { await coordinator.runBackfill() }
        // Google contacts at launch and every six hours, and the photos with them (GRE-381). Cancelled
        // with the view for the same reason as the backfill; see `ContactsLoop`.
        .task { await coordinator.runContacts(photos: contactPhotos) }
        // Start WebKit's content process now, so the first email opened is as quick as the rest
        // (measured: 150-470 ms cold, ~60 ms warmed). Idempotent; see `EmailWebWarmer`.
        .task {
            EmailWebWarmer.shared.warm()
            EmailWebPool.shared.scheduleFill()   // warmed email views for the first opens (`EmailWebPool`)
            OpenProbeWalk.startIfAsked()   // off unless the probe and its walk are asked for
        }
        // The big mailboxes warmed again every hour (founder, 2026-12-05); see `runRewarm`. Cancelled with
        // the view, like the loops above.
        .task { await coordinator.runRewarm() }
        // Each compose gets its OWN window (founder, 2026-09-23). Opened here and the intent cleared
        // at once: the coordinator's job is to say a compose was ASKED for, and from that moment the
        // window owns it. Clearing immediately is also what takes compose out of
        // `isModalPresented`, which is correct now that it is not modal to anything.
        //
        // GRE-473 dissolves with the sheet. Two rapid triggers used to show the first and swallow the
        // second, because one sheet cannot present two things; two triggers are now two windows.
        .onChange(of: coordinator.composeIntent) { _, intent in
            guard let intent else { return }
            coordinator.composeIntent = nil
            presentCompose(intent)
        }
        // A `mailto:` link, from a web page or another app, opens as a New Message (founder,
        // 2026-09-29). Straight to `presentCompose`, not through `composeIntent`: two links in one
        // go would overwrite each other there before this view saw the first. Re-run when the
        // account list lands, so a link that launched the app waits for an account instead of being
        // dropped.
        .modifier(MailtoOpener(pending: mailtoInbox?.pending.count ?? 0,
                               account: coordinator.newMessageDefaultAccount,
                               open: openLinkedMessages))
    }

    private func openLinkedMessages() {
        guard let mailtoInbox else { return }
        for intent in mailtoInbox.takeIntents(sendingFrom: coordinator.newMessageDefaultAccount) {
            presentCompose(intent)
        }
    }

    private func presentCompose(_ intent: ComposeModel.Intent) {
        // Read BEFORE the window opens (founder, 2026-09-29): opening it takes key focus from the
        // pane, and the selection is only worth quoting as it stood when Reply was pressed.
        Task { @MainActor in
            // A draft already open in a window is brought forward, not opened twice (founder,
            // 2026-11-04): found by its Gmail draft id, since its message changes on every save.
            var draft: String?
            if case .editDraft(let messageID, let accountId) = intent,
               let row = try? await coordinator.store.draft(forMessage: messageID, accountId: accountId) {
                draft = ComposeModel.draftWindowKey(accountId: accountId, draftId: row.id)
            }
            let selection = await Self.selectionToQuote(for: intent)
            let drawn = await Self.drawnPhotos(for: intent)
            presentCompose(intent, quoting: selection, drawn: drawn, draft: draft)
        }
    }

    /// Reply and Reply All quote the text selected in the message they answer; nothing else does.
    private static func selectionToQuote(for intent: ComposeModel.Intent) async -> String? {
        switch intent {
        case .reply(let id, let accountId), .replyAll(let id, let accountId):
            return await EmailSelection.shared.selectedText(in: MessageRef(accountId: accountId, id: id))
        default:
            return nil
        }
    }

    /// Reply, Reply All and Forward quote only the photos the pane drew (GRE-553); read here, before
    /// the window opens, for the same reason as the selection.
    private static func drawnPhotos(for intent: ComposeModel.Intent) async -> Set<String>? {
        switch intent {
        case .reply(let id, let accountId), .replyAll(let id, let accountId), .forward(let id, let accountId):
            return await EmailSelection.shared.visiblePhotos(in: MessageRef(accountId: accountId, id: id))
        default:
            return nil
        }
    }

    private func presentCompose(_ intent: ComposeModel.Intent, quoting selection: String?, drawn: Set<String>?,
                                draft: String?) {
        composeWindows.present(title: "New Message", draft: draft) { close, nameDraft in
            ComposeSheetHost(intent: intent, store: coordinator.store, quotedSelection: selection, drawnPhotos: drawn,
                             composing: composing, outbox: outbox,
                             bodyFetch: bodyFetch, attachmentFetch: attachmentFetch,
                             onSent: { outcome in Task { await coordinator.afterSend(outcome) } },
                             // A saved draft is already in the store (the foundation Composer
                             // writes it), but the list will not show it until something
                             // re-queries. NOT `syncNow`: this needs no network, and a delta on
                             // every autosave would be absurd.
                             onDraftSaved: { Task { await coordinator.reloadAfterDraftSave() } },
                             onFailedAfterClose: { failure, saved in
                                 coordinator.composeFailedAfterClose(failure, savedInDrafts: saved)
                             })
                // Re-injected by hand. A hosting controller built here inherits nothing from the
                // SwiftUI environment around it, and a missing seam degrades SILENTLY: `NoComposing`
                // and `NoOutbox` are no-ops, so a compose would look normal and send nothing.
                .environment(\.palette, palette)
                .environment(\.composing, composing)
                .environment(\.selfAddress, selfAddress)
                .environment(\.outbox, outbox)
                .environment(\.sendAs, sendAs)
                .environment(\.bodyFetch, bodyFetch)
                .environment(\.attachmentFetch, attachmentFetch)
                .environment(\.rawSource, rawSourceFetcher)
                .environment(\.closeCompose, close)
                .environment(\.nameComposeDraft, NameComposeDraftAction(name: nameDraft))
                .environment(\.contactPhotos, contactPhotos)
                .environment(\.accountColors, coordinator.accountColors)
        }
    }
}

/// Builds the `ComposeModel` asynchronously (its `init` prefills from the store) before handing
/// off to `ComposeWindow`. Lives here rather than in `ComposeWindow.swift` because it is purely
/// presentation glue for `RootView`'s sheet, not part of the reusable compose window content.
struct ComposeSheetHost: View {
    /// Read from the environment rather than taken as an initializer parameter: the call site is a
    /// long expression the type-checker already struggles with, and one more argument tipped it into
    /// "unable to type-check in reasonable time".
    @Environment(\.sendAs) private var sendAs
    /// Read here rather than in `RootView` for the same reason as `sendAs`: one more argument on that
    /// call site tips the type-checker over.
    @AppStorage(UndoSendDelay.storageKey) private var undoSendDelay = UndoSendDelay.defaultSeconds
    /// GRE-508. Read here for the same reason as `sendAs`.
    @AppStorage(SignatureUse.storageKey) private var signatureUse = SignatureUse.defaultValue.rawValue
    /// Only forward-as-attachment uses it, and only at prefill.
    @Environment(\.rawSource) private var rawSource
    /// Names this window's draft to the presenter (one window per draft). Environment for the same
    /// reason as `sendAs`.
    @Environment(\.nameComposeDraft) private var nameDraft
    /// Recipient suggestions draw on the sending account's contacts through it (GRE-381). Environment
    /// for the same reason as `sendAs`.
    @Environment(\.contactPhotos) private var contactPhotos
    let intent: ComposeModel.Intent
    let store: MailStore
    /// See `ComposeModel.quotedSelection`.
    var quotedSelection: String? = nil
    /// See `ComposeModel.drawnPhotos`.
    var drawnPhotos: Set<String>? = nil
    let composing: any MailComposing
    let outbox: any Outboxing
    let bodyFetch: any BodyFetching
    let attachmentFetch: any AttachmentFetching
    /// Fired once, after a successful enqueue to the durable outbox (`.queued`, not `.sent` —
    /// GRE-297), so `RootView` can trigger `syncNow()`, which flushes the outbox and reconciles
    /// the just-sent message. Observed here (outside `ComposeModel`/`ComposeWindow`) rather than
    /// by changing either contract: `ComposeWindow` already reacts to `model.sendState == .queued`
    /// to dismiss itself, and this is the same pattern watching the same published state.
    /// Carries everything decided at the moment of queueing: the thread to archive if Send and
    /// Archive was pressed, and the entry and hold that Undo Send needs.
    let onSent: (MailboxCoordinator.SendOutcome) -> Void
    /// Same contract as `onSent`, watching the same kind of published state (see `onSent`).
    let onDraftSaved: () -> Void
    /// A send that fails after the window closed (GRE-512 final review, M7). Handed to the model
    /// itself, not observed here: this view is gone by then, and its `.onChange` with it.
    let onFailedAfterClose: (String, Bool) -> Void
    @State private var model: ComposeModel?
    /// Use Gmail's Version (GRE-198): the same window, rebuilt on Gmail's copy of the draft.
    @State private var reopened: ComposeModel.Intent?

    var body: some View {
        Group {
            if let model {
                ComposeWindow(model: model)
                    .onChange(of: model.sendState) { _, newValue in
                        if newValue == .queued {
                            onSent(.init(archiveThreadID: model.archiveOnSendThreadID,
                                         archiveAccountID: model.archiveOnSendAccountID,
                                         entryID: model.queuedEntryID,
                                         holdSeconds: model.queuedHoldSeconds,
                                         to: model.to, subject: model.subject))
                        }
                    }
                    .onChange(of: model.draftWrites) { _, _ in onDraftSaved() }
                    .onChange(of: model.reopenAs) { _, next in if let next { reopened = next } }
                    .onChange(of: model.draftWindowKey) { _, key in nameDraft(key) }
            } else {
                ProgressView().frame(width: 520, height: 440)
            }
        }
        // Keyed on the INTENT, not bare (GRE-473). A bare `.task` runs once per view identity, and
        // `@State` survives the re-init that a new intent causes, so the `model == nil` guard meant a
        // second compose trigger arriving while the sheet was already up kept showing the FIRST one:
        // press New Message and then Reply quickly enough and you get a blank compose instead of the
        // reply. The latest intent must win, which is what a keyed task gives.
        //
        // Clearing `model` first is deliberate: without it the previous intent's window stays on screen
        // for the length of the new prefill, which is a store read and a `replyContext` fetch.
        // A new intent from outside starts over on it, not on an earlier Use Gmail's Version.
        .onChange(of: intent) { _, _ in reopened = nil }
        .task(id: reopened ?? intent) {
            model = nil
            let photos = contactPhotos
            let contacts: @Sendable (String) async -> [ResolvedContact] = { accountId in
                await photos?.resolvedForSuggestions(accountId: accountId) ?? []
            }
            let built = await ComposeModel(intent: reopened ?? intent, store: store, composing: composing, bodyFetch: bodyFetch, outbox: outbox, attachmentFetch: attachmentFetch, sendAs: sendAs, undoSendDelay: undoSendDelay, rawSource: rawSource,
                                           signatureUse: SignatureUse(rawValue: signatureUse) ?? .always,
                                           signatureUseByAddress: SignatureUse.byAddress(),
                                           quotedSelection: reopened == nil ? quotedSelection : nil,
                                           drawnPhotos: reopened == nil ? drawnPhotos : nil,
                                           contactsForAccount: contacts)
            built.onFailedAfterClose = onFailedAfterClose
            // The same local re-read an autosave triggers, once the close has saved or deleted.
            built.onClosed = onDraftSaved
            model = built
            nameDraft(built.draftWindowKey)
        }
    }
}


/// Moves keyboard focus into the toolbar's search field when the menu bar asks (GRE-440).
///
/// Split out as a modifier because `@FocusState` needs to live somewhere that is not the
/// already-large `RootView.body`.
private struct SearchFocusOnRequest: ViewModifier {
    let requests: Int
    @FocusState private var searchFocused: Bool

    func body(content: Content) -> some View {
        content
            .searchFocused($searchFocused)
            .onChange(of: requests) { _, _ in searchFocused = true }
    }
}

extension View {
    /// Stops the unified toolbar drawing the window's title, while keeping the window NAMED.
    ///
    /// `WindowChrome` sets `titleVisibility = .hidden`, which was enough before macOS 27 and is not
    /// now: 27 draws the title anyway, so it appeared alongside the toolbar's own mailbox title.
    ///
    /// `navigationTitle` stays: the Window menu and a minimised Dock tile read it, and setting it to
    /// "" is what left both blank before (GRE-432 review).
    func hidingWindowTitle() -> some View {
        toolbar(removing: .title)
    }
}

/// The mailbox's Account Added sheet (GRE-384), as its own modifier so `RootView.body` stays within
/// what the type-checker will solve. Presented by `item:`, keyed on the account (final review M3).
private struct AccountSetupPresenter: ViewModifier {
    let coordinator: MailboxCoordinator

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { coordinator.accountSetup }, set: { _ in })) { setup in
            AccountSetupSheet(model: setup,
                              onConfirm: { Task { await coordinator.finishAccountSetup() } },
                              onCancel: nil)
        }
    }
}

/// "Show it anyway?" for an account a macOS Focus paused (GRE-635). Coordinator state, so it joins
/// `isModalPresented`. Shaped like the Block confirmation: the request is handed to Show whole, since
/// dismissing clears `pausedAccountPending` through the binding before or after the button's action.
private struct PausedAccountAlert: ViewModifier {
    let coordinator: MailboxCoordinator

    func body(content: Content) -> some View {
        content.alert(coordinator.pausedAccountPending.map { FocusPausedCopy.alertTitle($0.title) } ?? "",
                      isPresented: Binding(get: { coordinator.pausedAccountPending != nil },
                                           set: { if !$0 { coordinator.cancelPausedAccount() } }),
                      presenting: coordinator.pausedAccountPending) { request in
            Button(FocusPausedCopy.alertConfirm) { Task { await coordinator.confirmPausedAccount(request) } }
            Button("Cancel", role: .cancel) { coordinator.cancelPausedAccount() }
        } message: { _ in
            Text(FocusPausedCopy.alertMessage)
        }
    }
}

/// The label Rename sheet, Delete confirmation, and New Label sheet, as ONE modifier (GRE-513, moved
/// from `SidebarView`).
///
/// A modifier rather than three modifiers inlined on `RootView.body`, for the same reason
/// `AccountSetupPresenter` above is split out: `RootView.body` is already large enough that one more
/// inline closure risks the type-checker's budget, and `SidebarView`'s own comment on this same type
/// recorded that exact failure once already ("tipped the already-large List expression past the
/// SwiftUI type-checker's budget").
///
/// Hosted on `RootView`, the always-mounted root of the mailbox window, rather than on `SidebarView`:
/// the sidebar column auto-collapses below 760pt and ⌃⌘S can hide it outright, and a modifier attached
/// to a view that can leave the hierarchy loses whatever sheet it was presenting along with it. All
/// three sheets are keyed off the COORDINATOR's own state now (`labelPendingRename`,
/// `labelPendingDelete`, `isCreatingLabel`), the same `draftPendingTrash` shape as the reading pane's
/// discard-draft confirmation, so nothing here depends on the sidebar still being on screen -- the
/// sidebar's row menu only REQUESTS a dialog (`requestRenameLabel`/`requestDeleteLabel`/
/// `beginCreatingLabel`).
private struct LabelSheets: ViewModifier {
    let coordinator: MailboxCoordinator
    /// New Label's own name field. Reset to "" in that sheet's own `onAppear`, which is safe there
    /// because New Label always starts from a KNOWN empty string, unlike Rename below: seeding
    /// Rename's field the same way (GRE-513 fix round 1) let the sheet's FIRST frame render whatever
    /// this field happened to hold from its last use -- another label's name, or New Label's own ""
    /// -- because `.onAppear` only runs AFTER that first layout pass. With the wrong name briefly in
    /// the field, `coordinator.labelNameProblem` could also flag a spurious duplicate for one frame.
    /// Rename gets its own child view instead (`RenameLabelSheetContent`), whose `@State` is
    /// constructed FROM the label being renamed, so there is no shared field for a previous sheet to
    /// have left something in.
    @State private var newLabelName = ""
    /// The account the New Label sheet's picker currently shows. Seeded from
    /// `coordinator.newLabelDefaultAccount` each time the sheet opens (the `onAppear` below), since the
    /// picker itself may then move it away from that default -- the coordinator's own property is only
    /// ever the STARTING point, not a live binding to what the user is choosing. Optional, not a
    /// placeholder account (GRE-511 leftovers): nil only when the coordinator knows no account at all,
    /// in which case Create is disabled below rather than silently offering `Account.migratedID`, which
    /// may appear in production only for Composer draft writes and the single-account CLI.
    @State private var newLabelAccountId: String?
    /// New Label's "Nest label under" choice (2026-11-24), seeded from `coordinator.newLabelParent`
    /// ("Add Sublabel…") each time the sheet opens.
    @State private var newLabelParent: UserLabel?

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { coordinator.labelPendingRename },
                                 set: { if $0 == nil { coordinator.cancelRenameLabel() } })) { label in
                RenameLabelSheetContent(label: label, coordinator: coordinator)
            }
            .sheet(isPresented: Binding(get: { coordinator.isCreatingLabel },
                                        set: { coordinator.isCreatingLabel = $0 })) {
                let choices = coordinator.newLabelAccountChoices
                let fullName = LabelNesting.name(newLabelName, under: newLabelParent)
                labelNameSheet(title: "New label", confirm: "Create", name: $newLabelName,
                      // Delegated to the coordinator (`newLabelProblem`) rather than checked here
                      // against `coordinator.sidebar.userLabels` directly: "New label and apply" over
                      // a real selection must not report a duplicate at all (the selection decides the
                      // account, and a same-named label there is reused, not refused), and the
                      // coordinator is what already knows whether that is the mode this sheet is in.
                      // Nil (no account chosen) reports no problem of its own -- `canCommit` below is
                      // what disables Create in that case, not a fabricated duplicate complaint.
                      problem: newLabelAccountId.flatMap { coordinator.newLabelProblem(fullName, accountId: $0) },
                      // Shown only when there is something to choose between (spec 2.3): a scope
                      // narrowed to one account, or one account signed in altogether, offers no picker,
                      // matching `ScopePicker.isDrawn`'s own single-account rule -- and neither does
                      // "New label and apply" over a real selection, whose account IS the selection's.
                      accessory: Group {
                          if !choices.isEmpty {
                              Picker("Account", selection: $newLabelAccountId) {
                                  ForEach(choices, id: \.id) { account in
                                      Text(account.title).tag(account.id as String?)
                                  }
                              }
                          }
                      },
                      // No account known at all is the one case `newLabelDefaultAccount` answers with
                      // nil (GRE-511 leftovers) -- Create has nothing to write to, so it disables rather
                      // than falling back to a placeholder account nobody chose.
                      parent: $newLabelParent,
                      parentChoices: newLabelAccountId.map {
                          LabelNesting.parentChoices(account: $0, in: coordinator.sidebar.labelTree)
                      } ?? [],
                      canCommit: newLabelAccountId != nil,
                      commit: {
                          guard let accountId = newLabelAccountId else { return }
                          let apply = coordinator.newLabelAppliesToSelection
                          let name = fullName
                          Task { await coordinator.createLabel(named: name, accountId: accountId, applyingToSelection: apply) }
                      },
                      dismiss: { coordinator.isCreatingLabel = false })
                .onAppear {
                    newLabelName = ""
                    newLabelAccountId = coordinator.newLabelDefaultAccount
                    newLabelParent = coordinator.newLabelParent
                }
                // A parent belongs to one account; choosing another account drops it.
                .onChange(of: newLabelAccountId) { _, account in
                    if newLabelParent?.account != account { newLabelParent = nil }
                }
            }
            .confirmationDialog("Delete this label?", isPresented: Binding(
                get: { coordinator.labelPendingDelete != nil },
                set: { if !$0 { coordinator.cancelDeleteLabel() } }
            ), presenting: coordinator.labelPendingDelete) { label in
                Button("Delete \(label.displayName)", role: .destructive) {
                    Task { await coordinator.deleteLabel(label) }
                    coordinator.cancelDeleteLabel()
                }
                Button("Cancel", role: .cancel) { coordinator.cancelDeleteLabel() }
            } message: { label in
                // `displayName`, not `name` (GRE-511 final review item 6): two accounts can hold a
                // same-named label, and this dialog is destructive, so it names the account too.
                Text("\(label.displayName) will be removed from every message that carries it, "
                     + "in Gmail too. This cannot be undone.")
            }
    }
}

/// The Rename sheet's own content (GRE-513 fix round 1), separated out of `LabelSheets` so its name
/// field can be INITIALISED FROM THE LABEL rather than reset in `.onAppear`.
///
/// `.onAppear` fires only after the first layout pass, so seeding the (previously shared) field there
/// let a sheet's first rendered frame show whatever the field held from its last use -- a different
/// label's name mid-edit, or New Label's own "" -- with `coordinator.labelNameProblem` liable to flag
/// that stale text as a spurious duplicate for one frame before `onAppear` corrected it. A dedicated
/// view fixes it at the source: SwiftUI constructs a fresh instance of it every time `.sheet(item:)`
/// presents a new item identity (the same re-presentation `AccountSetupPresenter` already relies on
/// for the Account Added sheet moving between accounts), so `name`'s own `init` runs before anything
/// is drawn, seeded from that call's own `label` and nothing left over from a previous one.
private struct RenameLabelSheetContent: View {
    let label: UserLabel
    let coordinator: MailboxCoordinator
    @State private var name: String
    /// Where the label sits, as Gmail's Edit dialog shows it: its own part of the name in the field
    /// and its parent in "Nest label under", so moving it is choosing another parent (2026-11-24).
    @State private var parent: UserLabel?

    init(label: UserLabel, coordinator: MailboxCoordinator) {
        self.label = label
        self.coordinator = coordinator
        let parts = LabelNesting.parts(of: label, in: coordinator.sidebar.labelTree)
        _name = State(initialValue: parts.name)
        _parent = State(initialValue: parts.parent)
    }

    var body: some View {
        let fullName = LabelNesting.name(name, under: parent)
        labelNameSheet(title: "Rename label", confirm: "Rename", name: $name,
              problem: coordinator.labelNameProblem(fullName, renaming: label),
              accessory: EmptyView(),
              parent: $parent,
              parentChoices: LabelNesting.parentChoices(account: label.account, in: coordinator.sidebar.labelTree,
                                                        excluding: label),
              commit: { Task { await coordinator.renameLabel(label, to: fullName) } },
              dismiss: { coordinator.cancelRenameLabel() })
    }
}

/// One sheet for creating and for renaming. The problem is shown AS THE USER TYPES rather than after
/// Gmail refuses, because Gmail's refusals are a bare 409 for a duplicate and a bare 400 for an empty
/// name, and neither says anything anyone can act on. `accessory` is the New Label sheet's account
/// picker, or `EmptyView()` for a rename, which has no account to choose (a label can't change which
/// account it belongs to).
///
/// A free function rather than a method on `LabelSheets` (GRE-513 fix round 1): `RenameLabelSheetContent`
/// is a separate type and needs this too, so the caller's own name field is taken explicitly as a
/// `Binding` instead of read off `self`. `dismiss` is a separate closure from `commit`, called by
/// Cancel alone and by the confirm button and Return together, exactly like the two-step it replaces:
/// each caller clears only its OWN pending state (Rename cancels the rename; New Label just closes
/// itself), rather than one shared `dismiss()` clearing both regardless of which sheet was open.
///
/// `canCommit` defaults to true (Rename always has the label it is renaming, so it never has anything
/// to disable Create for): New Label alone can find itself with no account at all, and passes false
/// then rather than falling back to a placeholder account nobody chose (GRE-511 leftovers).
@MainActor @ViewBuilder
func labelNameSheet<Accessory: View>(title: String, confirm: String, name: Binding<String>,
                   problem: LabelNameRules.Problem?, accessory: Accessory,
                   parent: Binding<UserLabel?>, parentChoices: [UserLabel], canCommit: Bool = true,
                   commit: @escaping @MainActor () -> Void, dismiss: @escaping @MainActor () -> Void) -> some View {
    let issue = name.wrappedValue.isEmpty ? nil : problem
    VStack(alignment: .leading, spacing: Space.s3) {
        Text(title).font(DSFont.sans(FontSize.lg, weight: .semibold))
        accessory
        TextField("Name", text: name)
            .onSubmit { if issue == nil, !name.wrappedValue.isEmpty, canCommit { commit(); dismiss() } }
        // Gmail's "Nest label under" (2026-11-24): a checkbox and the account's labels. Shown only
        // when there is a label to nest under.
        if !parentChoices.isEmpty {
            HStack {
                Toggle("Nest label under", isOn: Binding(
                    get: { parent.wrappedValue != nil },
                    set: { parent.wrappedValue = $0 ? (parent.wrappedValue ?? parentChoices.first) : nil }))
                Picker("Parent label", selection: parent) {
                    if parent.wrappedValue == nil { Text("Choose a label").tag(UserLabel?.none) }
                    ForEach(parentChoices) { Text($0.name).tag(Optional($0)) }
                }
                .labelsHidden()
                .disabled(parent.wrappedValue == nil)
            }
        }
        if let issue {
            Text(issue.message)
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button("Cancel", action: dismiss)
            Button(confirm) { commit(); dismiss() }
                .keyboardShortcut(.defaultAction)
                .disabled(name.wrappedValue.isEmpty || issue != nil || !canCommit)
        }
    }
    .padding(Space.s4)
    .frame(width: 360)
}

/// Runs `open` whenever a `mailto:` link arrives or the account to send it from changes. Its own
/// modifier only because `RootView.body` is already at the edge of what the type-checker will take.
private struct MailtoOpener: ViewModifier {
    let pending: Int
    let account: String?
    let open: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: pending, initial: true) { _, _ in open() }
            .onChange(of: account) { _, _ in open() }
    }
}

/// Keeps `MailboxCoordinator.markReadSetting` equal to the stored preference. Its own modifier only
/// because `RootView.body` is at the edge of what the type-checker will take.
private struct MarkReadPusher: ViewModifier {
    let setting: MarkReadSetting
    let coordinator: MailboxCoordinator

    func body(content: Content) -> some View {
        content.onChange(of: setting, initial: true) { _, value in coordinator.markReadSetting = value }
    }
}

/// Keeps `MailboxCoordinator.nextSelection` and the reading pane's `conversationOrder` equal to the
/// stored preferences. Reads them itself, so `RootView.body` (at the type-checker's limit) gains one line.
private struct ViewingPusher: ViewModifier {
    let coordinator: MailboxCoordinator
    @AppStorage(NextSelection.storageKey) private var nextSelection = NextSelection.defaultValue
    @AppStorage(ConversationOrder.storageKey) private var conversationOrder = ConversationOrder.defaultValue

    func body(content: Content) -> some View {
        content
            .onChange(of: nextSelection, initial: true) { _, value in coordinator.nextSelection = value }
            .onChange(of: conversationOrder, initial: true) { _, value in coordinator.reading.conversationOrder = value }
    }
}

/// Keeps `keyboardPreset` and `keyboardPane` on the coordinator equal to the stored preference and the
/// window's `@FocusState`. Its own modifier because `RootView.body` is at the type-checker's limit.
private struct KeyboardStatePusher: ViewModifier {
    let preset: KeyboardPreset
    let pane: MailboxPane?
    let coordinator: MailboxCoordinator
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .onChange(of: preset, initial: true) { _, value in coordinator.keyboardPreset = value }
            .onChange(of: pane, initial: true) { _, value in coordinator.keyboardPane = value }
            // `?` in the Gmail preset (GRE-404); the coordinator can only ask.
            .onChange(of: coordinator.shortcutsWindowRequests) {
                openWindow(id: KeyboardShortcutsView.windowID)
            }
    }
}
