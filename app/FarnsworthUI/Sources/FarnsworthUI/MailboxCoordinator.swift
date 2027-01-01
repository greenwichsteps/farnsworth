import AppKit
import Foundation
import MailStore

@MainActor
@Observable
public final class MailboxCoordinator {
    public let sidebar: SidebarModel
    public let list: MailListModel
    public let reading: ReadingPaneModel
    public let outboxList: OutboxModel

    public private(set) var selection: SidebarItem?
    /// The accounts this mailbox is showing (GRE-205). `.all` until the user says otherwise.
    ///
    /// The EFFECTIVE scope (GRE-635): `chosenScope` as a Focus's pause lets it show. Written only by
    /// `applyScope` and `reloadAccounts`, both from `MailboxScope.effective`.
    public private(set) var scope: MailboxScope = .all
    /// The scope the person chose, and the only one `scopeDefaults` stores (GRE-635). A Focus moves
    /// `scope` off a paused account without touching this, so the choice comes back when it ends.
    private var chosenScope: MailboxScope = .all
    /// Which accounts the current Focus has paused, and what the person has done about it (GRE-635).
    /// Read from `focusPauseDefaults`, which the Focus filter writes before calling `focusChanged`.
    public private(set) var focusPause: FocusPause = .none
    private let focusPauseDefaults: FocusPauseDefaults
    /// The account list the Focus filter offers in System Settings, rewritten on every `reloadAccounts`.
    private let focusAccountDirectory: FocusAccountDirectory
    /// The "Show it anyway?" question for a paused account, while it is up (GRE-635). Joins
    /// `isModalPresented`.
    public private(set) var pausedAccountPending: PausedAccountRequest?
    /// Every known account is paused, the person has not chosen Show Anyway, and nothing is shown
    /// because of it: the list says why in place of the mail (GRE-635). The empty state's one predicate.
    /// Based on what is SHOWN, so Show on one account (an override) lists that account's mail instead.
    public var everyAccountPaused: Bool {
        !focusPause.showingAnyway && focusPause.everyAccountPaused(known: knownAccounts) && scopedAccounts.isEmpty
    }
    /// Resolved once per scope or account-list change, so the hot reload paths never recompute it.
    public private(set) var scopedAccounts: Set<String> = []
    public private(set) var knownAccounts: [Account] = []
    /// Bumped on every account reload, including a move to or from an account's own Google client, which keeps
    /// the ids: what the trial card keys its `anyAccountOnOurClient()` check on.
    public private(set) var accountsRevision = 0

    /// Whether this build has a Google client of ours at all (false in the public build).
    public var hasBuiltInClient: Bool { accounts.clientReader.hasBuiltInClient }
    /// Whether any account signs in through our Google client rather than its owner's own. Only those can
    /// notify while quit, so only they have a use for a subscription (the trial card asks this).
    public func anyAccountOnOurClient() async -> Bool {
        for account in knownAccounts where !(await accounts.usesOwnClient(id: account.id)) { return true }
        return false
    }
    /// Every account's color (GRE-208), the one owner Settings writes too. Updated with `knownAccounts`.
    public let accountColors: AccountColors
    private let scopeDefaults: ScopeDefaults
    /// Each account's notification choice (founder, 2026-09-29), read on every sync so a change in
    /// Settings applies to the next arrival without a relaunch.
    private let notificationDefaults: NotificationDefaults
    /// GRE-284 step 3: cursors handed to the notification extension, and the ids it already bannered.
    private let pushHandoff: PushHandoff
    /// The cursors last handed off, so an unchanged one does not touch the keychain every tick.
    private var handedOffCursors: [String: String] = [:]
    /// The change generation the cursors were last read at; nil until the first tick reads them.
    private var cursorsReadAtGeneration: UInt64?
    /// How many windows' schedulers drive this session's sync now (`syncStarted` adds one,
    /// `syncStopped` takes one, never below zero). The session beats while it is above zero (review M1:
    /// two windows on one session, and one closing must not silence the other).
    private var activeSchedulers = 0
    /// Every session's mailbox windows, counted for the whole app (each window has its own session).
    /// Settable for tests, which need a count of their own.
    var mailboxWindows: MailboxWindowCount = .shared
    /// The Mac (or its display) sleeps, so no scheduler polls: no heartbeat (live 2026-11-30, L4).
    private var syncIsAsleep = false
    /// When opening an unread message marks it read (founder, 2026-09-29). Pushed in by `RootView`
    /// from the stored preference, the way the list mode is.
    /// Seeded from the stored preference, not left at the default until `RootView` pushes it (review,
    /// 2026-09-30): an open that runs before the window's first `onChange` (a notification tapped at
    /// launch) would otherwise read a Manually message as Immediately.
    public var markReadSetting: MarkReadSetting = .stored
    /// Settings > Viewing > After archive or delete (founder, 2026-12-01). Seeded and pushed the way
    /// `markReadSetting` is.
    public var nextSelection: NextSelection = .stored
    /// Settings > General > Keyboard shortcuts (GRE-404). Seeded from the defaults for the same reason
    /// as `markReadSetting` (in `init`, from `presetDefaults`); `RootView` keeps it current, and
    /// `MailboxKeyRouter` reads it at every key.
    public var keyboardPreset: KeyboardPreset = .defaultValue
    /// Which pane `RootView`'s `@FocusState` says has the keyboard, mirrored here because the router
    /// lives outside the view tree. The router uses it ONLY to tell the message list's table from the
    /// sidebar's: both are `SwiftUIOutlineListView`, with no identifier that reaches AppKit (probed
    /// 2026-10-14). A text field is never a table, so this mirror can never make typing fire a key.
    /// Internal, not public: `MailboxPane` is.
    var keyboardPane: MailboxPane?
    /// A test's stand-in for the chosen option's wait, so a test need not wait real seconds; nil in
    /// the app, where `markReadWait` is the option's own `delay`.
    private let markReadDelay: Duration?
    /// How long an opened message waits before it is read under the current choice.
    var markReadWait: Duration { markReadDelay ?? markReadSetting.delay ?? .zero }
    /// The delayed mark for the message open now, cancelled the moment another one opens.
    private(set) var pendingMarkRead: Task<Void, Never>?
    /// How often `resetLocalCopy` looks again for a running sync to end: 50 ms, up to a minute.
    var resetSyncPoll: Duration = .milliseconds(50)
    /// The background fetch of the opened row's neighbours' bodies (`prefetchNeighbours`). Replaced by
    /// every open; read by tests to wait for it.
    private(set) var bodyPrefetch: Task<Void, Never>?
    /// Bodies being fetched now. A second request for one waits on the first instead of asking Gmail
    /// again, so opening a row the prefetch is still fetching costs no second round trip.
    private var bodyFetchesInFlight: [MessageRef: Task<Void, Never>] = [:]
    /// What `pendingMarkRead` will mark, so a list-mode switch can move it to the mapped row.
    private var pendingMarkReadTarget: MailTarget?
    /// Whether the trial panel covers the reading pane (`SubscriptionGate` reports it). Behind it an opened
    /// conversation has not been seen, so it is not marked read; closing the panel applies the mark-read
    /// setting from that moment, if the conversation is still the one open (founder, 2026-12-10).
    public private(set) var readingPaneCovered = false
    /// The conversation opened behind the panel whose read waits for the panel to close.
    private var heldMarkReadTarget: MailTarget?
    /// The running backfill, so a reset can tell it to start that account over.
    private var backfillLoop: BackfillLoop?
    /// The running contacts refresh (GRE-381), so a Contacts switch in Settings can reach it.
    private var contactsLoop: ContactsLoop?
    /// The row the user picked: a conversation, or one message with threading off (GRE-448). Typed,
    /// because most threads share their id with one of their own messages.
    /// Every row the user has selected (GRE-194).
    ///
    /// ONE fact. `selectedTarget` is a VIEW of it rather than a second store, because a selection kept
    /// in two places is the shape this app has already been bitten by three times (GRE-380, GRE-396,
    /// GRE-472). Empty means nothing is selected; more than one means a bulk action.
    public private(set) var selectedTargets: Set<MailTarget> = [] {
        // A row is carried past the loaded page only while it is selected (see `MailListModel.carried`).
        // Here, so none of this property's many writers can forget it.
        didSet {
            if selectedTargets != oldValue { selectionChangedForUnsubscribe() }
            // Only the rows whose selection changed are told (`selectionFlag(for:)`).
            for id in selectedTargets.symmetricDifference(oldValue) {
                selectionFlags[id]?.isSelected = selectedTargets.contains(id)
            }
            guard !list.carried.isEmpty else { return }
            let before = list.carried.count
            list.carried.formIntersection(selectedTargets)
            // The released row is still on screen until the rows are rebuilt; the next tick does that
            // even when the store has not changed (P5 review). Only when a row was actually released.
            if list.carried.count < before { carriedRowReleased = true }
        }
    }

    /// One row's selection, for that row's views to read (open probe, 2026-12-30). Every row used to read
    /// `selectedTargets`, so moving the selection re-drew every visible row before the open could start;
    /// a flag changes only when its own row's selection does. Made on first read, and never read through
    /// `selectedTargets` (its backing store instead), so asking for one tracks nothing but the flag.
    ///
    /// Kept for the session, one small object per row shown: a row view holds the flag it read, so one
    /// dropped while its row is on screen would never change again (the GRE-380 shape).
    public func selectionFlag(for id: MailTarget) -> RowSelectionFlag {
        if let flag = selectionFlags[id] { return flag }
        let flag = RowSelectionFlag(isSelected: _selectedTargets.contains(id))
        selectionFlags[id] = flag
        return flag
    }
    @ObservationIgnored private var selectionFlags: [MailTarget: RowSelectionFlag] = [:]

    /// The ONE selected row, or nil when nothing is selected AND when several are.
    ///
    /// Nil for a multi-selection on purpose: everything that reads this wants "the conversation on
    /// screen" or "the row an action applies to", and with four rows selected there is no such thing.
    /// The bulk path reads `selectedTargets` instead, so no caller can silently act on one row of four.
    public var selectedTarget: MailTarget? {
        selectedTargets.count == 1 ? selectedTargets.first : nil
    }
    /// Conversations or single messages (GRE-448 §5.4). Changed only through `setListMode`, which keeps
    /// the list, the badges and the selection in step with it.
    public private(set) var listMode: ListMode = .conversations
    public var composeIntent: ComposeModel.Intent?

    /// Exposed so the presenting view (`RootView`) can build a `ComposeModel`, which needs the
    /// raw store for prefill (`ComposeModel.init(intent:store:composing:selfAddress:)`).
    public let store: MailStore
    /// Which accounts failed their last sync, flush, send or search, if any (GRE-205). Empty is the
    /// normal state. The union of the five slots below, recomputed by `recomputeSyncFailures()` every
    /// time one of them changes.
    ///
    /// **Surfaced now, on the status line and on `AccountsSettingsModel.Row.state` (task 11).** The
    /// data was collected from GRE-205's earlier steps onward because the alternative was swallowing it
    /// with `try?`, which is what made "sync failed" the only sentence the UI could say, untrue the
    /// moment a second account syncs fine, and it sends the user to fix the wrong thing.
    /// `MailboxStatusBar` is the home: it already exists, is already transient, and already has two
    /// homes for the collapsed-sidebar case. `SyncFailureStatus.message(for:)` is the sentence.
    ///
    /// **Seeded at construction, not only written by `syncNow`** (review finding, GRE-205 fix round 1):
    /// a first-run sync can itself be PARTIAL now (one account synced, another did not), and
    /// `SessionModel` builds the coordinator only after that sync returns, so `syncNow`'s own write is
    /// too late to carry the news of a failure that already happened. `initialSyncFailures` is that
    /// one-shot seed; the first `syncNow` afterwards (launch's background delta, ⌘R, the poll timer)
    /// overwrites it with a fresher answer the ordinary way.
    public private(set) var syncFailures: [AccountSyncFailure]
    /// The latest report from `sync.delta()` (and a first-run Phase 1 sync, via `initialSyncFailures`).
    /// A COMPLETE report every time it runs (`AccountFanOut` walks every known account), so it is
    /// REPLACED wholesale by each new report, never merged onto its own previous one. See
    /// `recomputeSyncFailures` for why the five slots below are kept apart rather than folded into one.
    private var deltaFailures: [AccountSyncFailure] = []
    /// The latest report from `sync.reconcileLabels()`. Same replace-wholesale reasoning as
    /// `deltaFailures`; kept separate because label reconciliation does not run every tick
    /// (`reconcilingLabels`), so it must not be overwritten by a delta that ran without it.
    private var reconcileFailures: [AccountSyncFailure] = []
    /// The latest report from `flush.flush()`, run from `flushSerialized()` inside a triage action and
    /// on every `syncNow`. Replaced wholesale on every flush, which can happen between sync ticks: a triage action must
    /// be able to report its own account trouble without waiting for the next `syncNow`.
    private var flushFailures: [AccountSyncFailure] = []
    /// The latest report from `outbox.flush()`, run at launch, every `syncNow`, and when an Undo Send
    /// hold expires.
    private var outboxFailures: [AccountSyncFailure] = []
    /// The latest report from a hybrid (Enter) search's own account fan-out (GRE-205 fix wave I3).
    /// Replaced wholesale on every completed HYBRID search, superseded or not: it is a statement about
    /// account HEALTH, not about the query, so even a search a later keystroke supersedes still says
    /// something true about whether an account's credentials work. `localOnly` (as-you-type) never
    /// fans out and MUST NOT write here at all (re-review fix): its `found.failures` is always `[]`,
    /// and writing that on every keystroke silently cleared a real hybrid failure the moment the user
    /// typed one more character. See the gate in `runSearch`.
    private var searchFailures: [AccountSyncFailure] = []
    private let flush: any MutationFlushing
    /// Creating, renaming, recolouring and deleting labels (GRE-192, GRE-217). Here as well as in
    /// Settings because another Mac mail app puts this on the sidebar and the founder wants it there too
    /// (2026-09-23): the sidebar is where a label is looked at, so it is where it is managed.
    private let labels: any LabelManaging
    /// Signing in again to an account whose Google sign-in expired (founder, 2026-09-29), from the
    /// status bar's Sign In button. The same seam Settings > Accounts adds and removes accounts through.
    private let accounts: any AccountManaging
    private let sync: any MailSyncing
    private let backfill: any Backfilling
    /// One account's Google contacts into the store (GRE-381), run by `ContactsLoop`.
    private let contacts: any ContactsRefreshing
    public let outbox: any Outboxing
    private let bodyFetch: any BodyFetching
    /// GRE-574: the RFC 8058 POST and the browser, behind seams so tests never touch either.
    private let oneClick: any OneClickUnsubscribing
    /// False when the system refused to open it (review M5).
    private let openURL: @MainActor (URL) -> Bool
    let search: any Searching

    /// True while the list is showing search results rather than the selected mailbox.
    /// Every list reload MUST go through `reloadList()` so it honours this — see that comment.
    public private(set) var isSearching = false

    /// The text in the toolbar's search field (GRE-436).
    ///
    /// Owned HERE rather than in `RootView`'s `@State`, because the coordinator is what decides when a
    /// search ends and the view had no way to hear it. Picking a mailbox exits search mode and reloads
    /// the list, but the field went on showing the old query: the rows said Inbox and the field said
    /// "invoice", and `.onChange` could not correct it because the text had not changed.
    public private(set) var searchQuery = ""

    /// What the LAST search attempt did, which is a different fact from what the rows currently ARE
    /// (`isSearching`). A failed search deliberately leaves the previous rows in place, because an
    /// empty list would read as "no matches", so the only way a user can tell a failure from nothing
    /// happening is if something says so.
    public private(set) var searchActivity: SearchActivity = .idle

    public enum SearchActivity: Equatable, Sendable {
        case idle
        /// A query is on the wire. Only ever set for the Enter search; typing is local and instant.
        case running
        /// Offline, or Gmail returned an error. The rows on screen are whatever they were.
        case failed
    }

    /// Called by the search field on every keystroke. Writes through to the coordinator so that the
    /// field and the list can never disagree about whether a search is in progress.
    public func updateSearchQuery(_ text: String) {
        guard text != searchQuery else { return }
        searchQuery = text
        Task { [weak self] in
            // The keystroke must still be what is in the box by the time this runs. The task is
            // unstructured, held nowhere and cancelled by nothing, so picking a mailbox — which
            // clears the field and leaves search mode — does not stop one already scheduled. If it
            // then STARTS after the selection it takes the newest generation of all, so every guard
            // inside `runSearch` passes and it claims search mode back: the list flips to results for
            // a query the user can no longer see. Found while fixing GRE-487's sibling race, and
            // pre-existing.
            //
            // Here rather than in `searchAsYouType`, which is a public entry point that views and
            // tests call directly with a query of their choosing. The question "is this keystroke
            // still current" belongs to whoever owns the keystroke.
            guard let self, text == self.searchQuery else { return }
            await self.searchAsYouType(text)
        }
    }
    /// The matched messages backing the current results (GRE-448 §8.1), each carrying its own account
    /// (GRE-205 bare-id scoping), so a reload, or a switch between conversations and messages, can
    /// rebuild the rows without searching again and without guessing which account a hit belongs to.
    private var searchResultMessages: [MessageRef] = []
    /// The limit the last search stopped at, or nil when it returned everything. Reported by the
    /// search rather than inferred from the row count — see `SearchOutcome.truncatedAt`.
    public private(set) var searchTruncatedAt: Int?
    /// The rows on screen came from a search whose Gmail half failed for at least one account, so they
    /// are this Mac's matches only (GRE-585). Set with the rows, from the same outcome, so the title can
    /// never describe a different search than the one listed. A local (as-you-type) search makes no
    /// claim about Gmail and clears it.
    public private(set) var searchGmailFailed = false
    /// Bumped per search. Typing fires one search per keystroke, so a slower earlier query can resolve
    /// AFTER a newer one; without this the list would show results for a prefix the user has already
    /// typed past. Same generation-guard shape as `loadOpened`.
    private var searchGeneration = 0
    /// Test-only seam, the same shape as `ReadingPaneModel.beforeCommit` (GRE-435): awaited inside
    /// `runSearch` at the exact point a concurrent reload used to interleave, so the GRE-487 race can
    /// be reproduced deterministically instead of waiting for a loaded CI machine to land in a
    /// microsecond window. Nil in production, where it costs one nil check per search.
    var beforeSearchRowsBuild: (@MainActor () async -> Void)?
    public private(set) var isSyncing = false
    /// Bumped by the menu bar's Search Mail item. A `Commands` body cannot reach a view's
    /// `@FocusState`, so the menu raises a request and `RootView` observes the change and moves focus
    /// into the toolbar's search field. A counter rather than a Bool: two presses in a row must both
    /// land, and a Bool that is already true produces no `onChange`.
    public private(set) var searchFocusRequests = 0

    public func requestSearchFocus() { searchFocusRequests += 1 }

    /// Bumped when a mailbox is reached from the MENU, so the arrow keys land on its mail
    /// (GRE-472, founder decision 2026-09-22). Same counter-not-Bool reasoning as above.
    ///
    /// Raised at the two menu call sites rather than inside `select(item:)`, and that placement is
    /// the whole design. Focus follows the TRIGGER, not the state change: the sidebar's own click
    /// path also calls `select(item:)`, and requesting list focus there would immediately undo the
    /// sidebar focus that same click just asked for.
    public private(set) var listFocusRequests = 0

    public func requestListFocus() { listFocusRequests += 1 }

    /// Go > Go to Folder… (⇧⌘O). The menu can only ask; `RootView` owns the sheet.
    public private(set) var isPickingFolder = false

    public func requestGoToFolder() { isPickingFolder = true }

    /// Opens the toolbar's Move To popover: ⇧⌘M, or `v` in the Gmail preset (GRE-404). A counter, as
    /// `searchFocusRequests`: two presses in a row must both land.
    public private(set) var moveToRequests = 0
    public func requestMoveTo() { moveToRequests += 1 }

    /// Opens Help > Keyboard Shortcuts from `?` (GRE-404). `RootView` owns `openWindow`.
    public private(set) var shortcutsWindowRequests = 0
    public func requestShortcutsWindow() { shortcutsWindowRequests += 1 }
    public func dismissFolderPicker() { isPickingFolder = false }

    /// True while a sheet owns the window: compose, or the folder picker.
    ///
    /// The menu bar keeps receiving key equivalents while a document-modal sheet is up, and AppKit
    /// offers them to the main menu BEFORE the key window's responder chain. So every Message
    /// accelerator stayed live over the compose sheet — and ⌘⌫ is also Cocoa's standard
    /// `deleteToBeginningOfLine`, so the keystroke for clearing a line of your draft instead trashed
    /// the thread selected behind the sheet, with the confirmation toast landing on a sidebar the
    /// sheet was covering. ⇧⌘O was worse: asking for the picker while compose is up SWAPS the
    /// presented sheet, tearing down the compose view and its model, with GRE-280a autosave the only
    /// reason the draft survived (GRE-440 review, C2).
    ///
    /// The deleted `MailboxShortcuts` was immune to this by accident, because its hidden buttons lived
    /// in the window's own view tree and were inert while a sheet held key status. Moving the
    /// accelerators to the menu bar is what made the hazard reachable, so the gate has to be explicit.
    /// `draftPendingTrash` is in here for the same reason: it drives a `confirmationDialog`, and ⌘⌫
    /// over "Move this draft to Trash?" would otherwise trash the whole conversation behind it.
    public var isModalPresented: Bool {
        // Compose is deliberately NOT here any more. It was, because a sheet does not disable the
        // main menu and AppKit offers key equivalents to the menu before the key window's responder
        // chain, so ⌘⌫ clearing a line of a draft trashed the thread behind it (GRE-440). A compose
        // is its own window now: the mailbox window is not key, its `focusedSceneValue` is not
        // current, and every one of these items disables itself. `composeIntent` is also cleared the
        // instant the window opens, so keeping it here would have gated nothing anyway.
        isPickingFolder || draftPendingTrash != nil
            || rawSourceMessageID != nil || viewModalCount > 0
            // GRE-384: the Account Added sheet takes the keyboard like every sheet here.
            || accountSetup != nil
            // GRE-511 final review item 2: the New Label sheet has a text field, and ⌘⌫ in it is
            // also Cocoa's `deleteToBeginningOfLine` -- exactly GRE-440's hazard, now reachable from
            // the sidebar's label menu.
            || isCreatingLabel
            // GRE-513: the Rename sheet and the Delete confirmation used to be VIEW `@State`
            // (`SidebarView.LabelSheets`), joining here through `viewModalCount` the way the Move To
            // popover and the attachment alert still do. Both are now coordinator state, DERIVED the
            // same way `draftPendingTrash` is (see `labelPendingRename` below), so they join directly
            // and a collapsed sidebar can no longer strand either dialog with the menus disabled.
            || labelPendingRename != nil || labelPendingDelete != nil
            // GRE-577: the Block confirmation.
            || blockPending != nil
            // GRE-574: the Unsubscribe alert, derived like `draftPendingTrash`.
            || unsubscribeDialog != nil
            // GRE-635: "Show it anyway?" for an account a Focus paused.
            || pausedAccountPending != nil
    }

    /// The Account Added sheet on this window (GRE-384), for the first account whose sheet is still
    /// owed. Assigned ONLY by `presentNextAccountSetup` (from `start()` and after a Continue) and
    /// cleared by `finishAccountSetup`, when its account is removed or set up elsewhere, or when
    /// Settings opens the same account. The Settings pane presents its own after an add, so this
    /// deliberately does not react to adds (spec 3.6).
    public private(set) var accountSetup: AccountSetupModel?

    /// The account whose setup sheet the Settings pane has up, if any (GRE-384 final review M2).
    /// Pushed by the pane through the same Settings-to-mailbox wiring as `accountSettingsChanged`
    /// (`AccountsSettingsModel.onAccountSetupChanged`), so there is ONE presenter per account.
    private var setupOpenInSettings: String?

    /// Settings opened (or closed, with nil) a setup sheet for `accountID`. A pending sheet here for
    /// the same account is withdrawn at once: pressing Continue on it later would overwrite whatever
    /// was chosen in Settings. Clearing the claim presents nothing; the next `start()` offers the
    /// account again if its setup is still owed.
    public func accountSetupInSettings(_ accountID: String?) {
        setupOpenInSettings = accountID
        if let accountID, accountSetup?.accountID == accountID { accountSetup = nil }
    }

    /// Offers the next account still owed its sheet, unless one is already up.
    ///
    /// IDEMPOTENT, and that is load-bearing: `start()` runs more than once per window (from
    /// `SessionModel.enterData`, and again from `RootView`'s `.task`, which re-runs on every
    /// re-appearance). Replacing a pending sheet would throw away whatever the user had typed into it
    /// and swap the model under a sheet already on screen. The check is repeated AFTER the store read,
    /// because two overlapping calls can both pass the first one while suspended on it.
    func presentNextAccountSetup() async {
        guard accountSetup == nil else { return }
        let waiting = (try? await store.accountsAwaitingSetup()) ?? []
        guard accountSetup == nil else { return }
        // Read after the await: Settings may have opened an account while the store read was out.
        accountSetup = waiting.first { $0.id != setupOpenInSettings }
            .map { AccountSetupModel(account: $0, purpose: .added) }
    }

    /// Continue: save, apply the layout everywhere, then offer the next account still waiting. On a
    /// failed save the sheet stays up with the reason.
    public func finishAccountSetup() async {
        guard let setup = accountSetup else { return }
        guard await setup.save(to: store) else { return }
        accountSetup = nil
        pushHandoff.accountsChanged()   // the registration carries the tabs chosen here (review 2026-12-18, 5 #1)
        await accountSettingsChanged()
        await presentNextAccountSetup()
    }

    /// Modals owned by a VIEW rather than by this coordinator (GRE-443).
    ///
    /// The reading pane's download-failed alert lives as `@State` inside a private chip view, several
    /// levels below anything holding the coordinator, so it could not be added to the list above the way
    /// the compose sheet and the trash dialog were. It still takes the window modally, so every menu
    /// accelerator stayed live over it, including the delete key that Cocoa also maps to
    /// `deleteToBeginningOfLine`.
    ///
    /// A COUNT rather than a flag, because two of these can overlap (two attachment chips, each with its
    /// own alert state) and a flag would be cleared by whichever dismissed first. Clamped at zero so an
    /// unbalanced dismiss cannot wedge the menus off permanently, which is the failure this would be
    /// most likely to cause.
    ///
    /// Still a hand-maintained list in spirit: a new view-owned modal must call these or it is invisible
    /// here. Reading `NSApp.keyWindow?.attachedSheet` instead would catch every one automatically, and
    /// was NOT done, because whether that re-evaluates at accelerator time is an AppKit timing claim
    /// this project has twice been burned assuming (GRE-440's probe apps).
    private var viewModalCount = 0
    /// Which message's raw source is on screen (GRE-476), DERIVED from the pane's contents for exactly
    /// the reason `draftPendingTrash` is: `ConversationView` renders only while the pane has messages,
    /// so a mode switch, a thread deleted in Gmail web, or any sync tick that empties the pane tears
    /// the host view down with the sheet up. As `@State` plus a balancing `onChange` that then never
    /// fires, the modal count stayed above zero for the rest of the session and silently disabled New
    /// Message, Search, Go to Folder, every ⌘1…⌘9 and the whole Message menu, with nothing on screen
    /// to cancel. Reading it through the pane means a request whose message is no longer displayed is
    /// not pending (whole-branch review, finding 3; the same defect as GRE-481 lesson 5).
    public var rawSourceMessageID: MessageRef? {
        guard let ref = storedRawSourceMessageID,
              reading.messages.contains(where: { $0.id == ref.id }) else { return nil }
        return ref
    }
    private var storedRawSourceMessageID: MessageRef?

    /// `accountId` (GRE-205 bare-id scoping, final review): the fetch behind the sheet must run against
    /// THIS message's own account, not the migrated account's, so a colliding id cannot show or attach
    /// the other account's message.
    public func requestRawSource(messageID: String, accountId: String) {
        storedRawSourceMessageID = MessageRef(accountId: accountId, id: messageID)
    }
    public func dismissRawSource() { storedRawSourceMessageID = nil }

    public func viewDidPresentModal() { viewModalCount += 1 }
    public func viewDidDismissModal() { viewModalCount = max(0, viewModalCount - 1) }

    /// View > Expand/Collapse All Conversations (GRE-448 §7.5). With threading off the pane shows one
    /// message, which has nothing to expand.
    public var canExpandAllConversations: Bool { listMode == .conversations && !reading.messages.isEmpty }

    /// Runs whichever spam command the surface CAPTIONED. The direction is decided by the value the
    /// menu was built from, never re-read here, so a click always does what its label said.
    /// The same four commands over the SELECTION (GRE-194). The surfaces that act on what is selected
    /// call these; the row context menu keeps the single-target ones above, because a right-click acts
    /// on the row under the cursor and not on the selection.
    ///
    /// The direction still arrives from the value the surface CAPTIONED and is never re-read, which is
    /// what stops a toolbar rendered before a background sync from trashing what it offered to restore.
    func perform(_ spam: SpamAction) async { await perform(spam, on: orderedSelection) }

    func perform(_ spam: SpamAction, on targets: [MailTarget]) async {
        guard !targets.isEmpty else { return }
        // ONE pass, like every other bulk verb. The first cut of this looped `moveToSpam(t)`, which is
        // exactly the loop `applyStoreChange`'s own doc says must not happen: `pendingUndo` is one
        // slot, so ⌘Z after reporting five conversations brought back one and the other four stayed in
        // Spam, with the status line and the Edit menu both claiming otherwise. Gmail empties Spam
        // after thirty days, so that was a recoverable-window hazard and not a cosmetic one (review I1).
        let report = spam == .report
        await mutate(targets,
                     add: report ? ["SPAM"] : ["INBOX"],
                     remove: report ? ["INBOX"] : ["SPAM"],
                     clearReadingIfSelected: true,
                     status: BulkTriage.status(report ? "Reported" : "Moved", report ? "as spam" : "to Inbox",
                                               count: targets.count, mode: list.mode),
                     undoName: report ? "Report Spam" : "Not Spam")
    }

    func perform(_ trashAction: TrashAction) async { await perform(trashAction, on: orderedSelection) }

    func perform(_ trashAction: TrashAction, on targets: [MailTarget]) async {
        switch trashAction {
        case .trash: await trash(targets)
        case .putBack: await untrash(targets)
        }
    }

    func perform(_ readAction: ReadAction) async { await markSelection(read: readAction.marksRead) }
    func perform(_ starAction: StarAction) async { await setSelectionStarred(starAction.starsThem) }

    func perform(_ spam: SpamAction, on target: MailTarget) async {
        switch spam {
        case .report: await moveToSpam(target)
        case .notSpam: await notSpam(target)
        }
    }

    /// The one dispatch point for the trash pair (GRE-481). Put Back is the store's `untrash`: it
    /// removes TRASH and, for anything but a draft, ADDS INBOX, because Gmail's `untrash` endpoint does
    /// not restore INBOX and the trash took it away (`MailStore.untrash(messageID:accountId:)`). A
    /// draft gets no INBOX and goes back to Drafts. Mail archived before it was trashed also lands in
    /// the Inbox, since the store cannot know where it came from; only an UNDO restores exactly what
    /// the trash took (`TriageUndo.Action.untrash`).
    func perform(_ trashAction: TrashAction, on target: MailTarget) async {
        switch trashAction {
        case .trash: await trash(target)
        case .putBack: await untrash(target)
        }
    }

    /// In-flight guard keys for TOGGLE triage only (GRE-267), one per `(thread, toggle kind)`. A toggle
    /// reads its current direction (star/read) from `list.rows` at call time, so a rapid second identical
    /// toggle would read the pre-mutation state and fire a stale, conflicting change; the second is
    /// dropped. Keyed per kind so a star toggle and a read toggle never block each other, and per toggle
    /// so an ABSOLUTE op (archive/trash/move/mark-read) is never guarded — those don't read toggle state
    /// and must still apply while a toggle (or mark-read-on-open) on the same thread is flushing.
    /// `@MainActor` makes the contains-then-insert atomic (no `await` between them).
    /// Serializes the network flush so at most one runs at a time. `MutationFlusher` needs no
    /// claim-guard for REPEATS of one operation, since label ops are idempotent — but two mutations
    /// touching the same label in OPPOSITE directions are not covered by that reasoning. Unchained, a
    /// second flush can snapshot a mutation the first has sent but not yet deleted, re-send it, and have
    /// it land AFTER the opposing one, leaving Gmail starred while the store says unstarred. GRE-290's
    /// authoritative ingest then pushes that back as the star spontaneously reappearing.
    private var flushChain: Task<FlushOutcome, Never> = Task { FlushOutcome() }

    /// Transient "what just happened" line shown in the sidebar footer. A triage action moves a thread
    /// out of the current list, which otherwise just vanishes with no confirmation.
    public private(set) var statusMessage: String?
    /// An optional button on that line, which today means only Undo Send. The bar is otherwise
    /// deliberately non-interactive, so this is also what decides whether it hit-tests at all.
    public private(set) var statusAction: StatusAction?

    /// What the status bar says: the freshest message, the line belonging to a button that has
    /// outlived it, or -- lowest priority -- an ongoing account failure (GRE-205, task 11).
    ///
    /// Here rather than in the view because the two have separate lifetimes — an undo window is five
    /// to thirty seconds, a triage confirmation is 1.2 — and a view that read only `statusMessage`
    /// went blank with the Undo still live, hiding it for the rest of its window. A rule that lives
    /// only in a view body is invisible to the suite, which is how that shipped once already.
    ///
    /// The sync-failure fallback is deliberately last and deliberately NOT timed: it is not a blip to
    /// confirm and let fade, it is a condition that is still true, so it stays on screen for exactly as
    /// long as `syncFailures` is non-empty and steps aside the instant something more specific (an
    /// archive confirming, an Undo Send offer) needs the line. It reuses the transient bar's own two
    /// homes rather than adding a third surface.
    public var statusLine: String? {
        statusMessage ?? statusAction?.message ?? SyncFailureStatus.message(for: syncFailures)
    }

    /// The status bar's button. An OFFERED action comes first (Undo Send; Cancel while a sign-in is
    /// waiting on the browser), exactly as before. Otherwise, while the line on screen IS the
    /// sync-failure line and it says an account's sign-in expired, Sign In for that account
    /// (founder, 2026-09-29).
    ///
    /// DERIVED from `syncFailures`, like the line it belongs to, rather than offered and withdrawn:
    /// it is a condition that stays true until a sync proves otherwise, so it exists exactly while the
    /// failure does and nothing has to remember to take it away. It never appears beside a transient
    /// message, where it would read as acting on that message.
    public var statusButton: StatusAction? {
        if let statusAction {
            // The Undo for an action that took mail away sits only beside its own line: the action's
            // confirmation, or its "Archived" once that clears. Beside any other line (a failure,
            // another action) it read as acting on that line (review L5, 2026-11-11). ⌘Z still works.
            if triageUndoOffer != nil, let shown = statusMessage, shown != triageUndoLine { return nil }
            return statusAction
        }
        guard statusMessage == nil, signInAgainTask == nil,
              let failure = SyncFailureStatus.signInFailure(in: syncFailures),
              let accountID = failure.accountId,
              let line = SyncFailureStatus.message(for: syncFailures) else { return nil }
        return StatusAction(title: line, message: line, isLine: true) { [weak self] in
            Task { await self?.signInAgain(accountID: accountID) }
        }
    }

    /// The sign-in-again in flight, held so Cancel can cancel it and a second press is ignored.
    /// Ownership, not the error type, decides who writes state afterwards: the rule
    /// `AccountsSettingsModel.add` follows, because a cancelled OAuth wait surfaces as
    /// `OAuthError.canceled` or `CancellationError` depending purely on scheduling.
    private(set) var signInAgainTask: Task<Void, Error>?
    /// The sign-in's Cancel button, so finishing removes that button and never Undo Send's (review L4).
    private var signInOffer: UUID?

    /// Sign in again to an account whose Google sign-in expired, keeping all of its mail (founder,
    /// 2026-09-29). While the browser is open the line says so, with Cancel. On success the stale
    /// failure goes at once and a sync runs; on failure the reason shows (a different mailbox picked in
    /// Google's chooser names both addresses) and the account still reads as needing sign-in.
    public func signInAgain(accountID: String) async {
        guard signInAgainTask == nil else { return }
        let label = syncFailures.first { $0.accountId == accountID }?.accountLabel ?? "your account"
        let task = Task { [accounts] in try await accounts.reauthorize(id: accountID) }
        signInAgainTask = task
        signInOffer = offerStatusAction(StatusAction(title: "Cancel", message: "Finish signing in to \(label) in your browser.") {
            [weak self] in self?.cancelSignInAgain()
        })
        do {
            try await task.value
            guard signInAgainTask == task else { return }
            signInAgainTask = nil
            withdrawStatusAction(signInOffer)
            showStatus("Signed in to \(label).")
            pushHandoff.accountsChanged()   // as Settings > Sign In Again does (review 2026-12-18, 5 #1)
            await accountSignedInAgain(accountID)
        } catch {
            guard signInAgainTask == task else { return }   // Cancel, or a newer attempt, owns it
            signInAgainTask = nil
            withdrawStatusAction(signInOffer)
            showStatus(error.localizedDescription, duration: revertStatusDuration)
        }
    }

    /// Cancel from the status bar while a sign-in waits on the browser. Nothing changes: the account
    /// still needs signing in, and its Sign In button returns.
    public func cancelSignInAgain() {
        signInAgainTask?.cancel()
        signInAgainTask = nil
        withdrawStatusAction(signInOffer)
    }

    /// An account was just signed in again, from the status bar or from Settings > Accounts: its
    /// failures are stale, so they go at once, and a sync proves it (or brings back one still true).
    public func accountSignedInAgain(_ accountID: String) async {
        clearSyncFailures(forAccount: accountID)
        // Its contacts were skipped while the sign-in was expired (GRE-381).
        contactsLoop?.wake()
        await syncNow(reconcilingLabels: true)
    }

    /// Drop one account's failures from every source, once something has just made them stale (a
    /// completed sign-in). The next sync reports afresh, so a failure that is still true comes back.
    private func clearSyncFailures(forAccount accountID: String) {
        deltaFailures.removeAll { $0.accountId == accountID }
        reconcileFailures.removeAll { $0.accountId == accountID }
        flushFailures.removeAll { $0.accountId == accountID }
        outboxFailures.removeAll { $0.accountId == accountID }
        searchFailures.removeAll { $0.accountId == accountID }
        recomputeSyncFailures()
    }
    /// `private(set)` so tests can await the fade rather than sleeping.
    private(set) var statusClearTask: Task<Void, Never>?
    private let statusDuration: Duration
    /// A reverted change gets longer than the 1.2s an ordinary confirmation gets (GRE-415).
    ///
    /// The two lines are not the same kind of message. "Archived" confirms something the user watched
    /// happen and can be missed at no cost; "Couldn't archive. Undone." is the only account they will
    /// ever get of why the thread came back, and GRE-414 already recorded 1.2s as too short to react
    /// to. Still transient rather than sticky: the mail is back where it was, so there is nothing to
    /// act on and nothing to dismiss.
    let revertStatusDuration: Duration

    public init(store: MailStore, flush: any MutationFlushing = NoFlush(), sync: any MailSyncing = NoSync(),
                backfill: any Backfilling = NoBackfill(),
                contacts: any ContactsRefreshing = NoContactsRefresh(),
                outbox: any Outboxing = NoOutbox(), bodyFetch: any BodyFetching = NoBodyFetch(),
                search: any Searching = NoSearch(),
                notifications: any Notifying = NoNotifications(),
                labels: any LabelManaging = NoLabelManaging(),
                accounts: any AccountManaging = NoAccountManagement(),
                filters: any FilterManaging = NoFilterManaging(),
                statusDuration: Duration = .milliseconds(1200),
                revertStatusDuration: Duration = .seconds(5),
                scopeDefaults: ScopeDefaults = .standard,
                notificationDefaults: NotificationDefaults = .standard,
                focusPauseDefaults: FocusPauseDefaults = .standard,
                focusAccountDirectory: FocusAccountDirectory = .standard,
                // GRE-208. Nil builds a private in-memory one, so no test writes the app's defaults;
                // `SessionModel` passes `AccountColors.shared`, which Settings also holds.
                accountColors: AccountColors? = nil,
                // GRE-582: where the keyboard preset is seeded from. Only tests pass another (their own
                // suite); the app reads the defaults `@AppStorage` writes.
                presetDefaults: UserDefaults = .standard,
                // GRE-655 final review: where Settings > Undo Send is read from when the coordinator is
                // made, so a scripted send before RootView's `.task` is held for the user's delay. Only
                // tests pass another (their own suite); the app reads the defaults `@AppStorage` writes.
                undoSendDefaults: UserDefaults = .standard,
                markReadDelay: Duration? = nil,
                // GRE-205 fix round 1: a first-run sync's own failures, since `SessionModel` builds
                // this AFTER that sync returns and has nowhere else to hand them off to. Defaulted so
                // every other caller (previews, every existing test) is unaffected.
                initialSyncFailures: [AccountSyncFailure] = [],
                now: @escaping @Sendable () -> Date = Date.init,
                // GRE-574. Defaulted to sending and opening nothing, so no test can reach the network
                // or a browser by forgetting them; `SessionModel` passes the live ones.
                oneClick: any OneClickUnsubscribing = NoOneClickUnsubscribe(),
                openURL: @escaping @MainActor (URL) -> Bool = { _ in false },
                // GRE-284 step 3: the notification extension's side. Defaulted to handing nothing over,
                // so no test or preview touches the keychain; `SessionModel` passes the live one.
                pushHandoff: PushHandoff = .none,
                // GRE-784: opened mail ranks higher in Spotlight. Defaulted to recording nothing, so no
                // test writes the real index; `SessionModel` passes the app's indexer.
                spotlightUsage: any SpotlightUsageRecording = NoSpotlightUsage()) {
        self.pushHandoff = pushHandoff
        self.spotlightUsage = spotlightUsage
        self.search = search
        self.notifications = notifications
        self.labels = labels
        self.accounts = accounts
        self.filters = filters
        self.scopeDefaults = scopeDefaults
        self.notificationDefaults = notificationDefaults
        self.focusPauseDefaults = focusPauseDefaults
        self.focusAccountDirectory = focusAccountDirectory
        self.accountColors = accountColors ?? AccountColors(defaults: .transient())
        self.keyboardPreset = KeyboardPreset.stored(in: presetDefaults)
        self.undoSendSeconds = UndoSendDelay.stored(in: undoSendDefaults)
        self.markReadDelay = markReadDelay
        self.now = now
        self.newMailWatermark = now()
        self.store = store
        self.statusDuration = statusDuration
        self.revertStatusDuration = revertStatusDuration
        self.flush = flush
        self.sync = sync
        self.backfill = backfill
        self.contacts = contacts
        self.outbox = outbox
        self.bodyFetch = bodyFetch
        self.oneClick = oneClick
        self.openURL = openURL
        self.deltaFailures = initialSyncFailures
        self.syncFailures = initialSyncFailures
        self.sidebar = SidebarModel(store: store)
        self.list = MailListModel(store: store)
        self.reading = ReadingPaneModel(store: store)
        self.outboxList = OutboxModel(outbox: outbox)
        // Canonicalises the seed (dedup + order) through the same path every later change goes
        // through, now that every stored property is initialised and `self` can be used.
        recomputeSyncFailures()
        // The sidebar's Outbox count follows the pane's actions at once, through the same reload
        // every other sidebar change takes (live, 2026-12-21: it lagged a Discard by up to 20 s).
        outboxList.onChange = { [weak self] in await self?.loadSidebar() }
    }

    /// The union of the five failure slots, deduplicated by account id, and the ONE place that writes
    /// `syncFailures` (GRE-205).
    ///
    /// Each slot is a COMPLETE report every time its operation runs (`AccountFanOut` always walks
    /// every known account), so a slot is REPLACED wholesale by its own latest report; that replacement
    /// is what clears a resolved failure. This function only ever COMBINES the five already-current
    /// slots; it never itself decides that an account is fine, which is what a "merge new entries onto
    /// the old array" version of this would have done, reproducing the exact defect GRE-205 already
    /// found: a later CLEAN report has nothing to overwrite an old bad one with, so it never clears.
    ///
    /// The slots stay separate rather than folding into one shared array so that a good run of ONE
    /// operation cannot erase what a DIFFERENT operation is still reporting: an account whose delta is
    /// healthy but whose flush is failing must show the flush's story, not nothing, and vice versa.
    /// A later slot wins on a same-account collision, which only matters when two operations disagree
    /// about the same account in the same round; the union is sorted for a deterministic reading order.
    private func recomputeSyncFailures() {
        var byAccount: [String?: AccountSyncFailure] = [:]
        for failure in deltaFailures + reconcileFailures + flushFailures + outboxFailures + searchFailures {
            byAccount[failure.accountId] = failure
        }
        syncFailures = byAccount.values.sorted {
            ($0.accountId ?? "", $0.message) < ($1.accountId ?? "", $1.message)
        }
    }

    private let notifications: any Notifying
    /// Gmail's filters, for Block and Unblock (GRE-577). The same seam Settings > Filters uses.
    let filters: any FilterManaging
    /// Which senders each account blocks, derived from its Gmail filters: a caption cache only
    /// (GRE-577, see `BlockedSenders`).
    let blocked = BlockedSenders()
    /// The Block confirmation, while it is up (GRE-577). Joins `isModalPresented`.
    public internal(set) var blockPending: BlockRequest?
    let now: @Sendable () -> Date

    /// Mail newer than this announces itself (GRE-385).
    ///
    /// Seeded to the moment the coordinator is built, which is the decision that makes this feature
    /// liveable rather than hostile. A nil or persisted watermark would treat every message already
    /// waiting as news: this account carries 108 unread, so a first launch would post 108 banners.
    /// The semantics are deliberately "mail that arrived while you were running", which is exactly
    /// the half of GRE-385 that works without the relay.
    ///
    /// Moved forward past everything a sync reported, not to `now()`: a message ingested with a
    /// slightly older `internalDate` than the clock would otherwise be skipped by the next round.
    private var newMailWatermark: Date
    /// Each account's notification setting as the last sync saw it, and, for an account whose setting
    /// has CHANGED since, the moment it changed (review, 2026-09-30). The watermark above only moves
    /// on mail that was announced, so an account set to None held its whole day's arrivals behind it,
    /// and switching it to Inbox announced them all at once. Nothing older than the change notifies.
    private var lastNotificationSettings: [String: NotificationSetting] = [:]
    /// What the last full sync-tick refresh showed: the store's change generation and the calendar
    /// day it read before reloading. Nil until the first tick, which therefore always refreshes.
    private var shownGeneration: UInt64?
    private var shownDay: Date?
    private var shownFormats: String?
    /// Idle ticks skipped since the last full refresh. See `idleTicksBetweenSafetyRefreshes`.
    private var idleTicksSinceRefresh = 0
    /// A deselection released a carried row (see `selectedTargets`); cleared by every list reload.
    private var carriedRowReleased = false

    /// Every this-many otherwise idle ticks, `syncNow` refreshes anyway. About 5 minutes at the 15 s
    /// focused cadence, 20 at the 60 s background one. Before P5 every tick reloaded everything, which
    /// also repaired a sidebar or list read that had failed and been swallowed (`try?`, CLAUDE.md L3:
    /// a failed store read empties the list); this keeps that repair, at 1/20th of the cost.
    static let idleTicksBetweenSafetyRefreshes = 20

    /// Whether an idle tick must reload the list: any reason the list differs from what is shown. Pure,
    /// so each reason is testable without a clock or a store (GRE-571 added the code expiry).
    nonisolated static func listNeedsReload(generationChanged: Bool, dayChanged: Bool, formatsChanged: Bool,
                                            filterReleasesARow: Bool, carriedRowReleased: Bool,
                                            nextLoginCodeExpiry: Date?, now: Date) -> Bool {
        let codeExpired = nextLoginCodeExpiry.map { now >= $0 } ?? false
        return generationChanged || dayChanged || formatsChanged || filterReleasesARow
            || carriedRowReleased || codeExpired
    }

    /// What the list's date strings depend on besides the day: the locale's time and date patterns
    /// (which carry the 12/24-hour setting) and the time zone. Settable by tests.
    var dateFormatFingerprint: () -> String = {
        let locale = Locale.autoupdatingCurrent
        let pattern = DateFormatter.dateFormat(fromTemplate: "jmm yMMMd", options: 0, locale: locale) ?? ""
        return "\(locale.identifier)|\(pattern)|\(TimeZone.autoupdatingCurrent.identifier)"
    }
    private var notificationFloors: [String: Date] = [:]

    /// Per account, while its older mail is downloading (progressive sync, 2026-09-25). Read by the
    /// Accounts pane; empty once every account has completed.
    public private(set) var backfillProgress: [String: BackfillProgress] = [:]
    /// Accounts a finished delta has walked since launch (GRE-556). Before that, Settings > Accounts
    /// cannot know an account is up to date and says it is checking.
    public private(set) var syncedThisLaunch: Set<String> = []

    /// Runs until the calling task is cancelled. `RootView` owns that task.
    public func runBackfill() async {
        let loop = BackfillLoop(store: store, backfill: backfill) { [weak self] id, progress in
            self?.backfillProgress[id] = progress
        }
        backfillLoop = loop
        await loop.run()
    }

    /// Google contacts at launch and every six hours (GRE-381). Runs until the calling task is
    /// cancelled; `RootView` owns that task. An account whose sign-in expired is left alone: every
    /// call would fail until the user signs in again.
    public func runContacts(photos: ContactPhotos?) async {
        let loop = ContactsLoop(store: store, refresher: contacts, photos: photos,
                                signInExpired: { [weak self] id in
                                    self?.syncFailures.contains { $0.accountId == id && $0.needsSignIn } ?? false
                                })
        contactsLoop = loop
        await loop.run()
        if contactsLoop === loop { contactsLoop = nil }
    }

    /// An account was added or removed in Settings (GRE-381): a new one with Contacts on is
    /// refreshed now rather than at the next due time.
    public func accountsChangedForContacts() { contactsLoop?.wake() }

    /// The Contacts switch changed in Settings (GRE-381). False when no loop is running, so the
    /// caller reloads the photos itself.
    public func contactsSwitched(accountId: String, on: Bool) async -> Bool {
        guard let contactsLoop else { return false }
        await contactsLoop.contactsSwitched(accountId: accountId, on: on)
        return true
    }

    /// Load the first mailbox. Runs once per coordinator; a later call returns at once.
    ///
    /// Once, because it RESETS: it selects the first mailbox, which clears the selection, the pane and
    /// the search. It ran twice at every launch (`SessionModel.enterData`, then `RootView`'s `.task`),
    /// so a click made in the first second or two was wiped by the second run, which also repeated
    /// every read including a full unread count (overnight perf P5).
    ///
    /// The list comes BEFORE the unread counts, which are the costliest read in the app (one per
    /// account): `listReady` runs as soon as the first mailbox is listed, so the launch can show the
    /// window while the badges are still being counted. The sidebar's rows themselves are loaded
    /// first, because the first mailbox is read off them.
    ///
    /// Unlike `syncNow`, which keeps `reloadList()` its LAST await (the founder's 2026-09-23 rule: a
    /// suspension after the rows change let a new row render collapsed). That rule is about rows
    /// changing under a List already on screen. Here the rows are set BEFORE the window is shown:
    /// `listReady` sets `.ready` only once they are in, and the awaits that follow
    /// (`presentNextAccountSetup`, `refreshCounts`) run with the window up but change no rows.
    public func start(listReady: (@MainActor () -> Void)? = nil) async {
        guard !hasStarted else { return }
        hasStarted = true
        chosenScope = scopeDefaults.load()
        focusPause = focusPauseDefaults.load()
        await reloadAccounts()
        await loadSidebar()
        outboxFailures = await outbox.flush()   // drain any outbox survivors from a prior session
        recomputeSyncFailures()
        let first = sidebar.sections.first?.items.first
        if let first { await select(item: first) }
        listReady?()
        // GRE-384: the first sign-in lands here too, so this is where its Account Added sheet comes from.
        await presentNextAccountSetup()
        await refreshCounts()
        // GRE-635 fix round 1: the Focus filter may have written a new pause during the awaits above,
        // after this read the defaults but before the session was `.ready` to be told. Last, so every
        // suspension in `start` is covered; a write after this finds the session `.ready`.
        if focusPauseDefaults.load() != focusPause { await focusChanged() }
        warmMailboxes()
    }

    /// The big mailboxes read in the background after launch, on every wake and hourly, so their first
    /// visit is not a disk read (`MailListModel.warm`). Not the one on screen, which is already loaded. Low priority, and
    /// after `start`'s own work, so it never delays the first list.
    private func warmMailboxes() {
        let shown = selection
        let items: [SidebarItem] = [.systemLabel(id: "SENT", name: "Sent"), .systemLabel(id: "IMPORTANT", name: "Important"),
                                    .systemLabel(id: "STARRED", name: "Starred"), .systemLabel(id: "DRAFT", name: "Drafts"),
                                    .allMail].filter { $0 != shown }
        let accounts = scopedAccounts
        warming?.cancel()   // a wake during the last warm-up starts over rather than reading twice at once
        warming = Task(priority: .utility) { [list] in await list.warm(items, accounts: accounts) }
    }
    /// The warm-up repeats this often while the window is open (founder, 2026-12-05): a Mac that never
    /// sleeps (the mini) never wakes, and after a day running Sent read 663 ms off disk again.
    public static let rewarmInterval: Duration = .seconds(3600)
    /// Hourly warm-ups done, for tests.
    private(set) var rewarmCount = 0

    /// Warms the big mailboxes every `rewarmInterval` until `sleep` reports cancellation (`false`);
    /// `RootView` owns the task, so closing the window ends it. An hour that ends asleep is skipped,
    /// since waking warms anyway. `sleep` is injected for tests.
    public func runRewarm(sleep: @MainActor (Duration) async -> Bool = { d in (try? await Task.sleep(for: d)) != nil }) async {
        while await sleep(Self.rewarmInterval) {
            guard hasStarted, !syncIsAsleep else { continue }
            rewarmCount += 1
            warmMailboxes()
        }
    }

    /// The latest warm-up (launch, wake or hourly), for tests to wait on.
    private(set) var warming: Task<Int, Never>?

    /// Set by the first `start()`, which every later call then skips.
    private var hasStarted = false

    /// Re-read the account list and re-resolve the scope against it.
    ///
    /// Called at start, and again whenever an account is added or removed, because both change what
    /// `.all` means AND can invalidate a `.account(id)` scope.
    public func reloadAccounts() async {
        let read = try? await store.accounts()
        knownAccounts = read ?? []
        accountsRevision += 1
        accountColors.update(accounts: knownAccounts)
        // Only a read that worked: a failed one must not empty the list System Settings offers.
        if let read { focusAccountDirectory.save(read) }
        // Against the CHOSEN scope, not the shown one: during a Focus the shown scope is already
        // All, and a removed account's choice must still fall back and be saved (GRE-635 review 3).
        let resolved = MailboxScope.resolve(chosenScope, against: knownAccounts)
        if resolved != chosenScope { scopeDefaults.save(resolved) }
        chosenScope = resolved
        scope = MailboxScope.effective(resolved, known: knownAccounts, pause: focusPause)
        if let pending = pausedAccountPending, !knownAccounts.contains(where: { $0.id == pending.accountId }) {
            pausedAccountPending = nil
        }
        let previousAccounts = scopedAccounts
        scopedAccounts = MailboxScope.accountIDs(for: scope, known: knownAccounts, pause: focusPause)
        // An account added or removed under All Accounts is a scope change like `setScope`'s.
        if scopedAccounts != previousAccounts { list.resetPaging(carrying: listedSelection) }
        // A selected user label whose account just left (removed, or simply no longer known) is
        // handled here directly rather than by reloading the sidebar: see
        // `fallBackFromSelectedUserLabelIfItsAccountLeftScope`.
        fallBackFromSelectedUserLabelIfItsAccountLeftScope()
    }

    /// The badge a list row of this account draws at the end of its first line (GRE-208): its
    /// account's color and letter while the list shows more than one account, nil (no badge) with
    /// one. One dictionary lookup per row.
    public func rowAccountBadge(for accountId: String) -> AccountBadge? {
        scopedAccounts.count > 1 ? accountColors.badges[accountId] : nil
    }

    /// The person chose a scope. A paused account asks first (GRE-635): nothing changes until
    /// `confirmPausedAccount`, and `cancelPausedAccount` leaves everything as it was.
    public func setScope(_ newScope: MailboxScope) async {
        let resolved = MailboxScope.resolve(newScope, against: knownAccounts)
        if case .account(let id) = resolved, focusPause.hides(id) {
            pausedAccountPending = PausedAccountRequest(
                accountId: id, title: ScopePicker.title(for: resolved, known: knownAccounts), open: nil)
            return
        }
        guard resolved != chosenScope || resolved != scope else { return }
        chosenScope = resolved
        scopeDefaults.save(resolved)
        await applyScope()
    }

    /// The Focus changed (GRE-635). The Focus filter has already written `focusPauseDefaults`
    /// (`FocusPause.starting(paused:)` decides there whether overrides survive), so this only re-reads
    /// it and applies it. It never saves the scope: a Focus's move is not the person's choice.
    public func focusChanged() async {
        focusPause = focusPauseDefaults.load()
        if let pending = pausedAccountPending, !focusPause.hides(pending.accountId) { pausedAccountPending = nil }
        guard hasStarted else { return }
        await applyScope()
        // The notification floor is the moment the Focus changed, not the next sync tick: waiting for
        // the tick would silence mail that arrived between the two.
        noteNotificationSettings()
    }

    /// Show, on "Show it anyway?": the account stays paused (silent, out of All Accounts) but becomes
    /// choosable for the rest of this Focus, and is chosen. A message the question came from opens.
    ///
    /// Takes the request whole, as `confirmBlock` does: a dialog can clear `pausedAccountPending` on
    /// dismissal before its button's action runs. A request whose account no longer hides (the Focus
    /// changed while the alert was up) adds no override, so it cannot leave one for a later Focus, but
    /// the message it came from still opens, through the normal route.
    public func confirmPausedAccount(_ request: PausedAccountRequest) async {
        if pausedAccountPending == request { pausedAccountPending = nil }
        guard focusPause.hides(request.accountId) else {
            if let open = request.open {
                await openFromNotification(messageID: open.id, accountId: open.accountId)
            }
            return
        }
        focusPause.overridden.insert(request.accountId)
        focusPauseDefaults.save(focusPause)
        await setScope(.account(request.accountId))
        if let open = request.open {
            await openFromNotification(messageID: open.id, accountId: open.accountId)
        }
    }

    public func cancelPausedAccount() { pausedAccountPending = nil }

    /// Show Anyway, for when every account is paused: everything shows until the Focus ends.
    public func showPausedAnyway() async {
        focusPause.showingAnyway = true
        focusPauseDefaults.save(focusPause)
        pausedAccountPending = nil
        await applyScope()
    }

    /// Recompute the shown scope from `chosenScope` and the pause, and when it changed, reload what a
    /// scope change reloads. The one place a scope change takes effect, for `setScope`, a Focus,
    /// an override and Show Anyway alike.
    private func applyScope() async {
        let effective = MailboxScope.effective(chosenScope, known: knownAccounts, pause: focusPause)
        let accounts = MailboxScope.accountIDs(for: effective, known: knownAccounts, pause: focusPause)
        guard effective != scope || accounts != scopedAccounts else { return }
        scope = effective
        scopedAccounts = accounts
        // A different set of mail, so its first page. Here, before the first await, so a load-more
        // triggered by the outgoing rows during `refreshBadges` finds nothing to claim. The row being
        // read is carried, so it stays listed even if it lay past page 1 (review I3).
        list.resetPaging(carrying: listedSelection)
        // The sidebar, its badges and the thread list all reload HERE: without it, changing scope
        // leaves them showing the previous scope's mail while everything else on screen has moved
        // on. `refreshBadges` already reloads the sidebar (it is the one place that does), so this
        // does not ALSO call `sidebar.load` directly.
        await refreshBadges()
        // GRE-384: the new scope may not include any account that splits out the selected tab.
        if await leaveVanishedCategory() { return }
        // A search in progress is RE-RUN here rather than merely re-filtered (GRE-205 fix wave I2).
        // `reloadList()`'s `isSearching` branch narrows `searchResultMessages` -- refs matched
        // against the OLD scope -- to the new one, which can only ever SHRINK them: widening the
        // scope could never surface a hit from the newly-included account, so choosing All Accounts
        // would show the previous narrower query's results under a heading now promising every
        // account. Re-running is chosen over DROPPING the search (clearing it back to the mailbox
        // view): the user still has a live question on screen, and the scope control is an incidental
        // change, not Escape or picking a different mailbox, so silently abandoning it would be the
        // bigger surprise. This is the same call `searchScope`'s own `didSet` makes for the identical
        // reason. `runSearch` directly, not `searchAsYouType`: that helper's 2-character floor exists
        // to stop an in-progress KEYSTROKE from querying too early, and has nothing to say about
        // re-running a search already submitted, short query included.
        if isSearching, !searchQuery.isEmpty {
            await runSearch(searchQuery, localOnly: true)
        } else {
            await reloadList()
        }
        // The Outbox pane too, now that `entries(accounts:)` is scoped (GRE-205 fix wave I1): without
        // this a scope change while viewing it would leave the pane showing the PREVIOUS scope's
        // queue, disagreeing with the badge that just moved above it.
        if selection == .outbox { await outboxList.load(accounts: scopedAccounts) }
        // Keep the user's place unless the scope genuinely excludes what they are reading. A blanket
        // `reading.clear()` here would throw away the conversation every time someone narrowed TO the
        // account they were already in, which is the commonest use of this control.
        if let open = reading.accountID, !scopedAccounts.contains(open) {
            selectedTargets = []
            reading.clear()
        }
    }

    /// Settings changed the accounts: added, removed, renamed, or a Categorized Inbox switched or
    /// retabbed (GRE-384). Everything the mailbox draws from the account table reloads: the account
    /// list and scope, the sidebar (its tab rows and its Inbox badge), and the list.
    ///
    /// Never PRESENTS the Account Added sheet. The Settings pane presents its own after an add, and a
    /// second presenter here would put the same sheet on two windows at once (spec 3.6).
    /// Throw away one account's local copy of its mail and download it again (founder, 2026-09-29).
    ///
    /// **Sync is held off for the whole store write**, and that is the point of routing this through
    /// the coordinator rather than calling the store from Settings. A delta that finished AFTER the
    /// delete would write its cursor back over an empty cache, and an account with a cursor is never
    /// offered Phase 1 again: its mail would stay missing. So this waits for a sync in flight to end
    /// (bounded), then holds `isSyncing` itself, so every `syncNow` in the meantime is the ordinary
    /// coalesced no-op. The check and the claim have no suspension between them, which on the main
    /// actor makes them one step.
    ///
    /// Then anything on screen from that account is cleared, the lists reload (empty for it), and one
    /// sync starts, which runs Phase 1 for the account because it no longer has a cursor
    /// (`MailStore.accountsMissingSyncState`); the backfill follows as for a new account.
    ///
    /// A backfill pass already running for the account may still write some older mail after the
    /// delete. That is real Gmail mail and harmless: Phase 1 and the next backfill pass cover it.
    public func resetLocalCopy(accountId: String) async -> LocalCopyResetOutcome {
        var waited = 0
        while isSyncing {
            guard waited < 1_200 else { return .failed("Farnsworth is still syncing. Try again in a moment.") }
            try? await Task.sleep(for: resetSyncPoll)
            waited += 1
        }
        // An account that cannot download again must not be emptied (review, 2026-09-30): the
        // follow-up Phase 1 would fail, and the user would be left looking at no mail at all. Judged on
        // a FRESH sync's delta for this account (review, 2026-10-02): the union of failure reports can
        // be stale both ways (a search failure outlives the outage it recorded; a connection lost since
        // the last 15 s tick reads clean). An expired sign-in shows up in that delta too.
        await syncNow(reconcilingLabels: false)
        if let failure = deltaFailures.first(where: { $0.accountId == accountId }) {
            return failure.needsSignIn ? .needsSignIn : .cannotReachGmail(failure.message)
        }
        // No suspension between the sync returning and this claim: on the main actor, they are one step.
        isSyncing = true
        let outcome: LocalCopyResetOutcome
        do {
            try await store.resetLocalCopy(accountId: accountId)
            outcome = .reset
        } catch let refusal as MailStore.LocalCopyHasUnsentChanges {
            outcome = refusal.failedSends > 0 ? .failedSends(refusal.failedSends) : .unsentChanges(refusal.count)
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        isSyncing = false
        guard outcome == .reset else { return outcome }

        selectedTargets = selectedTargets.filter { $0.accountId != accountId }
        if reading.target?.accountId == accountId { reading.clear() }
        backfillLoop?.forget(accountId)
        backfillProgress[accountId] = nil
        await accountSettingsChanged()
        await syncNow(reconcilingLabels: true)
        // Said as it is: the mail is gone from this Mac either way, and a download that failed (offline,
        // a Gmail error) is retried by the next sync, which is worth knowing rather than being told
        // it is "downloading".
        if let failure = syncFailures.first(where: { $0.accountId == accountId }) {
            return .downloadFailed(failure.message)
        }
        return .reset
    }

    public func accountSettingsChanged() async {
        await reloadAccounts()
        // A pending sheet for an account that no longer awaits setup has nothing left to configure:
        // the account is gone, or its setup was completed in Settings (final review M2), where
        // Continue on this stale sheet would overwrite the choices just made. Only a read that
        // SUCCEEDED may withdraw it; a failed one leaves the sheet up rather than guessing.
        if let pending = accountSetup, let waiting = try? await store.accountsAwaitingSetup(),
           accountSetup === pending, !waiting.contains(where: { $0.id == pending.accountID }) {
            accountSetup = nil
        }
        await refreshBadges()
        if await leaveVanishedCategory() { return }
        await reloadList()
        if selection == .outbox { await outboxList.load(accounts: scopedAccounts) }
    }

    /// A selected tab row can disappear: Settings turns the tab off, or the scope narrows to an
    /// account that does not split it out. The selection then moves to the Inbox, as `deleteLabel`
    /// does for a deleted label, rather than leaving a list for a row nobody can see. True when it
    /// moved (the list is then already reloaded by `select(item:)`).
    private func leaveVanishedCategory() async -> Bool {
        guard let current = selection, case .category = current,
              !sidebar.sections.contains(where: { $0.items.contains(current) }) else { return false }
        await select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        return true
    }

    public func select(item: SidebarItem) async {
        // Supersede any search still on the wire BEFORE anything else, including the outbox arm. The
        // generation was bumped only inside `runSearch`, so a request already in flight would land
        // afterwards and replace the mailbox the user just picked (review I-1).
        searchGeneration += 1
        // Leaving search is part of picking ANY sidebar item, including the Outbox. This used to sit
        // below the outbox arm's `return`, so selecting the Outbox kept search mode on — and since
        // RootView shows `OutboxListView` whenever the selection is `.outbox`, every later keystroke
        // built results nobody could see, and Enter paid for a Gmail round trip and an ingest to
        // render them into a hidden pane (review Minor 3).
        isSearching = false
        searchResultMessages = []
        searchTruncatedAt = nil
        searchGmailFailed = false
        // The FIELD too, not just the mode (GRE-436). Picking a mailbox is the user saying they are
        // done searching, and leaving the query in the box states something the list contradicts.
        searchQuery = ""
        searchActivity = .idle
        // Whatever is picked, the list starts again at its first page (both arms, so the Outbox
        // cannot leave a raised limit behind for the next mailbox).
        list.resetPaging()
        if case .outbox = item {
            selection = item
            selectedTargets = []
            reading.clear()
            await outboxList.load(accounts: scopedAccounts)
            return
        }
        selection = item
        // A `.userLabel` row can be STALE (label-polish item 3): the sidebar only redraws on its own
        // reload, so a row whose account just left the scope stays visible and clickable until then.
        // The same rule a reload already applies (`fallBackFromSelectedUserLabelIfItsAccountLeftScope`)
        // applies here too, reusing it rather than a second copy of the `scopedAccounts` check: it
        // reads `selection` (just assigned above) and corrects it to the Inbox when the label's
        // account is gone, which is why `selection` -- not `item` -- is what gets loaded below.
        fallBackFromSelectedUserLabelIfItsAccountLeftScope()
        let resolved = selection ?? item
        selectedTargets = []
        reading.clear()
        await list.load(resolved, accounts: scopedAccounts)
    }

    /// Whether the current mailbox is Trash. Decides which half of a partially trashed thread the
    /// conversation shows (GRE-476). Search results are excluded for the same reason as Drafts below:
    /// `selection` is still the mailbox during a search, and a hit is not a Trash row.
    /// The label a Move takes rows out of: the user label being viewed (GRE-392), except during a
    /// search of All Mail, whose hits are not in that mailbox's view even though `selection` still
    /// names it (review 2-actions-undo #5, the rule `isTrashMailbox` follows). A search scoped to the
    /// label is that mailbox, so it keeps it.
    private var moveSourceLabelID: String? {
        if isSearching, !(searchScope == .currentMailbox && ScopedSearch.isAvailable(for: selection)) { return nil }
        return MoveDestinations.currentLabelID(selection)
    }

    private var isTrashMailbox: Bool {
        if isSearching { return false }
        if case .systemLabel(let id, _) = selection, id == "TRASH" { return true }
        return false
    }

    /// A deselect the List asked for, deferred one hop so an A->B move can cancel it (see
    /// `requestDeselectFromList`). `private(set)` so tests can await it.
    private(set) var deselectTask: Task<Void, Never>?

    /// Synchronous selection entry point for the List binding (GRE-397). Flips `selectedTarget` in the
    /// SAME runloop turn as the click, so the row's text colour changes together with the native selection
    /// background. Deferring the flip into the async content load lagged the text grey->white by a frame
    /// (the visible flicker). The caller then launches the async `loadOpened`.
    ///
    /// Every row selects, including a Drafts row (GRE-479). This used to return a Bool because a click
    /// in the Drafts mailbox routed to compose instead and there was nothing to load; that special case
    /// is gone, so a return value that can only ever be true is gone with it.
    public func selectFromList(_ target: MailTarget) { selectFromList([target]) }

    /// The WHOLE selection the List reports, which is what a ⌘-click or ⇧-click hands over (GRE-194).
    ///
    /// The pane is cleared for anything other than a single row, here rather than in the view, because
    /// it is part of what selecting means: with four rows selected there is no conversation to show,
    /// and leaving the last one rendered behind a toolbar that now acts on four is the GRE-380 shape.
    public func selectFromList(_ targets: Set<MailTarget>) {
        deselectTask?.cancel()   // a real selection cancels a pending (A->B transient) deselect
        selectedTargets = targets
        if targets.count != 1 { reading.clear() }
        if targets.count == 1, let only = targets.first {
            OpenProbe.shared.selected(only)
            // A row next to the open one was built ahead: show it NOW, in the same turn as its
            // highlight, so the window lays out once rather than twice (open probe, 2026-12-30). Every
            // caller opens the selection right after, and that open settles what this shows.
            reading.showPrebuilt(only, accounts: scopedAccounts, showingTrash: isTrashMailbox)
        }
    }

    /// Narrow the list to unread or starred mail (GRE-204).
    ///
    /// Sets the filter and reloads, exactly as `setListMode` does, so the current mailbox, a search's
    /// results and the Outbox all pass through the one assignment point in `MailListModel`.
    ///
    /// The selection is NOT cleared. A filter is a change of view, not of what you had picked, and
    /// `ListFilter.keeps` protects the selected row so switching to Unread while reading something you
    /// have just read does not empty the pane you are looking at.
    public func setListFilter(_ filter: ListFilter) async {
        guard filter != list.filter else { return }
        list.filter = filter
        list.resetPaging(carrying: listedSelection)   // the row being read stays (review I3)
        await reloadList()
    }

    /// The conversation a target belongs to, read off its row. No store read, because this runs inside
    /// the List binding, synchronously with the click, and in `setListMode` before the rows are replaced.
    private func conversationID(of target: MailTarget) -> String? {
        if let row = list.rows.first(where: { $0.id == target }) { return row.threadID }
        if case .thread(_, let id) = target { return id }
        return nil
    }

    /// The macOS List reports nil BOTH on a genuine deselect (a click into the empty list area) and
    /// transiently while MOVING selection A->B. Clearing immediately on the A->B nil blinks the highlight
    /// (why GRE-380 ignored nil), but ignoring nil entirely leaves a deselected row stuck showing its
    /// `onSelection` (white) text with no highlight behind it — a "disappeared", white-on-white card
    /// (founder-reported, only on the click-into-empty-space path). Resolve by DEFERRING the clear one
    /// scheduling hop: a selection arriving this turn (the A->B move) cancels it via `selectFromList`; a
    /// genuine deselect has no following selection, so the clear runs and the row reverts.
    /// The clear covers the reading pane as well as the row (founder call, 2026-09-09): Apple Mail
    /// returns the pane to "No message selected" on deselect, rather than leaving the last-opened
    /// conversation or message rendered behind a disabled toolbar. Both clears sit INSIDE the
    /// cancellation check, so an A->B move (which cancels) never blanks the pane between the two rows.
    public func requestDeselectFromList() {
        deselectTask?.cancel()
        deselectTask = Task { @MainActor [weak self] in
            await Task.yield()
            if !Task.isCancelled {
                self?.selectedTargets = []
                self?.reading.clear()
            }
        }
    }

    /// Switch between conversations and messages, keeping the user's place (GRE-448 §5.5). Reloads the
    /// list and the badges in the new mode, then moves the selection to the row that stands for it: a
    /// conversation's newest message, or a message's conversation. If nothing maps, the selection and the
    /// pane clear. During a search the stored results are re-derived by `reloadList()`; no new search runs.
    ///
    /// The pane is loaded for the mapped row but NOT marked read. Switching modes opens nothing new, so
    /// it must not write to Gmail.
    ///
    /// Nothing is awaited between the new rows landing and the selection moving. While the list shows
    /// new rows under a selection none of them match, the macOS List can write nil, and that deselect
    /// clears the selection and the pane one hop later (final review, I1). So the conversation is read
    /// before the reloads, and a deselect still pending when the selection moves is cancelled: the switch
    /// caused it, not the user.
    public func setListMode(_ mode: ListMode) async {
        guard mode != listMode else { return }
        // A MULTI-selection cannot be mapped: `selectedTarget` is nil for one, so every branch below
        // reads "nothing was selected" and returns having left `selectedTargets` holding thread
        // targets while the list now shows messages. `canTriage` stayed true, `orderedSelection`
        // returned them as unlisted, and ⌘⌫ trashed whole conversations while the visible rows were
        // individual messages — with the pane calling them "3 messages" (review I2).
        //
        // Cleared rather than mapped: three conversations become three DIFFERENT message rows, and
        // silently reinterpreting what the user selected is worse than asking them to select again.
        if selectedTargets.count > 1 {
            deselectTask?.cancel()
            selectedTargets = []
            reading.clear()
        }
        let previous = selectedTarget
        // Off the rows about to be replaced, with no store read.
        var threadID = previous.flatMap { conversationID(of: $0) }
        listMode = mode
        list.mode = mode
        list.resetPaging()
        sidebar.mode = mode
        // Only a message whose row left the list since its last reload has no row to read, so it asks the
        // store. Here rather than after the reloads, so this await also comes before the new rows land.
        if threadID == nil, case .message(let account, let messageID)? = previous {
            threadID = (try? await store.message(id: messageID, accountId: account))?.threadId
        }
        // The first page of the new mode may not reach the mail being read (review I2), so the target it
        // maps to is worked out NOW, by id, and carried: the reload lists it even past page 1, and the
        // row-based mapping below then finds it. Only while that selection still stands.
        if let previous, let threadID, let sel = selection,
           let carried = await list.target(for: previous, threadID: threadID, in: sel, mode: mode),
           selectedTarget == previous {
            list.carried = [carried]
        }
        await refreshBadges()
        await reloadList()
        // A click that landed during the lookup or the reloads is the user's newer choice; leave it alone.
        guard let previous, selectedTarget == previous else { return }
        // Rows are newest first, so in message mode a conversation's first row is its newest message, and
        // in conversation mode its one row is the conversation. Matched on account as well as thread id:
        // two accounts can hold the same thread id, and a bare-id match would pick whichever account's
        // row sorted first (final review, bare-id-scoping).
        let account = previous.accountId
        let mapped = threadID.flatMap { id in list.rows.first { $0.threadID == id && $0.accountId == account }?.id }
        deselectTask?.cancel()
        guard let mapped else {
            selectedTargets = []
            reading.clear()
            return
        }
        selectedTargets = [mapped]
        // The open flow without its mark-read step, which is the one part a mode switch must not run.
        // A DELAYED mark still waiting for the previous row moves to the mapped one (review,
        // 2026-09-30): it is the same mail, still open, and dropping the timer left it unread for good.
        let delayedMarkWaiting = pendingMarkReadTarget == previous
        // A read held behind the trial panel follows the same mail to its mapped row, for the same reason.
        if heldMarkReadTarget == previous { heldMarkReadTarget = mapped }
        _ = await openInPane(mapped)
        if delayedMarkWaiting, selectedTarget == mapped { armDelayedMarkRead(mapped) }
    }

    /// Async content load for an opened conversation or message: fetch bodies missing locally (GRE-377),
    /// render the reading pane, then mark-read-on-open (GRE-274). Split from the synchronous selection
    /// above so the row colour flips immediately; call only after `selectFromList` has selected the target.
    /// Where an opened target is reported to Spotlight (GRE-784).
    private let spotlightUsage: any SpotlightUsageRecording
    /// The last such report, so a test can wait for it; the reading pane never waits on Spotlight.
    private(set) var lastSpotlightUsage: Task<Void, Never>?

    public func loadOpened(_ target: MailTarget) async {
        OpenProbe.shared.step("task", target)   // timing only, off unless asked for (`OpenProbe`)
        // Whatever was waiting to mark the PREVIOUS message read is moot: it was left before its time.
        pendingMarkRead?.cancel()
        pendingMarkRead = nil
        pendingMarkReadTarget = nil
        heldMarkReadTarget = nil
        // The neighbours' bodies are fetched once the pane shows this one, not before (open probe,
        // 2026-12-30): started first, their store reads queued ahead of the open's own. The previous
        // open's prefetch stops now, whether or not this one gets as far as showing.
        bodyPrefetch?.cancel()
        bodyPrefetch = nil
        guard await openInPane(target, whenShown: { [weak self] in self?.prefetchNeighbours(of: target) })
        else { return }
        // GRE-784: Spotlight ranks by use. Off the main path: the pane never waits on Spotlight.
        let usage = spotlightUsage
        lastSpotlightUsage = Task.detached(priority: .utility) { await usage.opened(target) }
        if readingPaneCovered {
            heldMarkReadTarget = target
            return
        }
        await applyMarkReadSetting(target)
    }

    /// The trial panel started or stopped covering the reading pane. Closing it reads the conversation that
    /// was opened behind it, as opening would have, if that conversation is still the one open.
    public func readingPaneCoverChanged(_ covered: Bool) async {
        readingPaneCovered = covered
        guard !covered, let held = heldMarkReadTarget else { return }
        heldMarkReadTarget = nil
        guard selectedTarget == held else { return }
        await applyMarkReadSetting(held)
    }

    /// Mark-read-on-open (Gmail default): opening a conversation clears its unread state, which then reflects
    /// in the list row + sidebar badge and flushes to Gmail. Skips already-read rows so re-selecting doesn't
    /// churn a mutation.
    private func applyMarkReadSetting(_ target: MailTarget) async {
        guard list.rows.first(where: { $0.id == target })?.isUnread == true else { return }
        switch markReadSetting {
        case .immediately:
            await markReadOnOpen(target)
        case .manually:
            return
        case .afterOneSecond, .afterTwoSeconds:
            armDelayedMarkRead(target)
        }
    }

    /// Reads `target` once it has stayed open for `markReadWait`, cancelling any timer already set:
    /// two overlapping opens of slow conversations each got here, and the first timer was left
    /// running with nothing to cancel it (review, 2026-09-30).
    private func armDelayedMarkRead(_ target: MailTarget) {
        pendingMarkRead?.cancel()
        pendingMarkReadTarget = target
        // Read only if it is STILL the one open when the time is up: a deselect cancels nothing
        // (it does not come through here), so the check after the sleep is what covers it.
        pendingMarkRead = Task { [weak self, wait = markReadWait] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            if self.pendingMarkReadTarget == target { self.pendingMarkReadTarget = nil }
            guard self.selectedTarget == target else { return }
            await self.markReadOnOpen(target)
        }
    }

    /// Shows `target` in the reading pane and fetches whatever bodies it lacks (GRE-377). Returns whether
    /// `target` is still the selection once its bodies are in. Shared by `loadOpened`, which then marks
    /// it read, and `setListMode`, which must not.
    ///
    /// **The pane shows the conversation FIRST, then fetches** (founder, 2026-09-29). It used to fetch
    /// first and load after, so for as long as Gmail took the pane went on showing the PREVIOUS email
    /// under the new selection: 9 seconds on one message, which read as the app stalling. Now the
    /// conversation is on screen at once from the store, headers and everything cached, a body not
    /// stored yet says it is loading, and `fillBodies` renders each in place when its fetch lands. When
    /// nothing needs fetching, which is most opens, this is one load as before.
    /// `whenShown` runs once the pane holds `target`, before any Gmail fetch: what an open starts in the
    /// background waits until the conversation the user asked for is on screen.
    private func openInPane(_ target: MailTarget, whenShown: () -> Void = {}) async -> Bool {
        let openStart = ContinuousClock.now
        let where_ = selection.map(PerfTrace.kind) ?? "none"
        let plan = await bodiesToFetch(for: target)
        OpenProbe.shared.step("plan", target)
        // A deselect, or another row opened, during those local reads leaves the pane alone.
        guard selectedTarget == target else { return false }
        if reading.isShowingPrebuilt(target) {
            // Already on screen from the selection: catch it up in place rather than load it again,
            // which would re-seed what is open and reload every web view.
            fetchArrivedBodies(await reading.settlePrebuilt())
        } else {
            await reading.load(target, accounts: scopedAccounts, showingTrash: isTrashMailbox,
                               loadingBodies: plan.notStored)
        }
        let shown = ContinuousClock.now
        if OpenProbe.shared.enabled {
            // HTML, or a body still on its way, is drawn by a web view; plain text draws with the pane.
            let webBody = reading.messages.contains { m in
                guard reading.expanded.contains(m.id) else { return false }
                if case .plain = m.body { return false }
                return true
            }
            OpenProbe.shared.shown(target, kind: where_, messages: plan.messageCount,
                                   fetched: plan.toFetch.count, webBody: webBody)
        }
        whenShown()
        var fetchedAt = shown
        if !plan.toFetch.isEmpty, selectedTarget == target {
            await fetchBodies(plan.toFetch, accountId: target.accountId)
            fetchedAt = .now
            // The user can deselect, or open a different row, while the fetch is in flight. Then there
            // is nothing to fill: `fillBodies` also refuses a pane that has moved on, so the stale
            // bodies can never land on another conversation.
            guard selectedTarget == target else { return false }
            await reading.fillBodies(Set(plan.toFetch), for: target)
        }
        PerfTrace.log.notice("""
            open in \(where_, privacy: .public): \(plan.messageCount) messages, pane shown in \
            \(PerfTrace.ms(openStart, shown)) ms, \(plan.toFetch.count) bodies fetched from Gmail in \
            \(PerfTrace.ms(shown, fetchedAt)) ms, total \(PerfTrace.ms(openStart)) ms
            """)
        return selectedTarget == target
    }

    /// Clears UNREAD from exactly the messages that carry it (GRE-448 §7.4): a conversation's unread
    /// messages, or the one message for a message target.
    ///
    /// It used to go through `mutate`, whose thread arm applies the change to EVERY message in the
    /// thread, so opening a ten-message conversation with one unread reply queued ten
    /// `messages.modify` calls, nine of them no-ops. Returns nil, so opening shows no status line.
    ///
    /// It arms NO undo, and that is a founder decision (2026-09-22), not an oversight. Reported as
    /// "undo mark as read generally does not work", which it does not, and the three flows were then
    /// measured:
    ///
    ///   explicit Mark as Read on an unread row  -> armed, ⌘Z restores unread
    ///   opening an unread conversation          -> nothing armed, ⌘Z does nothing
    ///   mark unread, then reopen the row        -> the pending undo is already overwritten, ⌘Z no-ops
    ///
    /// "Generally" is the second row, and it covers nearly every case, because opening a thread reads
    /// it and the menu then offers Mark as UNREAD: the explicit read action is only reachable on a row
    /// you have not opened. The reason it stays out is that `pendingUndo` is ONE slot, not a stack.
    /// Arming here would mean glancing at the next conversation destroys the undo for the archive that
    /// put you there. Gmail and Apple Mail decline it for the same reason; ⇧⌘U is the tool for keeping
    /// something unread. Making the undo a stack is what would fix rows 2 and 3 together, and that is
    /// deliberately outside GRE-414.
    private func markReadOnOpen(_ target: MailTarget) async {
        await applyStoreChange(target, clearReadingIfSelected: false) {
            let account = target.accountId
            let unread: Set<String>
            switch target {
            case .thread(_, let threadID):
                unread = try await self.store.messageIDs(inThread: threadID, accountId: account, withLabel: "UNREAD")
            case .message(_, let messageID):
                let labels = try await self.store.labelIDs(forMessage: messageID, accountId: account)
                unread = labels.contains("UNREAD") ? [messageID] : []
            }
            for messageID in unread.sorted() {
                try await self.store.applyLabelChange(messageID: messageID, accountId: account,
                                                      add: [], remove: ["UNREAD"])
            }
            return nil
        }
    }

    /// Awaitable select (tests / programmatic). Mirrors what the List binding does across its two steps:
    /// synchronous selection, then the async content load.
    public func select(_ target: MailTarget) async {
        selectFromList(target)
        await loadOpened(target)
    }

    /// Which bodies an open must fetch, read locally (GRE-377: the app never fetched bodies, so the
    /// reading pane rendered blank). Local-first: a body already cached is skipped, so revisiting costs
    /// nothing. A thread fetches every message it holds; a single message fetches only itself (GRE-448
    /// §7.2), since nothing else is on screen. `notStored` is the part with no body at all, which the
    /// pane shows as loading; the rest are cached bodies fetched once more for their images.
    private func bodiesToFetch(for target: MailTarget) async
        -> (messageCount: Int, toFetch: [String], notStored: Set<String>) {
        let ids: [String]
        var dates: [String: Date] = [:]   // each message's date, for the invitation catch-up (GRE-382)
        switch target {
        case .thread(let account, let threadID):
            let messages = (try? await store.messages(inThread: threadID, accountId: account)) ?? []
            ids = messages.map(\.id)
            for m in messages { dates[m.id] = m.internalDate }
        case .message(let account, let messageID):
            ids = [messageID]
            let message = try? await store.message(id: messageID, accountId: account)
            dates[messageID] = message?.internalDate
        }
        var toFetch: [String] = [], notStored = Set<String>()
        for id in ids {
            let body = try? await store.body(messageID: id, accountId: target.accountId)
            // Also once more for a body cached before GRE-188 whose HTML embeds `cid:` images it never
            // saved (the catch-up rule, §5.2). Every fetch marks the body checked, so this runs at most
            // once per body, however many of its `cid:` references match nothing.
            if body == nil { notStored.insert(id) }
            // And once for a recent body cached before invitations were kept (GRE-382), so its banner can show.
            if body == nil || body?.needsInlineImageFetch == true
                || body?.needsCalendarCheck(internalDate: dates[id]) == true { toFetch.append(id) }
        }
        return (ids.count, toFetch, notStored)
    }

    /// Fetch + cache these bodies through the injected seam, best-effort.
    ///
    /// CONCURRENTLY, at most `maxConcurrentBodyFetches` at a time (All Mail, founder 2026-09-29). One
    /// after another, each message cost a full Gmail round trip before the next began, ~150 ms apiece
    /// measured live, so a six-message conversation never opened before waited 910 ms for its bodies.
    private func fetchBodies(_ ids: [String], accountId: String) async {
        let fetch = bodyFetch
        await withTaskGroup(of: Void.self) { group in
            var next = ids.makeIterator()
            for _ in 0..<Self.maxConcurrentBodyFetches {
                guard let id = next.next() else { break }
                group.addTask { await self.sharedBodyFetch(id, accountId: accountId, fetch: fetch) }
            }
            // A new fetch starts as each one lands, so no more than the cap is ever in flight.
            while await group.next() != nil {
                guard let id = next.next() else { continue }
                group.addTask { await self.sharedBodyFetch(id, accountId: accountId, fetch: fetch) }
            }
        }
    }

    /// One body's fetch, shared: joins a fetch of the same body already in flight, else starts one that
    /// no caller's cancellation can stop (a prefetch superseded by the next open must not drop the
    /// request that open is about to wait on).
    private func sharedBodyFetch(_ id: String, accountId: String, fetch: any BodyFetching) async {
        let key = MessageRef(accountId: accountId, id: id)
        if let running = bodyFetchesInFlight[key] { await running.value; return }
        let task = Task { await fetch.fetchBody(messageID: id, accountId: accountId) }
        bodyFetchesInFlight[key] = task
        await task.value
        if bodyFetchesInFlight[key] == task { bodyFetchesInFlight[key] = nil }
    }

    /// Fetches the missing bodies of the conversations around `target` in the list (`prefetchBelow`
    /// down, `prefetchAbove` up, at most `prefetchMaxMessages`), so arrowing onto them finds them stored
    /// (responsiveness pass, 2026-12-04: 150 to 260 ms of Gmail per open). Bodies only: nothing is marked
    /// read and no remote image loads. A later open replaces it; fetches already started finish.
    private func prefetchNeighbours(of target: MailTarget) {
        bodyPrefetch?.cancel()
        let rows = list.rows
        guard let at = rows.firstIndex(where: { $0.id == target }) else { bodyPrefetch = nil; return }
        let below = rows[(at + 1)..<min(rows.count, at + 1 + Self.prefetchBelow)].map(\.id)
        let above = rows[max(0, at - Self.prefetchAbove)..<at].reversed().map(\.id)
        let neighbours = below + above
        bodyPrefetch = Task { [weak self] in
            var budget = Self.prefetchMaxMessages
            for neighbour in neighbours {
                guard budget > 0, !Task.isCancelled, let self else { return }
                let plan = await self.bodiesToFetch(for: neighbour)
                let missing = Array(plan.toFetch.filter(plan.notStored.contains).prefix(budget))
                budget -= missing.count
                guard !Task.isCancelled else { return }
                await self.fetchBodies(missing, accountId: neighbour.accountId)
            }
            // Then the two rows an arrow key reaches, built so they show with their selection.
            guard !Task.isCancelled, let self else { return }
            await self.reading.prebuild([below.first, above.first].compactMap { $0 },
                                        accounts: self.scopedAccounts, showingTrash: self.isTrashMailbox)
        }
    }

    /// How far around an opened row its neighbours' bodies are fetched ahead (`prefetchNeighbours`).
    static let prefetchBelow = 3
    static let prefetchAbove = 1
    /// The most bodies one prefetch asks Gmail for, so a long conversation next door cannot run up a
    /// burst of requests.
    static let prefetchMaxMessages = 10

    /// Fetch the bodies of messages that just ARRIVED in the open conversation, then render them in
    /// place (live, 2026-10-16: a reply landing while you read showed its header and an empty body until
    /// you opened the conversation again). Not awaited: `syncNow` must not suspend on Gmail before its
    /// list reload (ORDER IS THE FIX), and the pane needs none of it to show the reply loading.
    /// `fillBodies` refuses a pane that has moved on, so a late body cannot land on another conversation.
    private func fetchArrivedBodies(_ ids: Set<String>) {
        guard !ids.isEmpty, let target = reading.target else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.fetchBodies(Array(ids), accountId: target.accountId)
            await self.reading.fillBodies(ids, for: target)
        }
    }

    /// How many body fetches one open runs at once. The same cap `BodyFetcher` puts on a message's
    /// inline images, and well inside Gmail's per-user quota (`messages.get` is 5 of 250 units a second).
    static let maxConcurrentBodyFetches = 4

    /// Reload the current mailbox list (e.g. after a background delta brings new mail).
    public func refresh() async {
        await reloadList()
    }

    /// Pull a Gmail delta, then reload the sidebar + current list. Guarded: a call while a sync is
    /// already in flight no-ops, so the manual / periodic / post-send triggers coalesce to one delta.
    /// The open reading pane is deliberately NOT reloaded (no mid-read disruption).
    ///
    /// `reconcilingLabels` has NO default, deliberately. The defect this closes (GRE-485) is that one
    /// sync path silently skipped labels, so every caller now says which kind of sync it is rather
    /// than inheriting an answer. True for the two the user experiences as "catch up with Gmail":
    /// launch, and the explicit Synchronize Accounts. False for the 15s background tick and the
    /// post-send reconcile, where a per-tick `labels.list` would buy nothing.
    public func syncNow(reconcilingLabels: Bool) async {
        // A dropped call is harmless for a DELTA, which is the whole point of the guard: the sync
        // already in flight covers it. It is not harmless for a label reconcile, because the sync in
        // flight may be a poll that does not list labels, and the ask would simply be lost. Recorded
        // instead, so it runs on this sync or the next one rather than being coalesced away
        // (review M7). Worst case it is one tick late; it is never dropped.
        if reconcilingLabels { wantsLabelReconcile = true }
        // GRE-284 step 3 (ruling R3): every tick, idle ones and ones that find a sync in flight
        // included, says "this session is syncing and will banner". A keychain write, not a store read,
        // so an idle tick still reads nothing. Synchronous, so a `syncStopped` after it always wins.
        if activeSchedulers > 0, !syncIsAsleep { pushHandoff.alive(now()) }
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        // A sync whose task is cancelled (a closing window, say) records and shows NOTHING after the
        // await it was cancelled in: its "failure" is the cancellation, not a problem to report, and
        // every store read after it throws, so its reloads would show an empty sidebar and list and
        // mark that as current (live, 2026-10-16). Returning leaves all of it to the next sync.
        //
        // Drain queued sends first so a just-enqueued send lands, then reconcile.
        let flushFailures = await outbox.flush()
        guard !Task.isCancelled else { return }
        outboxFailures = flushFailures
        recomputeSyncFailures()
        // Then the queued label changes (review 1-sync-store #1). Only a triage action used to flush
        // them, so a change whose own flush failed (offline, a lapsed sign-in, Gmail busy) waited for
        // the NEXT action: no tick, launch or wake sent it, and Reset Local Copy refused for changes
        // nothing would send. Through the chain, so it never races an action's own flush, and before
        // the delta, so Gmail already has them when it is read. An empty queue reads and writes nothing.
        let queued = await flushSerialized()
        guard !Task.isCancelled else { return }
        self.flushFailures = queued.failures
        recomputeSyncFailures()
        // A refusal is reverted like one right after the action, and said the same way.
        showStatus(RevertedChangeStatus.message(for: queued.reverted,
                                                labelName: { id, account in self.labelName(id, account: account) }),
                   duration: revertStatusDuration)
        showQueueNotices()
        // Before the delta: a label adopted here is one the ingest below can then attach without
        // falling back to `adoptUnknownLabels`, and a label deleted here takes its stale rows with it
        // before the list reloads.
        if wantsLabelReconcile {
            wantsLabelReconcile = false
            let failures = await sync.reconcileLabels()
            guard !Task.isCancelled else { wantsLabelReconcile = true; return }   // still owed
            reconcileFailures = failures
            // Still owed when it failed (2026-12-20): this slot is replaced only by the next reconcile,
            // and only launch, becoming active and Synchronize ask for one, so a reconcile that failed
            // while the network stalled said "Offline." over every clean tick after it. The next tick
            // runs it again; an account whose sign-in expired fails it without asking Google.
            if !failures.isEmpty { wantsLabelReconcile = true }
            recomputeSyncFailures()
        }
        // Collected, not swallowed (GRE-205). With several accounts "sync failed" stops being a true
        // sentence: one expired token must not read as the mailbox being broken while the other
        // account syncs fine.
        //
        // **Assigned unconditionally, which is the fix for a defect this line shipped with.** It read
        // `if !deltaFailures.isEmpty || syncFailures.isEmpty`, and the second clause is dead: it can
        // only fire when `syncFailures` is already empty, assigning [] over []. The case that
        // mattered — a clean delta after a recorded failure — took neither branch, so a network blip
        // on one 15s tick named that account until the process died. Record AND clear: the delta
        // walks every account, so its report is complete, and a report that outlives its problem is
        // worse than none. `deltaFailures` (task 11) carries that same unconditional replacement; only
        // the name of what gets overwritten changed, from `syncFailures` itself to its delta slot, so
        // this assignment cannot also erase a reconcile or flush failure recorded moments earlier.
        let walked = knownAccounts.map(\.id)
        let failures = await sync.delta()
        guard !Task.isCancelled else { return }
        deltaFailures = failures
        // A delta that reached an account proves the connection is back, so a search's offline report
        // for it is stale (2026-12-20). Only offline: a search Gmail refused is not the delta's to judge.
        let reached = Set(walked).subtracting(failures.compactMap(\.accountId))
        searchFailures.removeAll { $0.offline && $0.accountId.map(reached.contains) == true }
        recomputeSyncFailures()
        // The accounts that delta walked now have a known state (GRE-556): Settings > Accounts says
        // "Checking for mail…" for any account not in here yet, rather than guessing "Up to date".
        if !syncedThisLaunch.isSuperset(of: walked) { syncedThisLaunch.formUnion(walked) }
        await handOffCursors()
        // An idle tick does nothing more (overnight perf P5). Every 15 s this used to reload the pane,
        // the badges (one unread count per account, the costliest read in the app) and the list for a
        // mailbox in which nothing had changed. The store's change generation is kept by its writer,
        // so ANY committed change since the last full refresh counts, whoever made it: this delta,
        // the backfill, a search ingest, a flush's revert, a triage made here. Besides the store, two
        // things change what the list shows: the calendar day (row dates are relative) and, under a
        // filter, a selection that moved off a row the filter was only keeping because it was
        // selected (`ListFilter.keeps`). The failure slots above are not skipped: a sign-in expiring
        // is a failure, not a store change.
        //
        // Also: a selection that released a row carried past the loaded page; a change of the date
        // formats (the 12/24-hour setting, the region, the time zone: `RelativeDate` builds every row's
        // date string with the settings as they are at the reload); and, as a net, every
        // `idleTicksBetweenSafetyRefreshes`th tick regardless, so a read that failed and was swallowed
        // (`try?` in the sidebar and list loads) is repaired as it was when every tick reloaded.
        noteNotificationSettings()
        let generation = store.changeGeneration
        let day = Calendar.autoupdatingCurrent.startOfDay(for: now())
        let formats = dateFormatFingerprint()
        let filterReleasesARow = list.filter != .all && list.protectedSelection != selectedTargets
        // A shown row's sign-in code expiring changes the list though nothing was written (GRE-571).
        let changed = Self.listNeedsReload(generationChanged: generation != shownGeneration,
                                           dayChanged: day != shownDay, formatsChanged: formats != shownFormats,
                                           filterReleasesARow: filterReleasesARow,
                                           carriedRowReleased: carriedRowReleased,
                                           nextLoginCodeExpiry: list.nextLoginCodeExpiry, now: now())
        if !changed {
            idleTicksSinceRefresh += 1
            guard idleTicksSinceRefresh >= Self.idleTicksBetweenSafetyRefreshes else { return }
        }
        // Read BEFORE the reloads, so a write landing while they run is caught by the next tick.
        shownGeneration = generation
        shownDay = day
        shownFormats = formats
        idleTicksSinceRefresh = 0
        // ORDER IS THE FIX (founder, 2026-09-23). Everything that can suspend the main actor happens
        // BEFORE the message list's rows change, and `reloadList()` is the last thing this function
        // does. A newly arrived row was rendering collapsed to its first line, and only a window
        // RESIZE put it right -- not a scroll, which is what the 2026-09-22 version of this needed.
        //
        // Assigning new rows makes SwiftUI schedule a layout pass. Awaiting anything afterwards hands
        // the main actor back mid-pass, so the List lays out against a view tree that is still being
        // built and measures the new row at the wrong height. GRE-385 recorded this once and fixed
        // only the loudest instance of it -- notification DELIVERY, which is still detached below.
        // Four other suspensions were left sitting after the reload: the badge, the two reading-pane
        // refreshes, and `announceNewMail`'s own store read. Each is harmless on its own and each is
        // a chance to interleave.
        //
        // These are all safe to run first. Every one of them reads the store, which the delta above
        // has already updated, so none of them depends on the list's rows being current.
        await reading.reloadThreadState()
        fetchArrivedBodies(await reading.refreshMessages())
        if selection == .outbox { await outboxList.load(accounts: scopedAccounts) }
        await announceNewMail()
        await refreshBadges()
        // What was selected as the reload began: only those can have left because of it (L2).
        let selectedAsReloadBegan = selectedTargets
        await reloadList()
        // Mail archived or trashed by ANOTHER client has just left the list; the selection and the pane
        // leave with it, as they do after an archive made here (GRE-517; founder, 2026-09-28: clear the
        // pane). Without this the pane kept showing mail the list no longer held, and ⌘⌫ acted on it.
        // Synchronous, so it keeps the rule above: nothing awaits after the rows change.
        pruneSelectionToVisibleRows(among: selectedAsReloadBegan)
    }


    // MARK: - Managing the label set (GRE-192, GRE-217)

    /// Label writes made from the SIDEBAR, where another Mac mail app puts them and where the founder asked for
    /// them (2026-09-23).
    ///
    /// They live on the coordinator rather than in the view for the reason every other write does:
    /// the sidebar and the message list both have to be told. A label created in the Settings window
    /// took up to fifteen seconds to appear in the sidebar because nothing did that — only the poll's
    /// own `sidebar.load()` eventually noticed. `LabelSettingsModel` posts `Self.labelSetChanged` for
    /// the same reason, and `RootView` listens.
    ///
    /// The status bar carries the outcome, so a failure says which action failed rather than the row
    /// silently staying as it was.
    /// Whether the "New label" sheet is up, and whether the label it makes should go straight onto
    /// the current selection.
    ///
    /// On the COORDINATOR rather than in a view because two surfaces raise it — the sidebar's menu
    /// and the toolbar's Label menu — and only one of them can own a sheet. The toolbar lives in the
    /// window's toolbar, which is not a sensible place to present one from.
    public var isCreatingLabel = false
    public private(set) var newLabelAppliesToSelection = false

    /// The account "New Label…" creates in when the sheet shows no picker, and the picker's initial
    /// choice when it does (GRE-511 spec 2.3). Recomputed by `beginCreatingLabel`, from the context at
    /// the moment the sheet is asked for, in order: the scope's own account when it names exactly one;
    /// else the selected sidebar item's account, when it is a user label; else the account of whatever
    /// is selected in the list; else the first account known. Nil only when NO account is known at all
    /// (GRE-511 leftovers: this used to fall back to `Account.migratedID`, a placeholder that is not an
    /// answer -- `Account.migratedID` may appear in production only for Composer draft writes and the
    /// single-account CLI); the sheet cannot create a label without an account, so it disables Create
    /// while this is nil.
    public private(set) var newLabelDefaultAccount: String?
    /// The accounts "New Label…" may create in, in sidebar order. Empty means the sheet shows no
    /// picker at all. That is either because one account is known (`ScopePicker.isDrawn`'s own rule)
    /// or the scope already names one -- a scope narrowed to a single account has nothing to choose
    /// between -- OR because `appliesToARealSelection` is true: "New label and apply" over a real
    /// selection has its account(s) already decided BY the selection (spec 2.3, controller ruling
    /// fix round 1), so a picker here would offer a choice `createLabel` never actually consults.
    /// Recomputed by `beginCreatingLabel`.
    public private(set) var newLabelAccountChoices: [Account] = []

    /// The label New Label opens nested under: set by "Add Sublabel…" on a label's menu, as in Gmail
    /// (2026-11-24), nil for every other way in. Only the starting point; the sheet can change it.
    public private(set) var newLabelParent: UserLabel?

    public func beginCreatingLabel(applyingToSelection: Bool, under parent: UserLabel? = nil) {
        newLabelAppliesToSelection = applyingToSelection
        newLabelParent = parent
        newLabelDefaultAccount = parent?.account ?? computeNewLabelDefaultAccount()
        newLabelAccountChoices = appliesToARealSelection ? []
            : (scopedAccounts.count > 1 ? knownAccounts.filter { scopedAccounts.contains($0.id) } : [])
        isCreatingLabel = true
    }

    /// Whether "New label and apply" has real mail to derive its account(s) from, rather than merely
    /// having been asked to apply to an EMPTY selection. Both the picker's visibility
    /// (`newLabelAccountChoices`) and the duplicate check (`newLabelProblem`) key off this same fact,
    /// so it is computed once rather than each re-deriving it (CLAUDE.md: "one fact, one owner").
    private var appliesToARealSelection: Bool { newLabelAppliesToSelection && !selectedTargets.isEmpty }

    private func computeNewLabelDefaultAccount() -> String? {
        if scopedAccounts.count == 1, let only = scopedAccounts.first { return only }
        if case .userLabel(let label) = selection { return label.account }
        // `orderedSelection`, not the bare `selectedTargets` Set, whose iteration order is not
        // guaranteed stable run to run: this is only ever a DEFAULT (apply mode ignores it and
        // derives every account straight from the selection, per `createLabel`), but a default that
        // silently varies between two runs of the identical scenario is its own defect.
        if let firstTarget = orderedSelection.first { return firstTarget.accountId }
        // Nil when no account is known at all -- there is no placeholder that would be an honest
        // answer here (GRE-511 leftovers).
        return knownAccounts.first?.id
    }

    /// Whether `name` can be used for "New Label…", as the sheet types it while composing (spec 2.3,
    /// controller ruling fix round 1).
    ///
    /// "New label and apply" over a real selection (`appliesToARealSelection`) needs no duplicate
    /// check: `createLabel` REUSES an existing same-named label in every account the selection
    /// touches instead of asking Gmail to make a second one there (`createOrReuseLabel`) -- refusing
    /// the name here would block exactly the case that reuse exists for, and the selection can touch
    /// accounts `accountId` (the sheet's own default) was never even a choice for. Only a name that is
    /// unusable outright (empty, too long, malformed nesting) is still refused. Plain "New Label…"
    /// (nothing applied, or applying with nothing selected) always calls `labels.create` in
    /// `accountId` alone, so ITS duplicate is checked there, exactly as a rename's is
    /// (`labelNameProblem`).
    public func newLabelProblem(_ name: String, accountId: String) -> LabelNameRules.Problem? {
        guard !appliesToARealSelection else {
            return LabelNameRules.problem(with: name, existing: [])
        }
        let existing = sidebar.userLabels.filter { $0.account == accountId }
            .map { (id: $0.labelID, name: $0.name) }
        return LabelNameRules.problem(with: name, existing: existing)
    }

    /// Creating a label in `accountId`, optionally putting it straight onto the current selection
    /// (GRE-511 Task 3: the account is now part of the CALL, following the context the sheet was
    /// opened from -- see `newLabelDefaultAccount` and `newLabelAccountChoices` -- rather than always
    /// the migrated account).
    ///
    /// `applyingToSelection` is what makes "New Label…" useful from the Label menu: someone reaching
    /// for it there is labelling the mail in front of them, and making them find the new label
    /// afterwards would be a worse version of the thing they asked for. The selection can span more
    /// than one account (spec 2.3): `accountId` is then only the sheet's own default, not where
    /// anything is written -- the label is made ONCE PER ACCOUNT the selection actually touches, so
    /// every target ends up carrying a label of its OWN account rather than one made in a single
    /// account and refused everywhere else (`applyLabel`'s cross-account rule, unchanged).
    public func createLabel(named name: String, accountId: String, applyingToSelection apply: Bool = false) async {
        let targets = apply ? Array(selectedTargets) : []
        await writeLabel {
            guard !targets.isEmpty else {
                _ = try await self.createOrReuseLabel(named: name, accountId: accountId)
                return "Label created"
            }
            let byAccount = Dictionary(grouping: targets, by: \.accountId)
            var createdCount = 0
            // Each target paired with ITS OWN account's label id, not grouped-and-applied one account
            // at a time: `mutate(pairs:)` below writes the whole batch as ONE change, the same way
            // `mutate` already treats several TARGETS as one -- generalised here to several
            // (target, add, remove) triples, since each account's new-or-reused label has a different
            // id. Calling the per-account `applyLabel(_:label:)` once per account used to arm a fresh
            // `pendingUndo` each time, and `pendingUndo` is ONE slot, so only the LAST account's
            // application survived to be undone (GRE-511 leftovers, pinned by
            // `testOneUndoReversesAMultiAccountNewLabelAndApply`).
            //
            // `.sorted()`, not the bare `Dictionary`'s own iteration order, which Swift does not
            // guarantee stable run to run (hash seeding): the loop inside `mutate(pairs:)` breaks on
            // the FIRST target whose write throws, so which account's write is even ATTEMPTED before a
            // later account's failure stops the batch now depends on this order (fix round 1, pinned by
            // `testAPartialFailureAcrossAccountsStillUndoesWhatLanded`).
            var pairs: [(target: MailTarget, add: [String], remove: [String])] = []
            for account in byAccount.keys.sorted() {
                let accountTargets = byAccount[account] ?? []
                let outcome = try await self.createOrReuseLabel(named: name, accountId: account)
                if case .created = outcome { createdCount += 1 }
                pairs += accountTargets.map { (target: $0, add: [outcome.label.labelID], remove: []) }
            }
            // Every account reused what it already had: nothing was CREATED, so "Label created"
            // would be false, not just imprecise (controller ruling fix round 1).
            let attempted = createdCount > 0
                ? (byAccount.count > 1 ? "Label created in \(byAccount.count) accounts" : "Label created")
                : "Label applied"
            let (applyOutcome, reverted) = await self.mutate(pairs: pairs, status: attempted, undoName: "Label")
            // GRE-511 final review item 2: `applyOutcome` tells `.nothingNeeded` (every target already
            // carried the label being reused -- not a failure, there was nothing to write) apart from
            // `.failed`, and reports `.partial` by returning nil so `writeLabel` leaves `mutate`'s OWN
            // line standing ("Couldn't save all of that. Press ⌘Z to undo the rest.") rather than
            // overwriting it with this call's success text. Before this, a Bool `wrote = !deltas.isEmpty`
            // could not tell "nothing needed writing" from "the write failed outright", so a reused
            // label already on every selected message reported "Couldn't apply that label."
            //
            // GRE-512 spec 3.5: `.nothingNeeded`/`.wrote` also return nil when `reverted` is true, the
            // same "already said" mechanism as `.partial` above -- `mutate(pairs:)`'s own
            // `applyStoreChange` has, by the time this line runs, already replaced its optimistic
            // status with `RevertedChangeStatus`'s own line ("Couldn't label X. Undone."), and returning
            // `attempted` here would have `writeLabel` show "Label created" a second time, right over
            // it, once the flush's own async work has already finished.
            //
            // `.failed` needs the same guard (fix round 1): a flush drains EVERY account's queue, not
            // only what this call just added (`applyStoreChange`'s own doc comment), so a `.failed`
            // outcome from THIS action's own write can still coincide with an EARLIER, unrelated
            // mutation being permanently rejected by the very same flush. `applyStoreChange` has
            // already shown that rejection's own revert notice by the time this line runs; returning
            // this action's own failure text unconditionally would overwrite it with a message about a
            // different action's failure than the one the flush actually reported.
            switch applyOutcome {
            case .nothingNeeded, .wrote:
                return reverted ? nil : attempted
            case .partial:
                return nil
            case .failed:
                return reverted ? nil
                    : (createdCount > 0 ? "Label created, but couldn't apply it." : "Couldn't apply that label.")
            }
        }
    }

    /// Whether `createOrReuseLabel` made a new label on the wire or reused one already there --
    /// `createLabel`'s status line needs to tell the two apart (fix round 1), and a bare `UserLabel`
    /// return could not.
    private enum LabelOutcome {
        case created(UserLabel)
        case reused(UserLabel)
        var label: UserLabel {
            switch self {
            case .created(let label), .reused(let label): return label
            }
        }
    }

    /// A new label's account already having a same-named label is not an error to surface (spec 3.4,
    /// decision 3): Gmail itself refuses a duplicate with a 409, and "New label and apply" across
    /// several accounts is EXPECTED to hit one whenever an earlier apply already made it there. Reusing
    /// it is what lets the whole action still put its own account's mail under the shared name, instead
    /// of failing outright on the second and later accounts.
    private func createOrReuseLabel(named name: String, accountId: String) async throws -> LabelOutcome {
        let normalised = LabelNameRules.normalised(name)
        if let existing = sidebar.userLabels.first(where: {
            $0.account == accountId && $0.name.compare(normalised, options: .caseInsensitive) == .orderedSame
        }) {
            return .reused(existing)
        }
        let id = try await self.labels.create(name: name, accountId: accountId)
        return .created(UserLabel(account: accountId, labelID: id, name: name))
    }

    /// The label a Rename sheet is open for, or nil (GRE-513).
    ///
    /// DERIVED, not just stored -- the same shape as `draftPendingTrash` and for the same reason. The
    /// sheet is hosted on `RootView`, the always-mounted root of the mailbox window, precisely so a
    /// collapsed sidebar cannot strand it; but a label can also disappear from UNDER an open dialog --
    /// deleted in Gmail web, or by a sync tick reconciling the label set on another device -- and
    /// nothing about hosting the sheet on a view that never unmounts fixes THAT. Reading the pending
    /// label back through `sidebar.userLabels` means a label no longer there is not pending, the sheet
    /// closes on the next reload, and `isModalPresented` releases with it.
    public var labelPendingRename: UserLabel? {
        guard let label = storedLabelPendingRename,
              sidebar.userLabels.contains(where: { $0.id == label.id }) else { return nil }
        return label
    }
    private var storedLabelPendingRename: UserLabel?

    public func requestRenameLabel(_ label: UserLabel) { storedLabelPendingRename = label }
    public func cancelRenameLabel() { storedLabelPendingRename = nil }

    /// The label a Delete confirmation is open for, or nil. Same derivation as `labelPendingRename`,
    /// for the same reason: a confirmation dialog is no less strandable than a sheet.
    public var labelPendingDelete: UserLabel? {
        guard let label = storedLabelPendingDelete,
              sidebar.userLabels.contains(where: { $0.id == label.id }) else { return nil }
        return label
    }
    private var storedLabelPendingDelete: UserLabel?

    public func requestDeleteLabel(_ label: UserLabel) { storedLabelPendingDelete = label }
    public func cancelDeleteLabel() { storedLabelPendingDelete = nil }

    /// `storedLabelPendingRename = nil` up front, the same belt-and-suspenders shape `trashDraft` uses
    /// for `storedDraftPendingTrash`: the sheet's own dismissal ordinarily clears it first, but a
    /// caller that reaches this without going through the sheet (there is none today, but the pattern
    /// is copied on purpose) must not leave a stale pending label behind either.
    ///
    /// The labels nested under it move with it, as Gmail's own Rename does (2026-11-24): Gmail's API
    /// renames only the one label, so "Travel" -> "Trips" would otherwise leave "Travel/Lisbon"
    /// parentless. The parent goes first; if Gmail refuses it, nothing under it is touched.
    public func renameLabel(_ label: UserLabel, to name: String) async {
        storedLabelPendingRename = nil
        let below = Self.node(label.id, in: sidebar.labelTree)?.descendants ?? []
        await writeLabel("Label renamed") {
            try await self.labels.rename(id: label.labelID, accountId: label.account, to: name)
            for child in below {
                // Every descendant's name starts with the parent's (any case), so swap that prefix.
                let rest = child.name.dropFirst(label.name.count)
                try await self.labels.rename(id: child.labelID, accountId: child.account, to: name + rest)
            }
        }
    }

    private static func node(_ id: String, in nodes: [LabelNode]) -> LabelNode? {
        for n in nodes {
            if n.id == id { return n }
            if let found = node(id, in: n.children) { return found }
        }
        return nil
    }

    public func setLabelColour(_ label: UserLabel, background: String) async {
        await writeLabel("Label color changed") {
            try await self.labels.setColour(id: label.labelID, accountId: label.account, background: background)
        }
    }

    /// Pass only the setting that was picked. Gmail leaves the omitted one as it is, whatever this Mac last
    /// heard it was (review 2026-12-18, 2 #4).
    public func setLabelVisibility(_ label: UserLabel, inLabelList: LabelVisibility.InLabelList? = nil,
                                   inMessageList: LabelVisibility.InMessageList? = nil) async {
        await writeLabel("Label updated") {
            try await self.labels.setVisibility(id: label.labelID, accountId: label.account,
                                                inLabelList: inLabelList, inMessageList: inMessageList)
        }
    }

    /// Destructive and not undoable: Gmail takes the label off every message that carried it. The
    /// caller confirms first.
    ///
    /// If the label being deleted is the mailbox on screen, the selection moves to the Inbox before
    /// the reload, or the list would be asked to render a mailbox that no longer exists.
    public func deleteLabel(_ label: UserLabel) async {
        storedLabelPendingDelete = nil
        let id = label.labelID
        if case .userLabel(let selected) = selection, selected.id == label.id {
            selection = .systemLabel(id: "INBOX", name: "Inbox")
            selectedTargets = []
            reading.clear()
            list.resetPaging()   // a different mailbox, so its first page (review M2)
        }
        await writeLabel("Label deleted") { try await self.labels.delete(id: id, accountId: label.account) }
    }

    /// Whether `name` can be used for a rename of `label`, checked against ONLY `label`'s own
    /// account's user labels (GRE-511 Task 3): Gmail's uniqueness rule is per mailbox, so a name only
    /// another account already uses is free here, and a name that account itself already has is not.
    /// A view-level equivalent of this used to compare against every "manageable" (migrated-account)
    /// label regardless of which account was being renamed, back when only one account's labels could
    /// be renamed at all -- moved here so it is testable without rendering `SidebarView`.
    public func labelNameProblem(_ name: String, renaming label: UserLabel) -> LabelNameRules.Problem? {
        let existing = sidebar.userLabels.filter { $0.account == label.account }
            .map { (id: $0.labelID, name: $0.name) }
        return LabelNameRules.problem(with: name, existing: existing, renaming: label.labelID)
    }

    private func writeLabel(_ done: String, _ body: @escaping () async throws -> Void) async {
        await writeLabel { try await body(); return done }
    }

    /// The same, with the body choosing the success line -- or nil (GRE-511 final review item 2) to mean
    /// "already said": `createLabel`'s partial-failure case returns nil here rather than composing a
    /// second status line, so `mutate(pairs:)`'s own line (already shown, inside `applyStoreChange`,
    /// before this body even returns) is what's left on screen instead of being silently overwritten.
    private func writeLabel(_ body: @escaping () async throws -> String?) async {
        do {
            let done = try await body()
            await refreshAfterLabelSetChange()
            if let done { showStatus(done) }
        } catch {
            await refreshAfterLabelSetChange()
            showStatus(error.localizedDescription)
        }
    }

    /// Both surfaces that draw label names or chips. The list too, not just the sidebar: a row's
    /// membership chips carry the label's name and colour (GRE-391, GRE-407), so a rename or a
    /// recolour is visible there as well.
    public func refreshAfterLabelSetChange() async {
        await refreshBadges()
        await reloadList()
    }

    /// Reload the sidebar, and keep a selected user label pointing at the row now drawn for it.
    ///
    /// A `UserLabel`'s value includes its display suffix and name, and both are recomputed on every
    /// load: narrowing the scope drops the "(address)" that disambiguated two same-named labels, a sync
    /// can add one, a rename changes the name. The selection kept the OLD value, which matched no row:
    /// no highlight, a stale title. Re-pointed by identity (account, label id), which does not change.
    ///
    /// The account-left-scope case (below) is checked FIRST: when it fires, the label's account is no
    /// longer in `scopedAccounts`, `sidebar.load` above has already dropped every one of its rows, and
    /// the re-point search that follows would find nothing to re-point to anyway.
    private func loadSidebar() async {
        await sidebar.loadMailboxes(accounts: scopedAccounts)
        fallBackFromSelectedUserLabelIfItsAccountLeftScope()
        if case .userLabel(let selected) = selection,
           let current = sidebar.userLabels.first(where: { $0.id == selected.id }), current != selected {
            selection = .userLabel(current)
        }
        // GRE-513 fix round 1: `labelPendingRename`/`labelPendingDelete` are DERIVED, so a label this
        // reload no longer shows already reads back as nil -- but the STORED id underneath was left
        // untouched, and this is the one place every ordinary reload passes through. Left alone, the
        // exact same (account, id) reappearing on a LATER reload (a failed read that empties
        // `sidebar.userLabels` and then a real one repopulates it; an account removed and re-added in
        // Settings) would make the derivation start matching again, silently re-presenting the Rename
        // sheet or the destructive Delete confirmation with no user action. Clearing the stored value
        // the moment the derivation first hides it is what stops that: nothing can match a label back
        // onto a request that no longer exists.
        if labelPendingRename == nil { storedLabelPendingRename = nil }
        if labelPendingDelete == nil { storedLabelPendingDelete = nil }
    }

    /// A selected user label whose OWN account is no longer in `scopedAccounts` -- the scope narrowed
    /// past it, an account was removed, or (more generally) any sidebar reload simply no longer shows
    /// it -- can no longer be displayed, so the selection falls back to the Inbox exactly as a
    /// user-initiated delete already does (`deleteLabel`).
    ///
    /// Checked against `scopedAccounts` directly, not `sidebar.userLabels`: `reloadAccounts` calls this
    /// WITHOUT first reloading the sidebar's own label list (which would still hold the departed
    /// account's now-stale rows and hide the very case this exists for), so `scopedAccounts` is the one
    /// fact every caller can trust. This is deliberately the ONE place the rule lives -- `loadSidebar`
    /// (every ordinary reload), `select(item:)` (a STALE row: the sidebar redraws only on its own
    /// reload, so a row for an account that already left can still be clicked) and `reloadAccounts`
    /// (account add/remove, which does not reload the sidebar) all call it rather than each keeping
    /// their own copy of the check.
    ///
    /// Never reloads the list itself, or every caller that already reloads it right after
    /// (`setScope`, `setListMode`, `syncNow`, `refreshAfterLabelSetChange`) would load it twice.
    /// `select(item:)` loads the list itself right after, with whatever this leaves `selection`
    /// pointing at, rather than the item it was passed. `reloadAccounts` has no such follow-up of its
    /// own; its caller reloads the list afterward instead, the same way it already does when the SCOPE
    /// alone falls back (see `testRemovingTheScopedAccountFallsBackToAllAndTheListRecovers`).
    private func fallBackFromSelectedUserLabelIfItsAccountLeftScope() {
        guard case .userLabel(let selected) = selection, !scopedAccounts.contains(selected.account) else {
            return
        }
        selection = .systemLabel(id: "INBOX", name: "Inbox")
        selectedTargets = []
        reading.clear()
        list.resetPaging()   // a different mailbox, so its first page (review M2)
    }

    /// Reload the sidebar's unread counts AND the dock badge together (GRE-385).
    ///
    /// Every caller that could change an unread count goes through here, because the dock badge was
    /// originally refreshed only inside `syncNow` and therefore lagged everything else: it did not
    /// appear until a poll happened to run, and opening a message did not clear it until the next
    /// one (founder, 2026-09-22). Marking mail read is not a sync, so a badge tied to syncs reports
    /// the wrong number for up to a minute at a time.
    ///
    /// The dock number is READ FROM the sidebar's own counts rather than re-queried, so it is the
    /// Inbox badge by construction and not merely by using the same query.
    private func refreshBadges() async {
        await loadSidebar()
        await refreshCounts()
    }

    /// The counts half of `refreshBadges`, for `start`, the one caller that loads the list in between
    /// (`syncNow` calls `refreshBadges` whole, before `reloadList`, in main's order): the sidebar's
    /// unread counts and the Dock badge read from them.
    private func refreshCounts() async {
        await sidebar.loadCounts(accounts: scopedAccounts)
        // No `await`: `setBadge` is `@MainActor` and synchronous on purpose. See `Notifying`.
        notifications.setBadge(sidebar.unread["INBOX"] ?? 0)
    }

    /// Open the conversation a new-mail notification names (GRE-385).
    ///
    /// Notifications are Inbox-only, so this goes to the Inbox first: the message is reachable there
    /// by construction, and opening a row that is not in the list on screen would select nothing.
    /// Already being in the Inbox makes that a no-op. "Inbox-only" means the SPLIT Inbox (GRE-384
    /// final review M1): `unreadInboxMessages` applies each account's Categorized Inbox rule, so mail
    /// split out to a tab never notifies and so never reaches here. Residual, accepted: a banner
    /// posted BEFORE its account's split changed can still be tapped afterwards, and then lands in an
    /// Inbox that no longer lists it, selecting nothing.
    ///
    /// The target follows `listMode`, because a notification tapped in message mode should land on
    /// the message, not resolve to a conversation the list is not showing.
    ///
    /// `accountId` comes from the notification's own payload (GRE-205 bare-id scoping), not from a
    /// lookup: a bare id can exist in two accounts, so the read below is scoped to the account the
    /// notification actually names, and it is what `NewMailNotification.target(from:)` refuses to
    /// guess at when a stale notification (posted before this build) carries none.
    ///
    /// An account set to All Mail notifies about mail the Inbox does not list (a filter skipped it, or
    /// a category tab holds it), so that mail opens in All Mail, which lists everything but spam and
    /// trash, rather than in an Inbox where it would select nothing.
    /// Mail in Trash or Spam (Spotlight and the command line open any mail) opens in Trash or Spam.
    public func openFromNotification(messageID: String, accountId: String) async {
        guard let message = try? await store.message(id: messageID, accountId: accountId) else { return }
        // Every account notifies, so a banner can name one the sidebar is not showing. Widened to All
        // Accounts rather than switched to that one account, so the mail the user was looking at stays
        // listed too; without it the row is filtered out and the tap selects nothing.
        // A paused account asks first (GRE-635), the same question the scope popup asks; Show then
        // comes back here through `confirmPausedAccount`.
        if focusPause.hides(accountId) {
            pausedAccountPending = PausedAccountRequest(
                accountId: accountId, title: ScopePicker.title(for: .account(accountId), known: knownAccounts),
                open: MessageRef(accountId: accountId, id: messageID))
            return
        }
        // An overridden account is never in All Accounts, so it is opened in its own scope instead.
        if !scopedAccounts.contains(accountId) {
            let all = MailboxScope.accountIDs(for: .all, known: knownAccounts, pause: focusPause)
            await setScope(all.contains(accountId) ? .all : .account(accountId))
        }
        let threadID = message.threadId
        let ref = MessageRef(accountId: accountId, id: messageID)
        func mailbox(_ labelID: String) -> SidebarItem? {
            sidebar.sections.first?.items.first(where: {
                if case .systemLabel(let id, _) = $0 { return id == labelID }
                return false
            })
        }
        // Spotlight and the command line open mail in Trash or Spam too, which All Mail does not list:
        // opened there, the next reload dropped its row and closed it (review 2026-12-18). So it opens in
        // its own mailbox. The message's own labels decide, the one it names, not its conversation's.
        let labels = (try? await store.labelIDs(forMessage: messageID, accountId: accountId)) ?? []
        let destination: SidebarItem?
        if labels.contains("TRASH") {
            destination = mailbox("TRASH") ?? .systemLabel(id: "TRASH", name: "Trash")
        } else if labels.contains("SPAM") {
            destination = mailbox("SPAM") ?? .systemLabel(id: "SPAM", name: "Spam")
        } else if ((try? await store.inboxHolds(messages: [ref], accounts: [accountId])) ?? []).contains(ref) {
            destination = mailbox("INBOX")
        } else {
            destination = .allMail
        }
        // Over a search too: its results are the rows then, and this mail is not one of them.
        if let destination, selection != destination || isSearching {
            await select(item: destination)
        }
        let target: MailTarget = listMode == .conversations ? .thread(account: accountId, id: threadID)
                                                            : .message(account: accountId, id: messageID)
        selectFromList(target)
        // Spotlight, the command line and Shortcuts open mail of any age, usually past the first page. With
        // no row, the next sync's `pruneSelectionToVisibleRows` closed it while it was being read (review
        // 2026-12-18, 2 #2). Carried, it is fetched by id and listed at the end; nothing loads up to it.
        list.carried = [target]
        if list.rowsByID[target] == nil {
            await reloadList()
            guard selectedTarget == target else { return }   // a click during the reload is the newer choice
        }
        await loadOpened(target)
    }

    /// Each account's notification setting now, recording when one CHANGED (its floor). Runs on every
    /// tick, the idle ones included: the floor is the moment the change was first seen, and seeing it
    /// only on the next tick that brought mail would put the floor after that mail, silencing it.
    @discardableResult
    private func noteNotificationSettings() -> [String: NotificationSetting] {
        // A paused account (a macOS Focus, GRE-635) reads as None, so its end goes through the same floor:
        // mail that came while it was paused is never announced when the Focus ends.
        let settings = Dictionary(uniqueKeysWithValues: knownAccounts.map(\.id).map {
            ($0, focusPause.silences($0) ? NotificationSetting.none : notificationDefaults.setting(for: $0))
        })
        for (account, setting) in settings {
            if let before = lastNotificationSettings[account], before != setting { notificationFloors[account] = now() }
            lastNotificationSettings[account] = setting
        }
        return settings
    }

    /// The window's `SyncScheduler` started driving this session (ruling R3): from now on every sync
    /// tick writes the heartbeat, and this writes one at once, before the first tick.
    public func syncStarted() {
        activeSchedulers += 1
        mailboxWindows.opened()
        pushHandoff.alive(now())
        // The last window's close cleared the Dock badge (below), and an idle tick does not refresh the
        // counts, so a window opening again on this session puts the number back now. Before `start`
        // there are no counts yet; `start` sets it.
        if hasStarted { notifications.setBadge(sidebar.unread["INBOX"] ?? 0) }
    }

    /// That scheduler stopped (its window closed). When it was the last one, the heartbeat goes now,
    /// so the extension banners. A tick that lands after the last stop (the scheduler is stopped from
    /// an unstructured task, and a sync already started keeps running) writes nothing, because no
    /// scheduler is counted any more.
    public func syncStopped() {
        guard activeSchedulers > 0 else { return }
        activeSchedulers -= 1
        // The app's last mailbox window closed (founder, 2026-12-20): nothing syncs without one, so the
        // Dock badge would keep a number nothing updates. A window opened later sets it again.
        if mailboxWindows.closed() { notifications.setBadge(0) }
        if activeSchedulers == 0 {
            pushHandoff.ended()
            // No scheduler is left to report the wake, so the asleep flag is nobody's now. A window opened
            // later reports its own sleep at start; left set, no tick would beat again (review of f7fbb6e3).
            syncIsAsleep = false
        }
    }

    /// The schedulers stopped polling for sleep (`true`) or resumed on wake (`false`). Asleep, the
    /// heartbeat goes, so the extension banners: a heartbeat left fresh deferred a push in the first
    /// 180 s of sleep to an app that was not syncing, and the banner waited for the wake (live
    /// 2026-11-30, L4). What the extension bannered meanwhile the wake's catch-up skips (`push_bannered`).
    /// Sleep is system-wide, so every window reports the same edge; repeating it is harmless.
    public func syncAsleep(_ asleep: Bool) {
        let woke = syncIsAsleep && !asleep
        PerfTrace.log.notice("sync asleep=\(asleep, privacy: .public) was=\(self.syncIsAsleep, privacy: .public) started=\(self.hasStarted, privacy: .public)")
        syncIsAsleep = asleep
        if asleep { sendHeldBeforeSleep() }
        // Waking warms the big mailboxes again (founder, 2026-12-05): 19 hours after launch Sent read
        // 663 ms off disk, the launch warm-up long pushed out of memory. Before `start` there is
        // nothing to warm against; `start` does its own.
        if woke, hasStarted { warmMailboxes() }
        guard activeSchedulers > 0 else { return }
        if asleep { pushHandoff.ended() } else { pushHandoff.alive(now()) }
    }

    /// Hands each known account's stored Gmail history id to the notification extension as its cursor
    /// (GRE-284 step 3), so a push after quitting starts past what this sync already took in.
    ///
    /// Read on the first tick and then only when the store's change generation moved, so an idle tick
    /// still reads nothing (overnight perf P5). `sync_state` does not move the generation, but a cursor
    /// that moved with no mail written has nothing behind it for the extension to banner, so a lagging
    /// extension cursor there costs nothing. Handed over only when one moved; detached, because the
    /// live hand-off writes the keychain, which must not hold the main actor mid-sync. Order between
    /// two hand-offs does not matter: the write is forward-only.
    private func handOffCursors() async {
        let generation = store.changeGeneration
        guard cursorsReadAtGeneration != generation else { return }
        cursorsReadAtGeneration = generation
        var cursors: [String: String] = [:]
        for account in knownAccounts {
            if let historyId = (try? await store.syncState(accountId: account.id))?.historyId {
                cursors[account.id] = historyId
            }
        }
        guard !cursors.isEmpty, cursors != handedOffCursors else { return }
        handedOffCursors = cursors
        let handoff = pushHandoff
        Task.detached { handoff.synced(cursors) }
    }

    /// Notify about mail that arrived during this sync (GRE-385). The badge is handled by
    /// `refreshBadges`, which every unread-count change goes through, not just this one.
    ///
    /// Per account (founder, 2026-09-29): Inbox arrivals for accounts set to Inbox, arrivals anywhere
    /// for accounts set to All Mail, nothing for accounts set to None. Newest first across both, which
    /// is the order `NewMailAlerts.build` expects.
    ///
    /// EVERY account, not the sidebar's scope; except that an account a macOS Focus has paused is
    /// silent (GRE-635), shown anyway or not. Scoped, an account the sidebar was not showing never
    /// notified at all, though sync keeps downloading its mail: choosing to look at the work account
    /// silenced the personal one, which nobody chose. The per-account setting, and the Focus pause, are the
    /// controls for that now. The Dock badge stays the scope's Inbox count: it describes the window, not arrivals.
    private func announceNewMail() async {
        let settings = noteNotificationSettings()
        let byAccount = Dictionary(grouping: settings.keys) { settings[$0] ?? .defaultValue }
        var arrived: [MessageSummary] = []
        if let inbox = byAccount[.inbox] {
            arrived += (try? await store.unreadInboxMessages(arrivedAfter: newMailWatermark, accounts: Set(inbox))) ?? []
        }
        if let everywhere = byAccount[.allMail] {
            arrived += (try? await store.unreadMessages(arrivedAfter: newMailWatermark, accounts: Set(everywhere))) ?? []
        }
        arrived = arrived.filter { m in
            guard let floor = notificationFloors[m.accountId] else { return true }
            return (m.date ?? .distantPast) > floor
        }
        arrived.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        if let newest = arrived.compactMap(\.date).max() { newMailWatermark = max(newMailWatermark, newest) }
        // GRE-284 step 3: what the notification extension already bannered (it ran just before this
        // sync, the app quit or not yet up) is not announced again. After the watermark, so a skipped
        // message is never announced later either. Read only for accounts with an arrival.
        if !arrived.isEmpty {
            let bannered = Dictionary(uniqueKeysWithValues: Set(arrived.map(\.accountId)).map {
                ($0, pushHandoff.bannered($0))
            })
            arrived.removeAll { bannered[$0.accountId]?.contains($0.id) == true }
        }
        guard !arrived.isEmpty else { return }
        // The summary banner names the Inbox only when that is where all of it is.
        let alerts = NewMailAlerts.build(arrived, allInInbox: byAccount[.allMail] == nil)
        // NOT awaited. Delivering a notification means `requestAuthorization` and a round trip to a
        // system service, and this runs inside `syncNow`, which has just replaced the message list's
        // rows. Suspending the main actor there put a system call in the middle of the List's layout
        // pass, and the founder saw rows arrive collapsed to their first line until a scroll or a
        // click forced a re-measure (2026-09-22).
        //
        // A notification is a side effect of a sync, never part of it: nothing downstream waits on
        // it, and a slow notification centre must not hold up the mailbox. Detached rather than a
        // plain `Task` so it does not inherit the main actor it is being moved off.
        //
        // The watermark has already advanced above, so this cannot double-post even if it is slow.
        Task.detached { [notifications] in await notifications.notify(alerts) }
    }

    /// Re-query the list and the open conversation after a draft was saved (2026-09-22).
    ///
    /// Local only, and deliberately not `syncNow`: the draft is already in the store, written by the
    /// foundation `Composer` at save time, so this needs no network at all. Running a delta on every
    /// autosave would put a Gmail round trip behind every two seconds of typing.
    ///
    /// `refreshMessages` rather than a pane reload, so a draft saved while its own conversation is
    /// open appears without closing what is expanded or resetting any web view's scroll (GRE-449).
    public func reloadAfterDraftSave() async {
        await reloadList()
        fetchArrivedBodies(await reading.refreshMessages())
        await refreshBadges()
    }

    /// GRE-472: whether the message list has already had its one chance at keyboard focus.
    ///
    /// Held HERE rather than in `MailListView`, whose `@State` does not survive the view. `RootView`
    /// picks between `OutboxListView` and `MailListView` with an `if`, and the two branches are
    /// distinct structural identities, so draining the Outbox and clicking back into a mailbox
    /// destroys and re-creates the list with a fresh policy. It would then take focus a second time,
    /// out of the sidebar the user had just clicked: verbatim the behaviour `ListFocusPolicy` is
    /// written to prevent (review I2). The struct was right and its lifetime was wrong.
    private var listFocus = ListFocusPolicy()
    func shouldTakeListFocus(rowCount: Int) -> Bool { listFocus.shouldTakeFocus(rowCount: rowCount) }

    /// A label reconcile that was asked for while a sync was already in flight (GRE-485, review M7).
    /// Consumed by the next sync to start, whichever kind it is.
    private var wantsLabelReconcile = false

    /// The last reversible triage action, or nil (GRE-414). `RootView` registers it with the window's
    /// `UndoManager`, which is why nothing here declares ⌘Z: that key already belongs to Edit > Undo,
    /// and the responder chain is what lets compose keep its own text undo while this exists. A second
    /// claimant on one key makes one of them silently dead (GRE-183, GRE-432 lesson 2).
    private(set) var pendingUndo: TriageUndo? { didSet { pendingUndoChanged() } }

    /// How long the status line offers Undo after mail leaves the view (founder, 2026-11-10: Gmail's
    /// toast has Undo; ⌘Z alone went unnoticed). Long enough to read and reach for, as Gmail's.
    static let triageUndoDuration: Duration = .seconds(5)
    /// The Undo button this coordinator put up for `pendingUndo`, if it is still the one showing. Any
    /// other button (Undo Send, a sign-in's Cancel) clears it, and is never withdrawn by its timer.
    private var triageUndoOffer: UUID?
    /// The first line shown after that Undo went up: the action's own confirmation (review L5).
    private var triageUndoLine: String?

    /// The line beside the Undo button, for an action that takes mail out of the list on screen. Nil
    /// for one that leaves it in view (read, star, a label added), which ⌘Z still undoes.
    static func undoLine(forActionNamed name: String) -> String? {
        switch name {
        case "Archive": return "Archived"
        case "Move to Trash": return "Moved to Trash"
        case "Report Spam": return "Reported as spam"
        case "Not Spam", "Move to Inbox": return "Moved to Inbox"
        case "Move": return "Moved"
        case "Remove Label": return "Label removed"
        default: return nil
        }
    }

    private func pendingUndoChanged() {
        guard let u = pendingUndo, let line = Self.undoLine(forActionNamed: u.name) else {
            if let offer = triageUndoOffer { withdrawStatusAction(offer) }   // taken, or replaced by one with no button
            return
        }
        // Undo Send's button, or a sign-in's Cancel, keeps the slot: those are not offered again.
        if statusAction != nil, triageUndoOffer == nil { return }
        let token = UUID()
        statusAction = StatusAction(title: "Undo", message: line) { [weak self] in
            Task { await self?.undo() }
        }
        statusActionToken = token
        triageUndoOffer = token
        triageUndoLine = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.triageUndoDuration)
            guard let self, self.triageUndoOffer == token else { return }
            self.withdrawStatusAction(token)
        }
    }

    /// Reverse the last reversible action.
    ///
    /// The flush is NOT waited for or checked. GRE-414 worried that an action may already have reached
    /// Gmail by the time undo is pressed, and it turns out not to matter: the inverse is queued the
    /// same way the action was, so Gmail converges on the right state whether the first one landed or
    /// not. Nothing here needs to know which.
    public func undo() async {
        guard let u = pendingUndo else { return }
        // No redo in this pass, so an undo is not itself undoable. Cleared FIRST, so the inverse's own
        // trip through `applyStoreChange` cannot re-arm it.
        pendingUndo = nil
        // Per MESSAGE, never per thread: the action was not uniform across the thread, so neither is
        // its reverse. The writes below all go through the message ids the store reported, so an undo
        // names no target at all: it used to carry one for `applyStoreChange`'s reading-pane
        // bookkeeping, which this call has always switched off, and a batch undo has no single row to
        // name anyway.
        await applyStoreChange([], clearReadingIfSelected: false) {
            switch u.action {
            case .labels(let entries):
                for e in entries {
                    try await self.store.applyLabelChange(messageID: e.messageID, accountId: e.accountId,
                                                          add: e.add, remove: e.remove)
                }
            case .trash(let refs):
                // Each ref carries the account the FORWARD action touched (GRE-205), so a put-back's
                // undo re-trashes the same account's message even on a colliding id.
                for ref in refs { try await self.store.trash(messageID: ref.id, accountId: ref.accountId) }
            case .untrash(let entries):
                // `restoring:` rather than the plain Put Back, which files a message in the Inbox
                // whether or not it was ever there. The entry's `remove` is TRASH, which `untrash`
                // takes off by definition, so only the restore half has to be handed over.
                for e in entries {
                    try await self.store.untrash(messageID: e.messageID, accountId: e.accountId, restoring: e.add)
                }
            }
            return "Undid \(u.name.lowercased())"
        }
    }

    /// Where Copy Code writes: the general pasteboard, or a private one a test names so it never
    /// overwrites the user's clipboard (M7).
    @ObservationIgnored var loginCodePasteboard: NSPasteboard = .general

    /// Copy Code, from the row, the open message or (through the app target) a notification (GRE-571).
    public func copyLoginCode(_ code: String) {
        LoginCodeActions.copy(code, to: loginCodePasteboard)
        showStatus("Code copied.")
    }

    /// Open, from the open message's sign-in bar only (GRE-571).
    public func openLoginLink(_ url: URL) {
        guard let target = LoginCodeActions.openable(url) else { return }
        NSWorkspace.shared.open(target)
    }

    /// Show the transient "what just happened" line, replacing any current one. The clear is a
    /// cancellable task (same shape as `deselectTask`) so rapid actions restart the fade rather than
    /// letting an earlier one blank a newer message.
    func showStatus(_ text: String?, duration: Duration? = nil) {
        guard let text else { return }          // nil = implicit behavior (mark-read-on-open), stay silent
        statusClearTask?.cancel()
        if triageUndoOffer != nil, triageUndoLine == nil {
            triageUndoLine = text
            // The confirmation ("Moved 3 conversations to Trash") outlives its 1.2 s as the button's own
            // line, so the count stays readable while Undo is: the bare "Moved to Trash" read like one.
            if Self.keepsBesideUndo(text), let a = statusAction {
                statusAction = StatusAction(title: a.title, message: text, run: a.run)
            }
        }
        statusMessage = text
        let duration = duration ?? statusDuration
        statusClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { self?.statusMessage = nil }
        }
    }

    /// Put a button on the status line. It has NO clock of its own: it lives until something
    /// withdraws it.
    ///
    /// Separate from `showStatus` because the two facts have different lifetimes — sharing one clear
    /// task meant archiving anything inside the Undo Send window took the Undo away with it (review
    /// I6). But giving the button its own TIMER was the wrong half of the answer (review N3): the
    /// only thing that can say when an undo stops being offerable is the thing that ends the hold, so
    /// that is what owns it. A second timer set to the same number merely hid whether the first one
    /// worked.
    ///
    /// Returns the offer's token: whoever put a button up withdraws only that one (review L4,
    /// 2026-11-11). Unchecked, a sign-in finishing removed Undo Send's button mid-hold, and a hold
    /// ending removed a sign-in's Cancel while the browser still waited.
    @discardableResult
    private func offerStatusAction(_ action: StatusAction) -> UUID {
        let token = UUID()
        statusAction = action
        statusActionToken = token
        triageUndoOffer = nil
        triageUndoLine = nil
        return token
    }

    /// Which button is up now (`offerStatusAction`, or the triage Undo).
    private var statusActionToken: UUID?

    /// Withdraw the button without waiting for its clock, for when what it offered is no longer on
    /// offer: the undo has been taken, or the send it applied to is gone.
    ///
    /// With a token, only if that offer's button is still the one up; nil withdraws whatever is.
    private func withdrawStatusAction(_ token: UUID? = nil) {
        if let token, token != statusActionToken { return }
        statusAction = nil
        statusActionToken = nil
        triageUndoOffer = nil
        triageUndoLine = nil
    }

    // MARK: - after a send (GRE-200, GRE-201)

    /// What the compose sheet hands back once its message is durably queued. One value rather than
    /// three callbacks, because all three answers arrive at the same moment and are read together.
    public struct SendOutcome: Sendable, Equatable {
        /// Non-nil only when the user pressed Send and Archive.
        public let archiveThreadID: String?
        /// Which account `archiveThreadID` belongs to (GRE-205 bare-id scoping). Reply is reachable
        /// from any open conversation, so this is not necessarily the migrated account, and it is set
        /// from the same read as `archiveThreadID` (`ComposeModel.archiveOnSendAccountID`) so the two
        /// can never disagree.
        public let archiveAccountID: String?
        /// The outbox entry, and how long it is held for. Zero seconds means Undo Send is off and
        /// the message is already on its way.
        public let entryID: String?
        public let holdSeconds: Double
        /// What the message is, for Undo Send's menu when several sends are held at once: the To line
        /// as typed and the subject. Shown on screen only, never logged.
        public let to: String
        public let subject: String
        public init(archiveThreadID: String?, archiveAccountID: String?, entryID: String?, holdSeconds: Double,
                    to: String = "", subject: String = "") {
            self.archiveThreadID = archiveThreadID; self.archiveAccountID = archiveAccountID
            self.entryID = entryID; self.holdSeconds = holdSeconds
            self.to = to; self.subject = subject
        }
    }

    /// Runs the archive if one was asked for, offers Undo for as long as the send is held, and syncs.
    ///
    /// The archive comes FIRST so its optimistic local write is what the sync's reload sees, rather
    /// than racing it.
    public func afterSend(_ outcome: SendOutcome) async {
        // The account rides with the thread id, read from the message actually being replied to
        // (`ComposeModel.archiveOnSendAccountID`): Reply is reachable from any open conversation, so
        // Compose's own single-account default (GRE-512) does not apply to what it is REPLYING to,
        // only to where the outbound message itself is filed. A thread id with no account (should not
        // happen; the two are set together) is refused rather than guessed at `Account.migratedID`.
        if let id = outcome.archiveThreadID, let account = outcome.archiveAccountID {
            await archive(.thread(account: account, id: id))
        }
        if let entry = outcome.entryID, outcome.holdSeconds > 0 {
            armUndoSend(entry, seconds: outcome.holdSeconds,
                        title: Self.heldSendTitle(to: outcome.to, subject: outcome.subject))
        }
        await syncNow(reconcilingLabels: false)
    }

    /// Offer Undo for the length of the hold, and wake up to flush when it expires.
    ///
    /// The wake-up is what makes the delay a delay rather than a wait: `syncNow`'s flush skips a held
    /// row, so without this the message would sit until the next poll — up to 15 seconds late on a 5
    /// second hold. The poll remains the backstop if this task is lost.
    ///
    /// EACH held send has its own Undo and its own wake-up (founder, 2026-12-03, "do an undo for each
    /// send"). With one, the bar was one button for one message, so a second send inside the first's
    /// hold took the first one's Undo away and cancelled its wake-up, which sent it late. The bar still
    /// has one control: a button while one send is held, a menu of the held messages while several are.
    /// Undo Send's button, so the hold ending or an undo removes that button only (review L4).
    private var undoSendOffer: UUID?

    /// The sends still inside their hold, oldest first: each one's outbox entry, its menu title, and the
    /// task that wakes up to send it when its hold ends.
    struct HeldSend {
        let entryID: String
        let title: String
        let task: Task<Void, Never>
    }
    private(set) var heldSends: [HeldSend] = []

    /// The newest held send's wake-up (tests wait on it or cancel it).
    var undoSendTask: Task<Void, Never>? { heldSends.last?.task }

    /// The send the last sleep edge started (tests wait on it).
    private(set) var sleepSendTask: Task<Void, Never>?

    /// How long the send at a sleep edge is waited for before this coordinator stops waiting. Quitting's
    /// figure (`TerminationFlush.deadline`): macOS gives a few seconds before it sleeps. A send cut off
    /// here is not canceled; one the network did not take stays queued, past its hold, for the first
    /// flush after wake.
    static let sleepSendDeadline: Duration = .seconds(5)

    /// The Mac is going to sleep (founder, 2026-12-20): every held message goes NOW, past its hold, as
    /// at quit. The hold is a client timer, so a lid closed inside it left the message unsent until the
    /// first flush after wake, maybe the next morning. Each held send's wake-up is canceled and its Undo
    /// taken down first, because the outbox no longer holds anything for it to take back. Nothing held
    /// here, nothing done: every window reports the same edge, and the one that sent holds the sends.
    private func sendHeldBeforeSleep() {
        guard !heldSends.isEmpty else { return }
        for held in heldSends { held.task.cancel() }
        for id in heldSends.map(\.entryID) { releaseHeldSend(id) }
        sleepSendTask = Task { @MainActor in
            await Deadline.wait(Self.sleepSendDeadline) { [weak self] in
                guard let self else { return }
                self.outboxFailures = await self.outbox.flushIgnoringHolds()
                self.recomputeSyncFailures()
                await self.outboxList.load(accounts: self.scopedAccounts)
            }
        }
    }

    /// Returns once nothing is held for Undo. A held send is sent by its own wake-up here, which holds this
    /// coordinator weakly, so a closed window lets its session go only after this (memory pass follow-up,
    /// 2026-12-04). Each wake-up is waited for once, so one that ends without leaving the list cannot spin.
    public func heldSendsSettled() async {
        var waited = Set<Task<Void, Never>>()
        while let next = heldSends.first(where: { !waited.contains($0.task) }) {
            waited.insert(next.task)
            await next.task.value
        }
    }

    /// The line a queued send shows: beside Undo Send for a held one, and alone for a scripted send with
    /// no hold (GRE-655), so the two can never word it differently.
    static let sentLine = "Message sent."

    /// The bar's line while `count` sends are held.
    static func sentLine(count: Int) -> String { count > 1 ? "\(count) messages sent." : sentLine }

    /// A held message in Undo Send's menu: who it is to and what it is about, as typed.
    static func heldSendTitle(to: String, subject: String) -> String {
        let to = to.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if to.isEmpty && subject.isEmpty { return "Message with no recipient" }
        return "To \(to.isEmpty ? "no one" : to): \(subject.isEmpty ? "(no subject)" : subject)"
    }

    private func armUndoSend(_ entryID: String, seconds: Double, title: String) {
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            // The hold is over; this message's Undo would be a lie from here. Only this one's: the
            // others keep theirs until their own holds end.
            self.releaseHeldSend(entryID)
            self.outboxFailures = await self.outbox.flush()
            self.recomputeSyncFailures()
            await self.outboxList.load(accounts: self.scopedAccounts)
        }
        heldSends.append(HeldSend(entryID: entryID, title: title, task: task))
        showStatus(Self.sentLine(count: heldSends.count), duration: .seconds(seconds))
        offerUndoSend(force: true)
    }

    /// Put up Undo Send for whatever is held now, or take it down when nothing is. `force` is for a
    /// new send, which takes the bar as it always has; otherwise (a hold ending, an undo) the offer
    /// is only refreshed while it is still the button up, so it never takes the bar back from a
    /// sign-in's Cancel that replaced it.
    private func offerUndoSend(force: Bool) {
        let ours = undoSendOffer != nil && undoSendOffer == statusActionToken
        guard force || ours else { return }
        guard let newest = heldSends.last else {
            withdrawStatusAction(undoSendOffer)
            undoSendOffer = nil
            return
        }
        let line = Self.sentLine(count: heldSends.count)
        // "Undo Send", not "Undo". This app undoes a triage action on ⌘Z, so a bare Undo beside an
        // "Archived" line reads as undoing the archive.
        let choices = heldSends.count > 1
            ? heldSends.reversed().map { held in
                StatusAction.Choice(title: held.title) { [weak self] in
                    Task { @MainActor in await self?.undoSend(held.entryID) }
                }
            }
            : []
        let newestID = newest.entryID
        undoSendOffer = offerStatusAction(StatusAction(title: "Undo Send", message: line, prominent: true,
                                                       choices: choices) { [weak self] in
            Task { @MainActor in await self?.undoSend(newestID) }
        })
    }

    /// Forget one held send (its hold ended or it was undone) and refresh the offer for the rest. The
    /// bar's line counted it, so a line still saying so is taken down: the offer's own line, which
    /// counts only what is left, shows instead.
    private func releaseHeldSend(_ entryID: String) {
        guard let index = heldSends.firstIndex(where: { $0.entryID == entryID }) else { return }
        let before = Self.sentLine(count: heldSends.count)
        heldSends.remove(at: index)
        if !heldSends.isEmpty, statusMessage == before {
            statusClearTask?.cancel()
            statusMessage = nil
        }
        offerUndoSend(force: false)
    }

    // MARK: - unsubscribe (GRE-574, app/gre-574-unsubscribe-design.md)

    /// Settings > Undo Send's hold: an unsubscribe email or a scripted send is held exactly as long as
    /// a message from compose. Read from the stored setting when the coordinator is made (GRE-655 final
    /// review: a script can send before RootView's `.task` runs), then kept current by `RootView`.
    public var undoSendSeconds: Double

    /// Each account's From addresses, so an unsubscribe email goes from the alias the list mail came
    /// to (founder, 2026-11-11). Set by the window from the session's cache, which launch has already
    /// read, so remembering them here costs nothing.
    public var sendAs: any SendAsListing = NoSendAs() {
        didSet { Task { await rememberAliases() } }
    }
    private var aliasesByAccount: [String: [SendAsIdentity]] = [:]

    func rememberAliases() async {
        for account in knownAccounts {
            if let list = try? await sendAs.addresses(accountId: account.id) { aliasesByAccount[account.id] = list }
        }
    }

    /// The Unsubscribe alert. DERIVED, as `draftPendingTrash` is and for the same reason: the alert is
    /// hosted by `ConversationView`, so one whose message has left the pane, or whose pane now shows
    /// something else, is not pending, and cannot leave `isModalPresented` stuck true with nothing on
    /// screen to dismiss.
    public var unsubscribeDialog: UnsubscribeDialog? {
        guard let d = storedUnsubscribe, isStillShown(d) else { return nil }
        return d
    }
    private var storedUnsubscribe: UnsubscribeDialog?
    /// Messages whose unsubscribe is under way, so a second click cannot send a second POST or email.
    private var unsubscribing: Set<MessageRef> = []
    /// Messages unsubscribed from this session: the one-click POST was accepted, or the unsubscribe
    /// email was queued. The bar then says "Unsubscribed." instead of offering it again. In memory only
    /// (no migration): after a relaunch the bar offers it again, which is harmless, since the list
    /// treats a repeat as a no-op. Opening the sender's web page is not counted: the user still has to
    /// finish there.
    private var unsubscribed: Set<MessageRef> = []

    public func hasUnsubscribed(messageID: String, accountID: String) -> Bool {
        unsubscribed.contains(MessageRef(accountId: accountID, id: messageID))
    }

    /// Mailing-list bars closed with their × this session (founder, 2026-11-10, as Apple Mail). In memory
    /// only, like `unsubscribed`: after a relaunch the bar is back. Closing hides the bar, not the offer:
    /// the message menu still has Unsubscribe.
    private var closedUnsubscribeBars: Set<MessageRef> = []

    public func isUnsubscribeBarHidden(messageID: String, accountID: String) -> Bool {
        closedUnsubscribeBars.contains(MessageRef(accountId: accountID, id: messageID))
    }

    public func hideUnsubscribeBar(messageID: String, accountID: String) {
        closedUnsubscribeBars.insert(MessageRef(accountId: accountID, id: messageID))
    }

    /// The pane still shows what the dialog was asked over: the same target, with the message in it.
    private func isStillShown(_ d: UnsubscribeDialog) -> Bool {
        reading.target == d.paneTarget
            && reading.messages.contains(where: { $0.id == d.messageID && $0.accountId == d.accountID })
    }

    /// The selection moved (review I1): whatever Unsubscribe alert was pending belongs to what was on
    /// screen before, so it goes, rather than popping up when that newsletter is opened again later.
    private func selectionChangedForUnsubscribe() { storedUnsubscribe = nil }

    /// The bar's button and the menu item: ask first (founder, 2026-11-06). Reads the offer from the
    /// pane's own message, which is where Spam and the user's own mail were already excluded, so a
    /// request for anything the pane does not offer does nothing.
    public func requestUnsubscribe(messageID: String, accountID: String) {
        guard !unsubscribing.contains(MessageRef(accountId: accountID, id: messageID)),
              !hasUnsubscribed(messageID: messageID, accountID: accountID),
              let message = reading.messages.first(where: { $0.id == messageID && $0.accountId == accountID }),
              let offer = message.unsubscribe else { return }
        let inInbox = reading.labelChips.contains { $0.id == "INBOX" }
        // Cleaned once here, so every line that names it (the alert, "Unsubscribing from…", a
        // failure) shows the same safe text (security review M1, 2026-11-11).
        let sender = UnsubscribeDialog.shownSender(message.sender.isEmpty ? message.senderAddressDisplay : message.sender)
        let alias = SignatureChoice.addressed(in: aliasesByAccount[accountID] ?? [],
                                              addresses: (message.to + message.cc).map(\.address))
        if aliasesByAccount[accountID] == nil { Task { await rememberAliases() } }   // ready next time
        storedUnsubscribe = UnsubscribeDialog(
            messageID: messageID, accountID: accountID,
            accountEmail: alias?.email ?? knownAccounts.first { $0.id == accountID }?.email,
            sender: sender, offer: offer, paneTarget: reading.target,
            archiveTarget: inInbox ? reading.target : nil,
            stage: .confirm(offer.best),
            fromHeader: alias.map(SignatureChoice.fromHeader))
    }

    public func dismissUnsubscribe() { storedUnsubscribe = nil }

    /// A follow-up alert (the archive question, a failure) goes up only while the pane still shows what
    /// it was asked over (review I1). Otherwise it is dropped: the status line has already said how it
    /// went, and an alert surfacing later over an unrelated reopen would be a non sequitur.
    private func offerFollowUp(_ d: UnsubscribeDialog) {
        if isStillShown(d) { storedUnsubscribe = d }
    }

    /// Unsubscribe by `method`: the confirmed best one, or a failure's fallback. `dialog` is the
    /// alert's own copy, handed in by the button: dismissing the alert clears the coordinator's first.
    /// Every outcome is reported on the status line as well, so it is seen even when the user has moved on.
    public func unsubscribe(_ dialog: UnsubscribeDialog, by method: UnsubscribeOffer.Method) async {
        storedUnsubscribe = nil
        let ref = MessageRef(accountId: dialog.accountID, id: dialog.messageID)
        guard unsubscribing.insert(ref).inserted else { return }
        defer { unsubscribing.remove(ref) }
        switch method {
        case .oneClick(let url):
            showStatus("Unsubscribing from \(dialog.sender)…", duration: .seconds(40))
            let result = await oneClick.post(url)
            guard result == .done else {
                showStatus("Couldn't unsubscribe from \(dialog.sender).", duration: revertStatusDuration)
                var failed = dialog
                failed.stage = .failed(reason: UnsubscribeDialog.reason(result, url: url),
                                       fallback: dialog.offer.fallback(after: method))
                offerFollowUp(failed)
                return
            }
            unsubscribed.insert(ref)
            showStatus(UnsubscribeDialog.doneLine(method, sender: dialog.sender), duration: .seconds(4))
        case .email(let email):
            // The durable outbox and Undo Send, exactly as compose sends (`afterSend`), from the account
            // the mail came to, and from the alias it was addressed to when it was one (`fromHeader`).
            let hold = undoSendSeconds > 0 ? Date().addingTimeInterval(undoSendSeconds) : nil
            let entry: String
            do {
                entry = try await outbox.enqueue(to: email.to, cc: "", bcc: "", subject: email.subject,
                                                 text: email.body, html: nil, attachments: [], inReplyTo: nil,
                                                 references: [], threadId: nil, sendAfter: hold,
                                                 from: dialog.fromHeader, accountId: dialog.accountID)
            } catch {
                showStatus("Couldn't send the unsubscribe email.", duration: revertStatusDuration)
                return
            }
            // Queued counts as done: the outbox delivers it or reports the failure itself. An Undo Send
            // takes the email back but leaves this mark for the session (accepted; the bar is a hint).
            unsubscribed.insert(ref)
            // With a hold, `afterSend` says "Message sent." beside Undo Send; with none it says nothing,
            // so the line is ours (review M5). Shown first: `afterSend` syncs, and that can take a while.
            if undoSendSeconds <= 0 {
                showStatus(UnsubscribeDialog.doneLine(method, sender: dialog.sender), duration: .seconds(4))
            }
            await afterSend(SendOutcome(archiveThreadID: nil, archiveAccountID: nil, entryID: entry,
                                        holdSeconds: undoSendSeconds, to: email.to, subject: email.subject))
        case .web(let url):
            // Review M5: `NSWorkspace.open` can refuse (no browser, a policy); say so, and ask nothing.
            guard openURL(url) else {
                showStatus("Couldn't open the unsubscribe page.", duration: revertStatusDuration)
                return
            }
            showStatus(UnsubscribeDialog.doneLine(method, sender: dialog.sender), duration: .seconds(4))
        }
        // Founder: then offer to archive (Archive / Keep), when there is an Inbox to archive it from.
        if dialog.archiveTarget != nil {
            var done = dialog
            done.stage = .archive(method)
            offerFollowUp(done)
        }
    }

    /// The archive question's Archive: the ordinary Archive of what the pane showed, so it has its own
    /// status line and ⌘Z.
    public func archiveAfterUnsubscribe(_ dialog: UnsubscribeDialog) async {
        storedUnsubscribe = nil
        guard let target = dialog.archiveTarget else { return }
        await archive(target)
    }

    /// A compose whose send failed AFTER its window closed (GRE-512 final review, M7): the window that
    /// would have shown `.failed` is gone, so the status line says it instead. Reported by
    /// `ComposeModel.onFailedAfterClose` through the compose host.
    public func composeFailedAfterClose(_ failure: String, savedInDrafts: Bool) {
        showStatus(Self.composeFailedStatus(failure, savedInDrafts: savedInDrafts), duration: .seconds(10))
    }

    /// The status line for `composeFailedAfterClose`: the failure's first sentence (the rest of a
    /// compose failure talks to an open window: "your text is still here"), then where the message
    /// is. "Not sent" leads unless the failure already says it.
    static func composeFailedStatus(_ failure: String, savedInDrafts: Bool) -> String {
        let firstSentence: String = {
            guard let end = failure.range(of: ". ") else { return failure }
            return String(failure[..<end.lowerBound]) + "."
        }()
        let what = firstSentence.lowercased().contains("not sent") ? firstSentence
            : "Message not sent: \(firstSentence)"
        return what + (savedInDrafts ? " It is in Drafts." : " It could not be saved to Drafts.")
    }

    /// Take back a send inside its window.
    ///
    /// The answer comes from the store's atomic take-back, not from our own timer, because the two
    /// disagree exactly when it matters: the user presses Undo as the hold expires. Reporting an undo
    /// that did not happen is the one outcome worth more than the extra branch.
    ///
    /// Known and deliberate: undoing a Send and Archive does NOT bring the conversation back. The
    /// archive is a separate triage action, already applied and already flushing, and it has its own
    /// ⌘Z. Reversing it from here would mean one button undoing two things, which is worse than two
    /// buttons undoing one each.
    public static let undoRefusedAnotherCopy = "Not undone. Another copy of Farnsworth is open and may still send it. Quit both, then open one."
    public static let undoRefused = "Couldn't undo the send. It's still in the Outbox and may still go out."

    public func undoSend(_ entryID: String) async {
        heldSends.first { $0.entryID == entryID }?.task.cancel()
        releaseHeldSend(entryID)
        let outcome = await outbox.undoOutcome(id: entryID)
        await outboxList.load(accounts: scopedAccounts)
        switch outcome {
        case .done:
            showStatus("Send undone. The message is in Drafts.", duration: .seconds(4))
            await syncNow(reconcilingLabels: false)   // bring the kept draft down into Drafts
        case .tooLate:
            showStatus("Too late to undo. The message was sent.", duration: .seconds(4))
        case .refused(let anotherCopy):
            // Still queued, not sent: saying "too late" here would be false (final review I2).
            showStatus(anotherCopy ? Self.undoRefusedAnotherCopy : Self.undoRefused, duration: .seconds(8))
        }
    }

    /// Display name for a label id, from the already-loaded sidebar (no extra query). Falls back to
    /// the raw id, which is only reachable for a label the sidebar has not loaded.
    ///
    /// `account` picks WHICH account's user label: `Label_3` is a different label in each account, so a
    /// first match by id alone names whichever sorts first. Nil only where no account is known; a user
    /// label then falls back to the first match, and every user-label action passes its account (or
    /// its `UserLabel.displayName`) instead of coming here without one.
    private func labelName(_ id: String, account: String? = nil) -> String {
        for section in sidebar.sections {
            for item in section.items {
                if case .systemLabel(let lid, let name) = item, lid == id { return name }
                if case .userLabel(let label) = item, label.labelID == id,
                   account == nil || label.account == account { return label.displayName }
            }
        }
        // A category tab is a label id too, and it is NOT in the sidebar as one: `SidebarItem` models
        // it as `.category`, so the loop above cannot find it. Reachable since a rejected
        // `recategorize` has to be describable (GRE-415); `recategorize`'s own status line reads the
        // category directly and never comes through here.
        if let category = MailCategory.allCases.first(where: { $0.labelID == id }) {
            return category.displayName
        }
        return id
    }

    /// The ONE way to reload the thread list. Everything that refreshes the list — the sync tick, the
    /// manual refresh, and both halves of `applyStoreChange` — must go through here.
    ///
    /// It exists because they did not. `isSearching` was tracked but never read, so each of those paths
    /// called `list.load(selection)` unconditionally and reloaded the SIDEBAR MAILBOX over the search
    /// results: opening an unread hit (via mark-read-on-open), any triage, or simply waiting out the
    /// 15s focused sync all destroyed them. Typing-and-looking was the only interaction that survived,
    /// which is exactly why a live-verify passed it.
    ///
    /// A triaged thread deliberately STAYS in the results (Gmail behaves the same) — the results are a
    /// snapshot of a query, not a live view of a mailbox.
    private func reloadList() async {
        // The filter must not delete the row the user is reading (see `ListFilter.keeps`), and this is
        // the ONE point where rows are rebuilt, so it is the one place that has to know. Deliberately
        // refreshed here rather than mirrored on every write to `selectedTargets`: there are a dozen
        // of those, and a fact with a dozen writers is a fact that goes stale. Worst case if it ever
        // did, a row is protected for one reload too long or one too few, which is cosmetic.
        list.protectedSelection = selectedTargets
        carriedRowReleased = false
        // The coordinator's clock, so the date column and the day check in `syncNow` agree (and a test
        // can move both); production's `now` is `Date.init`.
        if isSearching {
            await list.loadSearchResults(messages: searchResultMessages, accounts: searchAccounts, now: now())
        } else if let sel = selection {
            await list.load(sel, accounts: scopedAccounts, now: now())
        } else {
            // No mailbox to restore — `start()` leaves `selection` nil when the sidebar had nothing to
            // select. Without this arm, clearing a search removed search MODE but left the result rows
            // on screen forever, and every later refresh silently did nothing too (review Minor 4).
            list.setRows([])
        }
    }

    // MARK: search (GRE-389)

    /// Live filtering while the user types: LOCAL index only. The Gmail query has quota and typing
    /// produces a keystroke burst, so the network half waits for Enter (`submitSearch`).
    /// Below this, typing is not yet a query. A one-character prefix matches most of an index (the
    /// review measured 128,766 hits for `"a"*` on a synthetic 200k mailbox), and nobody means it yet.
    /// Enter is exempt — that is explicit intent rather than a keystroke in passing.
    static let minimumAsYouTypeLength = 2

    public func searchAsYouType(_ query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= Self.minimumAsYouTypeLength else { await clearSearch(); return }
        await runSearch(trimmed, localOnly: true)
    }

    /// Enter: the full hybrid query. This one can reach Gmail AND write to the store, because showing
    /// server-only hits means ingesting mail that was never synced (see `SyncEngine.ingestMessages`).
    /// The Return-key search, which is the one that reaches Gmail.
    ///
    /// Repeats of a query already in flight are dropped (GRE-438). The generation guard in `runSearch`
    /// discards a superseded search's RESULTS, but every one of them had already cost a Gmail call, so
    /// holding Return fired one query per repeat and threw them all away. Only an IDENTICAL query
    /// coalesces: refining the text while the previous search runs must still reach Gmail, or typing a
    /// better query would silently do nothing.
    ///
    /// The check and the set have no `await` between them, so `@MainActor` makes them atomic. That is
    /// the same reasoning that makes `syncNow`'s `isSyncing` guard safe, and it is load-bearing here
    /// for the same reason.

    // MARK: - Search scope and suggestions (GRE-202)

    /// Where the next search looks: All Mail unless the toolbar's scope button narrows it to the
    /// mailbox on screen, as Apple Mail's does (founder, 2026-11-05).
    ///
    /// Changing it re-runs the current query rather than waiting for the next keystroke: the user
    /// flipping this IS the request, and leaving the old results under a new scope label would be the
    /// field saying one thing and the list showing another.
    public var searchScope: SearchScope = .allMail {
        didSet {
            guard oldValue != searchScope, !searchQuery.isEmpty else { return }
            Task { await searchAsYouType(searchQuery) }
        }
    }

    /// Whether the scope control means anything for the mailbox on screen.
    public var canScopeSearch: Bool { ScopedSearch.isAvailable(for: selection) }

    /// Where a search from here looks, by name ("Inbox", "All Mail"), for the toolbar title.
    public var searchPlace: String { ScopedSearch.place(scope: searchScope, mailbox: selection) }

    /// What to offer under the field for what is typed so far.
    ///
    /// Label names come from the sidebar and senders from the rows on screen — both already in
    /// memory, so typing costs no query. Completing from what is VISIBLE rather than from the whole
    /// mailbox is a real limit and the honest one: a sender the user has not seen in this mailbox is
    /// not something the app can offer without a search of its own.
    public var searchSuggestions: [SearchSuggestion] {
        SearchSuggestions.suggestions(for: searchQuery,
                                      labels: sidebar.sections.flatMap(\.items).compactMap {
                                          if case .userLabel(let label) = $0 { return label.name }
                                          return nil
                                      },
                                      senders: recentSenders())
    }

    /// Addresses from the rows currently listed, newest first and deduplicated.
    private func recentSenders() -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for row in list.rows {
            for person in row.participants where !person.address.isEmpty {
                // The address AS WRITTEN. `Person.address` is already the display form; the
                // normalised one is lowercased and must never be shown or copied (GRE-480).
                if seen.insert(person.address.lowercased()).inserted { out.append(person.address) }
            }
            if out.count >= 40 { break }
        }
        return out
    }

    public func submitSearch(_ query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != inFlightServerSearch else { return }
        inFlightServerSearch = trimmed
        defer { inFlightServerSearch = nil }
        await runSearch(query, localOnly: false)
    }

    /// The accounts a search reads. The scope, except that searching INSIDE a user label searches only
    /// that label's account: `ScopedSearch` adds `label:"Label_3"`, and in another account that id is a
    /// different label, so a unified search would return the other account's unrelated mail as matches.
    /// Searching All Mail from the same mailbox is not narrowed.
    private var searchAccounts: Set<String> {
        guard searchScope == .currentMailbox, let selection else { return scopedAccounts }
        return selection.accounts(within: scopedAccounts)
    }

    /// The server-side query currently in flight, or nil. See `submitSearch`.
    private var inFlightServerSearch: String?

    private func runSearch(_ query: String, localOnly: Bool) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { await clearSearch(); return }   // blank is not a search
        // The scope is a query TRANSFORMATION rather than a parameter, so both halves of the hybrid
        // search get it for free: `searchLocal` understands `label:` and Gmail understands it
        // natively (GRE-202). A second code path through the store and a third through the API is
        // what this avoids.
        let scoped = ScopedSearch.query(trimmed, scope: searchScope, mailbox: selection)
        searchGeneration += 1
        let generation = searchGeneration
        // Only the Enter search can be slow enough to be worth announcing: the as-you-type half is
        // local FTS with no network in it.
        if !localOnly { searchActivity = .running }
        guard let found = try? await search.search(scoped, localOnly: localOnly, accounts: searchAccounts) else {
            // Offline, or a Gmail error. Deliberately leave the list alone: an empty list here would
            // read as "no matches", which is a different and false statement. But SAY so, or the user
            // cannot tell a failed search from a search that never ran (GRE-436).
            if generation == searchGeneration { searchActivity = .failed }
            return
        }
        // GATED ON `localOnly`, not on `generation` (GRE-205 fix wave I3, corrected in the fix-wave
        // re-review). A HYBRID search genuinely ran its own account fan-out, so what it found about
        // account health is true regardless of whether ITS results ever reach the screen -- that is
        // why this write is NOT gated on `generation` the way the rows below are: a search a later
        // keystroke goes on to supersede still ran the fan-out and still learned something real.
        //
        // A LOCAL (as-you-type) search runs no fan-out at all -- `LiveSearch.search`'s `localOnly`
        // branch never calls `AccountFanOut`, so `found.failures` is unconditionally `[]` -- and
        // `searchAsYouType` calls this on every keystroke of two characters or more while a search is
        // active. Writing that empty array here unconditionally overwrote a real hybrid failure the
        // moment the user typed one more character: submit, account B's token fails, `syncFailures`
        // correctly names it, then the very next keystroke's local search silently cleared it. Absent
        // is not the same as clean, and a local search has no opinion to report.
        //
        // `SearchOutcome` cannot express "no report" versus "a clean report" without a signature
        // change (both are an empty `failures` array), so the gate belongs HERE, at the one call site
        // that knows which kind of search just ran, rather than trying to encode it in the type. Do
        // not "simplify" this by having the local branch return something instead.
        if !localOnly {
            searchFailures = found.failures
            recomputeSyncFailures()
        }
        guard generation == searchGeneration else { return }   // a newer keystroke superseded this one
        // **Claim the search state HERE, before the row build's suspension point.** GRE-487.
        //
        // It used to sit below the `await list.searchRows(...)`, and that window is the whole defect.
        // Any concurrent reload — a mode switch, a sync tick, a triage — rebuilds from
        // `searchResultMessages`, so during that window a reload would rebuild the PREVIOUS query's
        // matches and label them with the new query. Worse, this method would then DECLINE to correct
        // it: the mode guard below returns without assigning rows whenever the switch has moved the
        // mode underneath, which is exactly the case a mode switch creates.
        //
        // Observed only on CI, never in eight consecutive local full runs, because the window is
        // microseconds wide and needs a contended machine to land in.
        searchActivity = .idle
        isSearching = true
        searchResultMessages = found.messages
        searchTruncatedAt = found.truncatedAt
        searchGmailFailed = !localOnly && !found.failures.isEmpty
        selectedTargets = []
        reading.clear()
        // Build the rows, then re-check. Loading and assigning in one call left two suspension points
        // inside the guarded region, so two searches could both pass the guard above and race to
        // assign — the same bug one await further down (review I-2).
        // `searchRows` reads the list's mode before its first await, so it builds in this one.
        let mode = list.mode
        await beforeSearchRowsBuild?()
        let rows = await list.searchRows(messages: found.messages, accounts: searchAccounts)
        // No `await` between this guard and the assignment below: @MainActor makes the block atomic,
        // which is the same reasoning that makes `isSyncing` and `saveDraftNow` safe.
        guard generation == searchGeneration else { return }
        // A switch between conversations and messages while the rows were built leaves them the wrong
        // kind, so only the rows are dropped (final review, M1). The search itself is kept above: the
        // switch's reload, and every reload after it, rebuild from those ids — which is only correct
        // because those ids are now written BEFORE any reload can read them.
        guard mode == list.mode else { return }
        list.setRows(rows)
    }

    /// Leave search and restore the selected mailbox.
    public func clearSearch() async {
        // The bump must happen BEFORE the guard. Clearing while the first search is still on the wire
        // hit the `guard isSearching` and returned having superseded nothing, so that search then
        // switched search mode ON against a field the user had already emptied, with no way back
        // (review I-1).
        searchGeneration += 1
        searchActivity = .idle
        // NOT `searchQuery`: this runs when the query is merely too short to search on, and emptying
        // the field under the user's cursor as they type the second character would be its own bug.
        // Only picking a mailbox clears the field.
        guard isSearching else { return }
        isSearching = false
        searchResultMessages = []
        searchTruncatedAt = nil
        searchGmailFailed = false
        selectedTargets = []
        reading.clear()
        list.resetPaging()
        await reloadList()
    }

    // MARK: paging (founder-approved 2026-09-28)

    /// The selected targets the list currently shows: what a reset carries (`MailListModel.carried`).
    /// A selected target with no row (it already left the mailbox) is not carried back into it.
    private var listedSelection: Set<MailTarget> {
        selectedTargets.filter { list.rowsByID[$0] != nil }
    }

    /// The user scrolled the message list (`ListScrollObserver`): the automatic-paging budget refills.
    public func listScrolled() { list.userScrolled() }

    /// Load More, offered when automatic paging has spent its budget (`MailListModel.pagingStalled`).
    public func loadMoreRequested() async {
        list.refillAutoPages()
        await loadMore()
    }

    /// The next page of the current mailbox: the limit rises by `MailListModel.pageSize` and the list
    /// reloads through `reloadList`, the one reload path, so the filter and the protected selection
    /// apply exactly as on any other reload. Called when a row near the end appears.
    ///
    /// Only when the last load filled its page (`mayHaveMore`), never during a search (its results are
    /// not paged) and never for the Outbox. Two rows appearing together call this twice; the first
    /// claim clears `mayHaveMore` synchronously, so the second finds nothing and the limit rises once.
    /// A mailbox switch, scope, mode or filter change during the load resets the limit and starts a
    /// newer load, and `MailListModel`'s generation drops this one's rows, so it can never land stale.
    ///
    /// A page that adds no visible row (a filter hiding all of it) fires no new trigger, so this keeps
    /// going while that is so. What bounds it, and every other page nobody scrolled to, is the model's
    /// automatic-paging budget (`MailListModel.autoPagesLeft`): one per reset, refilled only by a scroll
    /// or Load More, so the view's repeated triggers cannot each start a fresh allowance (review I1).
    public func loadMore() async {
        while true {
            guard !isSearching, let sel = selection, sel != .outbox else { return }
            let before = list.rows.count
            guard list.claimNextPage() else { return }
            await reloadList()
            // Anything else, including a switch while this page loaded, ends the chain.
            guard selection == sel, !isSearching, list.rows.count == before else { return }
        }
    }

    // MARK: bulk triage (GRE-194)

    /// The selection in the order the LIST shows it.
    ///
    /// Ordered, because a `Set` is not, and a batch that writes and reports in an arbitrary order is a
    /// batch whose tests pass or fail by luck.
    ///
    /// A selected target with NO row is kept, at the end, and that is deliberate rather than tidy.
    /// `MailboxActionAvailability` is explicit that the two are different questions: a thread selected
    /// in search results, or one that has just left the current mailbox, has a target and no row, and
    /// triage must still work on it. Filtering those out would silently make a bulk action a no-op on
    /// exactly the rows the user could still see when they pressed it.
    public var orderedSelection: [MailTarget] { ordered(selectedTargets) }

    /// Any set of targets in list order, then any unlisted ones in a stable order. `orderedSelection` is
    /// this over the selection; the list's right-click menu (GRE-523) is this over the set AppKit hands
    /// it. One scan of the list, which is fine ONCE per menu opened and is why the menu must never be
    /// built per row again (see `MailListView`).
    func ordered(_ targets: Set<MailTarget>) -> [MailTarget] {
        let listed = list.rows.map(\.id).filter(targets.contains)
        let unlisted = targets.subtracting(listed).sorted { $0.transferString < $1.transferString }
        return listed + unlisted
    }

    /// The rows behind `orderedSelection`, which is what the direction rules read.
    ///
    /// A lookup per selected target, then list order from `indexByID`: O(selection), never a scan of the
    /// loaded rows (perf P7: this ran about twenty times per selection change, 271 us each at 3,300 rows).
    var selectionRows: [MailRow] {
        let found = selectedTargets.compactMap { target in
            list.indexByID[target].map { (index: $0, row: list.rows[$0]) }
        }
        return found.count < 2 ? found.map(\.row) : found.sorted { $0.index < $1.index }.map(\.row)
    }

    /// The rows behind an arbitrary target list, so a context menu's captions describe what it will
    /// actually do rather than what the selection would.
    ///
    /// A lookup per target, never a scan of the list: this used to run inside EVERY row's context menu,
    /// where a scan made one list update quadratic (see `MailListModel.rowsByID`). In `targets`' order,
    /// which for a selection is `orderedSelection`'s, i.e. list order.
    func rows(for targets: [MailTarget]) -> [MailRow] {
        var seen = Set<MailTarget>()
        return targets.compactMap { seen.insert($0).inserted ? list.rowsByID[$0] : nil }
    }

    public func archiveSelection() async { await archive(orderedSelection) }

    public func archive(_ targets: [MailTarget]) async {
        guard !targets.isEmpty else { return }
        await mutate(targets, add: [], remove: ["INBOX"], clearReadingIfSelected: true,
                     status: BulkTriage.status("Archived", count: targets.count, mode: list.mode),
                     undoName: "Archive")
    }

    /// Absolute, not a toggle. Every selected row ends up in the state named.
    public func markSelection(read: Bool) async { await markRead(orderedSelection, read: read) }

    public func markRead(_ targets: [MailTarget], read: Bool) async {
        guard !targets.isEmpty else { return }
        await mutate(targets, add: read ? [] : ["UNREAD"], remove: read ? ["UNREAD"] : [],
                     status: BulkTriage.status("Marked", read ? "read" : "unread",
                                               count: targets.count, mode: list.mode),
                     undoName: read ? "Mark as Read" : "Mark as Unread")
    }

    /// Absolute, not a toggle — and ASYMMETRIC, which is GRE-427's rule and not a convenience.
    ///
    /// Gmail's thread star is a UNION over the conversation's messages, verified live. So starring
    /// writes ONE label, to the newest visible message, exactly as the row star and the drag-to-Starred
    /// route do; and UNSTARRING has to sweep every message, because one survivor keeps the conversation
    /// starred while the button says otherwise.
    ///
    /// The first cut of this ran both directions through `mutate`, whose thread path writes the label
    /// to every message. That is GRE-434 verbatim, the two thread-star routes disagreeing, and it
    /// changed SINGLE-selection behaviour too: ⇧⌘L on one conversation went from one `messages.modify`
    /// to N, and drew a filled star on every message in the pane. Both star tests missed it because
    /// their fixture gave every thread ONE message, where the two writes are identical (review I3, T1).
    public func setSelectionStarred(_ on: Bool) async { await setStarred(orderedSelection, on) }

    public func setStarred(_ targets: [MailTarget], _ on: Bool) async {
        guard !targets.isEmpty else { return }
        guard on else {
            await mutate(targets, add: [], remove: ["STARRED"],
                         status: BulkTriage.status("Unstarred", count: targets.count, mode: list.mode),
                         undoName: "Unstar")
            return
        }
        await applyStoreChange(targets, clearReadingIfSelected: false) {
            var starred: [MessageRef] = []
            var failed = false   // per target, as in `trash`
            for target in targets {
                do { starred += try await self.storeStar(target) } catch { failed = true; break }
            }
            if let undo = TriageUndo(action: .labels(starred.map {
                TriageUndo.MessageUndo(accountId: $0.accountId, messageID: $0.id, add: [], remove: ["STARRED"])
            }), name: "Star") {
                self.pendingUndo = undo
            }
            guard !failed else { return Self.storeFailureLine(anyLanded: !starred.isEmpty) }
            return BulkTriage.status("Starred", count: targets.count, mode: self.list.mode)
        }
    }

    /// Mark or unmark Gmail's IMPORTANT on these targets (GRE-524). ABSOLUTE, like every bulk verb, and
    /// on EVERY message of a conversation, as Gmail's own conversation action does (unlike the star,
    /// which lives on the newest message). Through `mutate`, so ⌘Z reverses exactly what changed and an
    /// already-important message stays important. In the Important mailbox an unmark takes the row
    /// out, and the selection prune after the reload takes its selection too.
    public func setImportant(_ targets: [MailTarget], _ on: Bool) async {
        guard !targets.isEmpty else { return }
        await mutate(targets, add: on ? ["IMPORTANT"] : [], remove: on ? [] : ["IMPORTANT"],
                     status: BulkTriage.status("Marked", on ? "as important" : "as not important",
                                               count: targets.count, mode: list.mode),
                     undoName: on ? "Mark as Important" : "Mark as Not Important")
    }

    /// Ensure one target is starred, and report which messages that actually moved, each with the
    /// account it moved in (GRE-205): a bulk star over the unified view can span accounts, so a flat
    /// list of ids would not say whose Gmail each one belongs to when `setStarred` builds its undo.
    ///
    /// A thread goes through `starThread`, which writes the label to the newest VISIBLE message and
    /// returns nil when the conversation is already starred, so it is idempotent and an absolute write
    /// can be built from it. A message is starred directly.
    private func storeStar(_ target: MailTarget) async throws -> [MessageRef] {
        switch target {
        case .thread(let account, let id):
            return try await store.starThread(id, accountId: account, showingTrash: showingTrash)
                .map { [MessageRef(accountId: account, id: $0)] } ?? []
        case .message(let account, let id):
            let delta = try await store.applyLabelChange(messageID: id, accountId: account,
                                                          add: ["STARRED"], remove: [])
            return delta.isEmpty ? [] : [MessageRef(accountId: account, id: id)]
        }
    }

    /// Additive, the way the single-row `applyLabel` is: everything else about the rows is unchanged.
    /// "Move to Inbox" over the selection.
    public func moveSelectionToInbox() async { await moveToInbox(orderedSelection) }

    public func moveToInbox(_ targets: [MailTarget]) async {
        guard !targets.isEmpty else { return }
        // No `clearReadingIfSelected`, matching the single-row `moveToInbox` it replaces. The two
        // differed in exactly this argument, so the same action blanked the pane from one surface and
        // not the other (review M3). The selection prune in `applyStoreChange` covers the case where
        // the row genuinely leaves the list.
        await mutate(targets, add: ["INBOX"], remove: ["SPAM", "TRASH"],
                     status: BulkTriage.status("Moved", "to Inbox", count: targets.count, mode: list.mode),
                     undoName: "Move to Inbox")
    }

    /// "Move to <label>" over the selection: apply the label AND remove the one being moved out of,
    /// which is the source mailbox and not merely INBOX (GRE-392). The source still comes from
    /// `selection` rather than from an argument, so no caller can pass the wrong one.
    ///
    /// Private: a bare id does not say whose label it is. `move(_:to:)` is the entry point, and
    /// passes the name to caption with so the status names the label actually written.
    ///
    /// Takes its targets (GRE-523): the list's right-click menu acts on the row under the pointer when
    /// that row is outside the selection. The source mailbox is still `selection`, because it is where
    /// the user is standing whichever rows they act on.
    private func move(_ targets: [MailTarget], toLabelID labelID: String, named name: String) async {
        guard !targets.isEmpty else { return }
        var remove = ["INBOX"]
        if let source = moveSourceLabelID, source != labelID {
            remove.append(source)
        }
        await mutate(targets, add: [labelID], remove: remove, clearReadingIfSelected: true,
                     status: BulkTriage.status("Moved", "to \(name)",
                                               count: targets.count, mode: list.mode),
                     undoName: "Move")
    }

    /// The Label menu over the selection, with a USER label. The only way the toolbar and menu-bar
    /// Label menus apply a user label: see `applyLabel(_:label:)` for why the account matters.
    public func applyLabelToSelection(_ label: UserLabel) async {
        await applyLabel(orderedSelection, label: label)
    }

    /// Apply one account's user label to mail, or refuse.
    ///
    /// Gmail assigns user-label ids per mailbox, so `Label_3` is "Travel" in one account and "Receipts"
    /// in another. The store links a label by id to the message's OWN account (`MailStore.link`), so
    /// putting second's "Receipts" on primary's mail used to write primary's "Travel" instead, locally
    /// and on the wire. A message can only carry its own account's labels, so mail from any other
    /// account makes the whole action a refusal rather than a half-application: the user asked for one
    /// label on this selection, and there is no label that is that for all of it.
    ///
    /// Returns whether every target ends up carrying the label, whether because the write landed or
    /// because a target already carried it (nothing needed writing) -- `MutateOutcome.appliedToEveryTarget`
    /// (GRE-511 final review item 2). False means at least one target does NOT carry the label now:
    /// either `belong` refused the whole call outright (a cross-account mismatch, or a store error), or
    /// `mutate` failed every target, or `mutate` failed PARTWAY through (some targets got it, some did
    /// not -- `mutate`'s own status line already names that case and says to press ⌘Z for what did not).
    /// False never distinguishes those from each other; a caller that needs to is not this one today.
    ///
    /// `@discardableResult` because most callers don't read it any more: GRE-511 Task 3 made "New label
    /// and apply" group the selection by account BEFORE ever calling this, so every call already knows
    /// `label.account` matches every target it is passing (`createLabel`'s per-account groups,
    /// `applyLabelToSelection`'s whole selection under one label). Kept returning the Bool for that
    /// future caller, and now also for its own honesty (GRE-514): the account check passing is not the
    /// same as the write landing, since `mutate` can still fail every target (a label id with no row for
    /// this account, for one -- a stale sidebar entry or a race with a delete elsewhere). This used to
    /// return `true` unconditionally once `belong` passed, regardless of what `mutate` actually wrote, so
    /// a write that failed entirely still reported success.
    @discardableResult
    public func applyLabel(_ targets: [MailTarget], label: UserLabel) async -> Bool {
        guard !targets.isEmpty, await belong(targets, to: label) else { return false }
        return await mutate(targets, add: [label.labelID], remove: [],
                            status: BulkTriage.status("Labeled \(label.displayName)",
                                                      count: targets.count, mode: list.mode),
                            undoName: "Label")
    }

    /// A single target with a user label, applying the same account rule as the Label menu.
    ///
    /// No production caller since label-polish item 1: a sidebar drop (GRE-374), single target or
    /// several, now goes through `applyDroppedTargets`, which sends a `.userLabel` drop to the BULK
    /// `applyLabel(_:label:)` above instead, so a drag mixing accounts can be refused as one decision.
    /// Kept for its tests (`LabelCollisionTests`, `TriageUndoTests`, `MessageTargetTriageTests`), which
    /// exercise the single-target account check and undo directly without going through a batch.
    public func applyLabel(_ target: MailTarget, label: UserLabel) async {
        guard await belong([target], to: label) else { return }
        await mutate(target, add: [label.labelID], remove: [],
                     status: "Labeled \(label.displayName)", undoName: "Label")
    }

    /// Gmail's system label ids, the same in every account. The only ids the bare-id label actions
    /// accept: a USER label id (`Label_3`) names a different label in each account, so it must arrive
    /// as a `UserLabel` and pass `belong`.
    static func isSystemLabelID(_ id: String) -> Bool {
        ["INBOX", "SPAM", "TRASH", "UNREAD", "STARRED", "IMPORTANT", "SENT", "DRAFT", "CHAT"].contains(id)
            || id.hasPrefix("CATEGORY_")
    }

    /// "Move to" a user label over the selection. Refused whole, the same way, before anything is
    /// written: the move also REMOVES the source mailbox, so a half-refusal would archive mail that
    /// was never labelled.
    public func moveSelection(to label: UserLabel) async { await move(orderedSelection, to: label) }

    /// The same move over named targets (GRE-523), which is what `moveSelection(to:)` now is.
    public func move(_ targets: [MailTarget], to label: UserLabel) async {
        guard !targets.isEmpty, await belong(targets, to: label) else { return }
        await move(targets, toLabelID: label.labelID, named: label.displayName)
    }

    /// Whether every target is mail of `label`'s account; says why when not.
    ///
    /// Read straight off each target rather than looked up (GRE-205 bare-id scoping): `MailTarget`
    /// carries its own account now, so there is no ambiguous id to resolve and nothing here can throw.
    /// `sawStoreError` is passed `false` unconditionally for that reason; `classifyLabelOwnership`
    /// keeps the parameter regardless, since it is still a real answer the pure function has to give
    /// and it stays covered by its own direct tests (`LabelCollisionTests`).
    ///
    /// Before this, the account was looked up per target with a bare-id read (a since-deleted
    /// `store.messages(inThread:)` and a since-deleted lowest-account guess keyed off the message),
    /// which on a colliding id could return the WRONG account's mail as evidence for or against the
    /// very check meant to protect it -- the same defect this whole slice exists to close, reached
    /// from inside its own guard.
    private func belong(_ targets: [MailTarget], to label: UserLabel) async -> Bool {
        let owners = Set(targets.map(\.accountId))
        guard let refusal = Self.classifyLabelOwnership(owners: owners, sawStoreError: false,
                                                         label: label, knownAccounts: knownAccounts) else {
            return true
        }
        showStatus(refusal, duration: .seconds(4))
        return false
    }

    /// The pure half of `belong`: given what the reads found -- or that at least one of them failed
    /// outright -- which refusal applies, or nil when the label may be applied. A store error and a
    /// genuine cross-account mismatch get DIFFERENT messages: the mismatch message asserts something
    /// specific about whose mail this is, which is not true when the read that would establish that
    /// never completed. A store error wins even when the owners that DID resolve happen to match --
    /// the reads that failed are still unresolved, not evidence in favour.
    static func classifyLabelOwnership(owners: Set<String>, sawStoreError: Bool, label: UserLabel,
                                       knownAccounts: [Account]) -> String? {
        guard !sawStoreError else {
            return "Couldn't check which account this mail belongs to."
        }
        guard owners != [label.account] else { return nil }
        let whose = SidebarModel.suffix(for: label.account, accounts: knownAccounts)
        return "\(label.name) is a label in \(whose). Mail from another account can't carry it."
    }



    // MARK: triage
    //
    // Every action takes a `MailTarget` (GRE-448 §7.3): a whole conversation, or one message with
    // threading off. Only the `store…` helpers under "target -> store" turn a target into a store call,
    // one switch per kind of change, so no action can reach the wrong level by itself.

    public func archive(_ target: MailTarget) async {
        await mutate(target, add: [], remove: ["INBOX"], clearReadingIfSelected: true,
                     status: "Archived", undoName: "Archive")
    }

    /// Remove a label from a conversation or message using its chip in the header (GRE-447 spec §8.4).
    /// "Inbox ×" is Archive exactly, so it shares Archive's status text and list behaviour.
    public func removeLabel(_ target: MailTarget, labelID: String, account: String? = nil) async {
        guard labelID != "INBOX" else {
            await archive(target)
            return
        }
        // Removing the label you are viewing takes the row out of this list, the way archiving from
        // the Inbox does, so the pane clears too.
        var isViewingThatLabel = false
        if case .userLabel(let label) = selection { isViewingThatLabel = label.labelID == labelID }
        await mutate(target, add: [], remove: [labelID],
                     clearReadingIfSelected: isViewingThatLabel,
                     status: "Removed \(labelName(labelID, account: account))", undoName: "Remove Label")
    }

    /// A label chip's × in the conversation header. Acts on `reading.target`, the conversation on
    /// screen, and never on `selectedTarget`: the selection moves the moment a row is clicked, but the
    /// pane changes only when that thread's load commits, after its bodies are fetched. The chip lives
    /// inside the displayed conversation, so in that window reading the selection archived the thread
    /// still loading and left the one on screen untouched (GRE-447 final review, I1).
    /// The reading pane's spam bar (GRE-523): Not Spam on the conversation it is drawn over. The PANE's
    /// target, not the selection, which can already point at a newer row whose load has not committed
    /// (GRE-447), and the conversation rather than the one message: that is what ⇧⌘J and Gmail's own
    /// Not spam rescue, and the list row the user sees is the conversation's.
    public func notSpamOpenConversation() async {
        guard let target = reading.target else { return }
        await perform(SpamAction.notSpam, on: [target])
    }

    public func removeLabelFromOpenConversation(labelID: String) async {
        guard let target = reading.target else { return }
        // The open mail's account names the chip: a label id alone can be another account's label.
        await removeLabel(target, labelID: labelID, account: reading.accountID)
    }

    /// Direction is decided by the STORE, inside the transaction that applies it — not read from
    /// `list.rows` here, which is what let two rapid presses fire the same direction twice.
    public func toggleStar(_ target: MailTarget) async {
        // The scope comment that used to sit here still applies: `.newestMessage` because
        // Gmail's thread star is a UNION (GRE-427, verified live).
        await toggle(target, labelID: "STARRED", scope: .newestMessage,
                     status: { $0 ? "Starred" : "Unstarred" },
                     undoName: { $0 ? "Star" : "Unstar" })
    }
    /// The MESSAGE-level star, for the conversation view. Gmail desktop stars a thread from the list
    /// and an individual message from inside it; both write the same per-message `STARRED` label, so
    /// the thread row lights up too (its `labelIds` are the union over the thread).
    ///
    /// The pane is refreshed in place rather than reloaded — see `ReadingPaneModel.reloadThreadState`.
    ///
    /// Takes the pane's target from `reading.target` for the same reason as
    /// `removeLabelFromOpenConversation`: the star is drawn inside the conversation on screen, and the
    /// selection can already point at a newer thread whose load has not committed. With threading off
    /// the pane holds one message, so that target may be the message rather than a thread. It is only
    /// `applyStoreChange`'s bookkeeping, and nothing is cleared; the store write is keyed on `messageID`
    /// alone (review M5).
    ///
    /// `accountId` comes from the caller (`ConversationView` reads `message.accountId`, GRE-205 final
    /// review unification -- the message being starred, not the pane's own loaded account) rather than
    /// from a lookup: GRE-205 bare-id scoping means a bare `messageID` cannot say whose Gmail to write.
    public func toggleStarInOpenConversation(messageID: String, accountId: String) async {
        guard let target = reading.target else { return }
        await applyStoreChange(target, clearReadingIfSelected: false) {
            let on = try await self.store.toggleLabel(messageID: messageID, accountId: accountId, labelID: "STARRED")
            // This path was the one star route with no undo (founder, 2026-09-22: "select and star a
            // message and press ⌘Z, nothing happens"). It knows exactly which message moved, so it
            // needs nothing reported back.
            self.pendingUndo = TriageUndo(
                action: .labels([TriageUndo.MessageUndo(accountId: accountId, messageID: messageID,
                                                        add: on ? [] : ["STARRED"],
                                                        remove: on ? ["STARRED"] : [])]),
                name: on ? "Star" : "Unstar")
            return on ? "Starred message" : "Unstarred message"
        }
    }

    public func toggleRead(_ target: MailTarget) async {
        await toggle(target, labelID: "UNREAD", scope: .allMessages,
                     status: { $0 ? "Marked unread" : "Marked read" },
                     undoName: { $0 ? "Mark as Unread" : "Mark as Read" })
    }

    /// Add a label to a conversation or a message (GRE-374: drag-and-drop onto a sidebar label).
    /// Additive: everything else is unchanged; the label lives in Gmail's data model (A-001). Dropping
    /// onto All Mail archives instead (remove INBOX) and onto Trash trashes; both handled by the sidebar
    /// drop.
    ///
    /// SYSTEM labels only (`isSystemLabelID`). A user label id is refused here, not applied: it carries
    /// no account, and the store would link whichever label of the message's own account shares it.
    /// User labels go through `applyLabel(_:label:)`.
    public func applyLabel(_ target: MailTarget, labelID: String) async {
        guard Self.isSystemLabelID(labelID) else {
            showStatus("Couldn't apply that label: it isn't identified by account.")
            return
        }
        // STARRED on a CONVERSATION is one label on the newest message, not one per message (GRE-434).
        // Gmail's thread star is a union (verified live, GRE-427), so the general per-message write used
        // for user labels would fire N `messages.modify` calls and leave the conversation showing N
        // filled stars where the row star shows one. A message target is unaffected: starring one
        // message is exactly what it asks for.
        if labelID == "STARRED", case .thread(let account, let threadID) = target {
            await applyStoreChange(target, clearReadingIfSelected: false) {
                // The id, not a yes or no: a drop onto Starred is as undoable as any other star, and
                // this route armed nothing at all until the whole-branch review (I1).
                guard let starred = try await self.store.starThread(threadID, accountId: account,
                                                                    showingTrash: self.showingTrash) else { return nil }
                self.pendingUndo = TriageUndo(
                    action: .labels([TriageUndo.MessageUndo(accountId: account, messageID: starred,
                                                            add: [], remove: ["STARRED"])]),
                    name: "Star")
                return "Starred"
            }
            return
        }
        await mutate(target, add: [labelID], remove: [],
                     status: labelID == "STARRED" ? "Starred" : "Labeled \(labelName(labelID))",
                     undoName: labelID == "STARRED" ? "Star" : "Label")
    }

    /// A sidebar drop (GRE-374), for one target or several dragged at once (label-polish item 1).
    ///
    /// A USER label routes the WHOLE batch through the bulk `applyLabel(_:label:)`, the same call the
    /// Label menu makes, so a drag mixing accounts is refused as ONE decision with one status line --
    /// exactly like the menu. `SidebarView` used to spawn one `Task` per dragged target, so a mixed
    /// drag labelled the matching account's rows and refused the rest independently, one status line
    /// per target with only the last one left on screen: the same selection, two different outcomes
    /// depending on which control moved it.
    ///
    /// Every other drop target has no such account identity to protect: a system label id is the same
    /// in every account, and archiving or trashing a message never depends on which OTHER messages
    /// moved with it. Those keep applying independently, target by target, which is what
    /// `dropAction`/`sidebarRow` in `SidebarView` used to do inline; this is just where that decision
    /// now lives, so it can be tested without rendering `.dropDestination`.
    public func applyDroppedTargets(_ targets: [MailTarget], onto item: SidebarItem) async {
        guard !targets.isEmpty else { return }
        switch item {
        case .userLabel(let label):
            await applyLabel(targets, label: label)
        // The bulk verbs, once for the whole drop (review 2-actions-undo #2): a loop over the single-row
        // ones was one action per row, each overwriting the one Undo slot, so Undo put back only the
        // last row, with a list reload and a network flush per row (`applyStoreChange`).
        case .systemLabel("TRASH", _):
            _ = await trash(targets)
        case .allMail:
            await archive(targets)
        case .systemLabel("STARRED", _):
            await setStarred(targets, true)
        case .systemLabel("IMPORTANT", _):
            await setImportant(targets, true)
        case .systemLabel("INBOX", _):
            // Move to Inbox, which takes SPAM and TRASH off too (review 2-actions-undo #3): adding INBOX
            // alone left a dropped Spam or Trash row where it was, in Gmail too, while the status line
            // said "Labeled Inbox".
            await moveToInbox(targets)
        default:
            break   // Sent/Drafts/Spam/Outbox/category: not a drop target (see SidebarView.acceptsDrop)
        }
    }

    /// Move an archived conversation or message back to the Inbox (the Gmail "Move to Inbox" action).
    /// Adds INBOX. Shown in the toolbar when the selected row isn't in the Inbox (e.g. viewing All Mail).
    public func moveToInbox(_ target: MailTarget) async {
        // Same mutation as `applyLabel(INBOX)`, spelled out so the status reads "Moved to Inbox"
        // rather than "Labeled Inbox".
        // Removes SPAM as well as adding INBOX: "Move to Inbox" on a spam thread has to actually LEAVE
        // Spam, or it is the same silent no-op ⇧⌘J used to be (Gmail keeps filing it under Spam while
        // both labels are present). Removing an absent label is a Gmail no-op, so the ordinary
        // un-archive path from All Mail is unaffected.
        // TRASH comes off for the same reason as SPAM, and it is what makes dragging a trashed thread
        // onto the Inbox do anything at all (GRE-481). Removing an absent label is a Gmail no-op, so
        // the ordinary un-archive path from All Mail is still unaffected.
        await mutate(target, add: ["INBOX"], remove: ["SPAM", "TRASH"], status: "Moved to Inbox",
                     undoName: "Move to Inbox")
    }

    /// Move a conversation or a message to a label (GRE-388 "Move to"): apply the label AND remove it
    /// from wherever it is being moved OUT of. That is Gmail's "move" semantic, distinct from the
    /// additive `applyLabel` (drag-to-a-label). Clears the reading pane if it is the selected row,
    /// since it leaves the current view.
    ///
    /// **It removes the label of the mailbox you are looking at, not only INBOX** (GRE-392, founder
    /// decision 2026-09-21). Removing INBOX alone made this a move from the Inbox and a COPY
    /// everywhere else: viewing Personal and moving to Work added Work, removed an INBOX that was not
    /// there, and left the thread in Personal as well. The source comes from `selection` rather than
    /// from an argument so no caller can pass the wrong one, and so the two surfaces that offer this
    /// cannot disagree about it.
    ///
    /// Removing a label that is not present is a Gmail no-op, so the Inbox path is byte-for-byte what
    /// it was.
    public func moveTo(_ target: MailTarget, label: UserLabel) async {
        guard await belong([target], to: label) else { return }
        let labelID = label.labelID
        var remove = ["INBOX"]
        // Never strip the destination, even if something offered a move to the label already on
        // screen: `MoveDestinations` excludes it, and this is the belt to that braces. Removing and
        // re-adding one label in a single `messages.modify` is not defined to favour the add.
        if let source = moveSourceLabelID, source != labelID {
            remove.append(source)
        }
        await mutate(target, add: [labelID], remove: remove, clearReadingIfSelected: true,
                     status: "Moved to \(label.displayName)", undoName: "Move")
    }

    /// Gmail's "Not spam": the inverse of `moveToSpam`. Adds INBOX as well as removing SPAM, because
    /// removing SPAM alone would strand the conversation or message in All Mail with no folder, which
    /// reads to the user as the message vanishing rather than being rescued. Clears the reading pane
    /// (it leaves Spam).
    public func notSpam(_ target: MailTarget) async {
        await mutate(target, add: ["INBOX"], remove: ["SPAM"], clearReadingIfSelected: true,
                     status: "Moved to Inbox", undoName: "Not Spam")
    }

    /// Move a conversation or a message to Spam (GRE-388 "Move to" -> Mailboxes -> Spam): add SPAM,
    /// remove INBOX. Gmail treats an added SPAM label as a spam report. Clears the reading pane (it
    /// leaves the Inbox view).
    public func moveToSpam(_ target: MailTarget) async {
        await mutate(target, add: ["SPAM"], remove: ["INBOX"], clearReadingIfSelected: true,
                     status: "Reported as spam", undoName: "Report Spam")
    }

    /// Move a conversation or a message to an inbox category tab (GRE-219). Changes the `CATEGORY_*`
    /// label (Gmail enforces one per message), leaving INBOX. Clears the reading pane if it is the
    /// selected row, since it may leave the current category tab. Not a label `mutate`: categories go
    /// through `store.recategorize`.
    /// Undoable, and only because the inverse is per message (founder request, 2026-09-22). A naive
    /// inverse would add back all four other `CATEGORY_*` labels, since that is what the forward write
    /// names in `remove:`; the delta says which one the message actually had.
    public func recategorize(_ target: MailTarget, to category: MailCategory) async {
        await applyStoreChange(target, clearReadingIfSelected: true) {
            let deltas = try await self.storeRecategorize(target, to: category)
            if let undo = TriageUndo(reversing: deltas,
                                     name: "Move to \(category.displayName)") {
                self.pendingUndo = undo
            }
            return "Moved to \(category.displayName)"
        }
    }

    /// Open the compose sheet with the given intent (`.new` / `.reply` / `.replyAll` / `.forward`).
    /// `RootView` observes `composeIntent` and presents `ComposeWindow` when non-nil.
    public func compose(_ intent: ComposeModel.Intent) { composeIntent = intent }

    /// A double-click (or Return) on a list row (founder, 2026-11-03: opening a draft took two
    /// clicks): a row holding exactly ONE unsent draft opens that draft in compose, as Apple Mail does.
    /// A single click still only selects, so walking the list with the arrow keys never opens
    /// windows, and a row with two drafts does nothing here (the pane shows both). Any other row does
    /// nothing: Open in Separate Window was declined (decision-log 2026-09-28).
    public func openPrimaryAction(_ targets: [MailTarget]) async {
        guard targets.count == 1, let row = rows(for: targets).first, row.draftCount == 1 else { return }
        switch row.id {
        case .message(let account, let id):
            compose(.editDraft(messageID: id, accountId: account))
        case .thread(let account, let threadID):
            let messages = (try? await store.messages(inThread: threadID, accountId: account)) ?? []
            for message in messages {
                let labels = (try? await store.labelIDs(forMessage: message.id, accountId: account)) ?? []
                if labels.contains("DRAFT") {
                    compose(.editDraft(messageID: message.id, accountId: account))
                    return
                }
            }
        }
    }

    /// Reply, Reply All, Forward or Forward as Attachment from a LIST row (GRE-523), which may not be
    /// the conversation in the pane. It answers the message the pane's own Reply would for that row
    /// (`ReadingPaneModel.newestAnswerableMessage`), read when the item is chosen rather than when the menu
    /// is built, so opening the menu costs no store read.
    public func composeReply(to row: MailTarget,
                             _ intent: (_ messageID: String, _ accountId: String) -> ComposeModel.Intent) async {
        guard let ref = await reading.newestAnswerableMessage(of: row, showingTrash: isTrashMailbox) else { return }
        compose(intent(ref.id, ref.accountId))
    }

    /// The Gmail web link for a LIST row (GRE-523): the same message `composeReply(to:_:)` answers, so
    /// Open in Gmail from the list and from the menu bar name the same message for the same thread.
    public func gmailURL(for row: MailTarget) async -> URL? {
        await reading.newestAnswerableMessage(of: row, showingTrash: isTrashMailbox)
            .flatMap { GmailLink.url(messageID: $0.id) }
    }

    /// The account a New Message starts out sending from (GRE-512 spec 2.2-2.3), read at the moment
    /// it is asked for: the scope's own account when the sidebar shows exactly one; else, under All
    /// Accounts, the account of the first selected message (in list order, `orderedSelection`, so the
    /// answer does not vary between two runs of the same selection); else the first account in
    /// sidebar order. Nil only when no account is known at all, and New Message is then disabled:
    /// there is no placeholder account that would be an honest answer (the same rule as
    /// `computeNewLabelDefaultAccount`).
    public var newMessageDefaultAccount: String? {
        if scopedAccounts.count == 1, let only = scopedAccounts.first { return only }
        if let first = orderedSelection.first { return first.accountId }
        return knownAccounts.first?.id
    }

    // MARK: Throwing a draft away (GRE-476)
    //
    // A draft found in a conversation can be thrown away from there, rather than only from the Drafts
    // mailbox. The founder's decision (2026-09-18) is that this is RECOVERABLE, so it is not the compose
    // seam's `deleteDraft` (Gmail's `drafts.delete`, which destroys it) but the message-level trash path
    // GRE-448 already built: durable `pending_mutation`, optimistic apply, and `untrash` already there.
    //
    // A live probe against the real account settled that Gmail allows it: `messages.trash` on a draft's
    // message succeeds, the draft leaves `drafts.list`, the message reads `["DRAFT", "TRASH"]`, and
    // untrashing restores the draft with its body intact.

    /// The draft the user has asked to throw away, held while the confirmation is up. GRE-469 established
    /// that this app asks before discarding written content, and a draft in a thread is written content.
    ///
    /// DERIVED, not just stored, and that is load-bearing. The dialog is hosted by `ConversationView`,
    /// which `ReadingPaneView` renders only while the pane has messages, and nothing tied the stored id
    /// to that view's lifetime: clearing the pane (a deselect, a mode switch from the Settings window)
    /// left the id set with no presenter, so the binding's dismissal never ran and `isModalPresented`
    /// stayed true for the rest of the session, silently disabling New Message, Search Mail, Go to
    /// Folder, every ⌘1…⌘9 and the whole Message menu with no dialog on screen to cancel. Reading it
    /// through the pane's contents means a pending draft that is no longer displayed is not pending.
    public var draftPendingTrash: String? {
        guard let id = storedDraftPendingTrash,
              reading.messages.contains(where: { $0.id == id }) else { return nil }
        return id
    }
    private var storedDraftPendingTrash: String?

    public func requestTrashDraft(messageID: String) { storedDraftPendingTrash = messageID }

    public func cancelTrashDraft() { storedDraftPendingTrash = nil }

    /// Throw one draft away. Takes the id EXPLICITLY, and that is load-bearing: confirming in the dialog
    /// also dismisses it, which clears `draftPendingTrash` through the presentation binding, and that
    /// happens before this function's body runs. A version that re-read the pending id here would find
    /// nil and silently do nothing, which is the exact shape of the GRE-469 Discard no-op. The view
    /// reads the id synchronously in the button's action and hands it in.
    ///
    /// `accountID` is the view's synchronous read of the message's own `ReadingMessage.accountId`
    /// (GRE-205, final review unification), from BEFORE the `Task {}` hop that reaches this async
    /// function. Reading it here instead, from `reading.accountID` or any other lookup, would run after
    /// that hop, by which point the user may have already opened a different conversation and moved it
    /// to a different account -- and it is a non-optional `String`, because the account of a message the
    /// caller already has in hand is never in doubt the way a pane-level "current account" can be.
    public func trashDraft(messageID: String, accountID: String) async {
        storedDraftPendingTrash = nil
        // The row goes now. In THREADED mode nothing `trash` does would remove it: the pane refreshes
        // only stars and chips, and its `clearReadingIfSelected` compares the selection (the thread)
        // against the target (one message), so it cannot match. With threading off the selection IS
        // `.message(id)`, that branch does fire, and the pane is cleared outright; this call is then
        // redundant rather than wrong. Both modes are covered by tests.
        reading.removeMessage(messageID)
        await trash(.message(account: accountID, id: messageID))
    }

    /// Put one draft back from the Trash, from the conversation it is displayed in (GRE-481).
    ///
    /// Separate from `perform(.putBack, on:)` because of where the user is standing. The Trash
    /// conversation shows ONLY trashed messages, so a restored draft leaves the pane, which is the exact
    /// mirror of `trashDraft` removing it elsewhere. If that empties the pane, the thread has also left
    /// the Trash list, so the selection goes too rather than stranding the user on a conversation whose
    /// row no longer exists (founder question, 2026-09-18). `untrash` already does this through
    /// `clearReadingIfSelected` when the SELECTION is the message itself, which is the threading-off
    /// case; this covers the threaded one, where the selection is the thread and the target is not.
    ///
    /// From any other mailbox nothing is removed: the conversation hides the trashed draft rather than
    /// consisting of it, so the restore simply brings the row back on the next load.
    ///
    /// `accountID` is the view's synchronous read, exactly as `trashDraft` takes it, and for the same
    /// reason.
    public func putBackDraft(messageID: String, accountID: String) async {
        let wasShowingTrash = isTrashMailbox
        if wasShowingTrash { reading.removeMessage(messageID) }
        await untrash(.message(account: accountID, id: messageID))
        if wasShowingTrash, reading.messages.isEmpty {
            selectedTargets = []
            reading.clear()
        }
    }

    /// Trash or put back ONE ordinary message from the conversation it is displayed in (GRE-476).
    ///
    /// The same shape as `trashDraft` / `putBackDraft` and for the same reason: in threaded mode
    /// nothing `trash` or `untrash` does takes the message out of the open pane. The pane refreshes
    /// only stars, unread and chips, and `applyStoreChange`'s `clearReadingIfSelected` compares the
    /// SELECTION (the thread) against the TARGET (one message), so it can never match. Without this
    /// the trashed message stayed on screen, still starrable and still replyable, until the next sync
    /// tick or a reopen (whole-branch review, finding 5).
    ///
    /// The direction is handed in, never recomputed here, so the menu's caption and this action are
    /// the same decision (the `SpamAction` rule).
    ///
    /// `accountID` is the view's synchronous read, exactly as `trashDraft` takes it, and for the same
    /// reason.
    func trashMessage(_ direction: TrashAction, messageID: String, accountID: String) async {
        // Trashing takes it out of any conversation that hides trashed messages, which is every
        // mailbox except the Trash; putting back takes it out of the Trash's conversation, which
        // consists of them. The two cases are exactly the pair `ReadingPaneModel.shown` inverts.
        if direction == .trash || isTrashMailbox { reading.removeMessage(messageID) }
        await perform(direction, on: .message(account: accountID, id: messageID))
        // An emptied pane means the thread has left this mailbox's list too, so the selection goes
        // rather than stranding the user on a conversation whose row no longer exists (founder
        // question, 2026-09-18, answered for drafts in `putBackDraft` and the same answer here).
        if reading.messages.isEmpty {
            selectedTargets = []
            reading.clear()
        }
    }

    /// Confirm whatever is pending. Safe for any caller that has not already cleared the state; the view
    /// deliberately does not use it (see `trashDraft`).
    ///
    /// No `Task {}` hop between here and `trashDraft`, unlike the view's call, so the account is read
    /// off `reading.message(messageID)` in the same synchronous step as the pending id -- the message's
    /// own account (GRE-205, final review unification), not the pane-level `reading.accountID`, for the
    /// same "one fact, one owner" reason `trashDraft`'s own callers use it. A pending id whose message
    /// has already left the pane (should not happen, not provably impossible) does nothing rather than
    /// falling back to `Account.migratedID`.
    public func confirmTrashDraft() async {
        guard let messageID = draftPendingTrash, let accountID = reading.message(messageID)?.accountId else { return }
        await trashDraft(messageID: messageID, accountID: accountID)
    }

    /// What a batch of label writes actually did (GRE-511 final review item 2). A bare `Bool` (`wrote =
    /// !deltas.isEmpty`) could not tell "every target already carried what was asked, so there was
    /// nothing to write" apart from "the write failed outright", and could not tell a PARTIAL failure
    /// apart from either -- `createLabel` used the same Bool for its own success/failure line, so a
    /// reused label already on every selected message reported "Couldn't apply that label.", and a
    /// partial failure's line from `mutate(pairs:)` itself ("Couldn't save all of that…") was silently
    /// overwritten by `createLabel`'s success text.
    enum MutateOutcome {
        /// No target needed a change -- every one already carried what was asked -- and nothing threw.
        /// Not a failure: there was simply nothing to write.
        case nothingNeeded
        /// At least one target changed, and nothing threw.
        case wrote
        /// At least one target changed AND at least one threw. `mutate(pairs:)`'s own status line
        /// already covers this case ("Couldn't save all of that. Press ⌘Z to undo the rest."); a caller
        /// with its own success line for the other three cases should let that line stand rather than
        /// composing a second, possibly contradictory one.
        case partial
        /// Nothing changed, and at least one target threw.
        case failed

        /// Whether every target this call touched ends up carrying what was asked, whether because the
        /// write landed or because it already did. False covers BOTH `.partial` (some targets got it,
        /// some did not) and `.failed` (none did): both mean at least one target does not carry the
        /// label now, which is the one question this Bool exists to answer for a caller that only wants
        /// a single yes/no (`applyLabel(_:label:)`).
        var appliedToEveryTarget: Bool {
            switch self {
            case .nothingNeeded, .wrote: return true
            case .partial, .failed: return false
            }
        }
    }

    /// `undoName` is the verb for Edit > Undo, and is also what makes an action reversible at all:
    /// nil means "not offered", which is how mark-read-on-open stays out of the undo stack. The
    /// inverse is the delta swapped, computed here so `undo()` has no second opinion about it.
    ///
    /// Returns whether every target ended up carrying what was asked (GRE-514, GRE-511 final review
    /// item 2: `MutateOutcome.appliedToEveryTarget`), forwarded from the plural overload;
    /// `@discardableResult` because most callers still only care about the status line and undo, which
    /// are already handled inside `applyStoreChange`.
    @discardableResult
    private func mutate(_ target: MailTarget, add: [String], remove: [String],
                        clearReadingIfSelected: Bool = false, status: String? = nil,
                        undoName: String? = nil) async -> Bool {
        await mutate([target], add: add, remove: remove,
                     clearReadingIfSelected: clearReadingIfSelected, status: status, undoName: undoName)
    }

    /// One absolute label change over several rows, all with the SAME add/remove pair, as ONE change
    /// (GRE-194). Delegates to `mutate(pairs:)` below, which is the single implementation (GRE-511
    /// leftovers fix round 1: this used to be its own copy of the loop, and `applyPerAccountLabels`
    /// was a second, independently-drifting one for `createLabel`'s multi-account apply, which already
    /// lacked GRE-514's `wrote` result before this fix).
    @discardableResult
    func mutate(_ targets: [MailTarget], add: [String], remove: [String],
                        clearReadingIfSelected: Bool = false, status: String? = nil,
                        undoName: String? = nil) async -> Bool {
        await mutate(pairs: targets.map { (target: $0, add: add, remove: remove) },
                    clearReadingIfSelected: clearReadingIfSelected, status: status, undoName: undoName)
            .outcome.appliedToEveryTarget
    }

    /// One absolute label change over several (target, add, remove) triples, as ONE change (GRE-194).
    /// Absolute rather than a toggle: see `BulkTriage` for why a bulk toggle cannot be one. Generalised
    /// beyond a single shared add/remove pair (GRE-511 leftovers fix round 1) so `createLabel`'s
    /// multi-account apply -- where each account's target carries its OWN (newly created or reused)
    /// label id -- goes through the exact same loop, undo-arming and failure strings as every other
    /// bulk label mutate, rather than a near-copy that can (and did) drift from this one.
    ///
    /// The undo needs nothing added for this. `TriageUndo` already carries a LIST of per-message
    /// inverses, because a single thread-level write was never uniform across its messages either
    /// (GRE-414), so a batch is the same list with more entries in it and ⌘Z reverses the whole thing.
    ///
    /// Returns a `MutateOutcome` (GRE-511 final review item 2), and whether the flush `applyStoreChange`
    /// ran as part of THIS call reverted anything: the per-target catch below already turns a write
    /// failure into an honest status line ("Couldn't save that change." when nothing landed), but until
    /// now that failure never reached the CALLER as anything richer than a Bool -- `applyStoreChange`'s
    /// `op` closure only returns a status string, so a caller like `createLabel` had no way to tell
    /// "nothing needed writing" apart from "the write failed", and no way to tell a partial failure
    /// apart from either. `reverted` is the same shape, one call later (GRE-512 spec 3.5): it tells a
    /// caller with its own success line, once `applyStoreChange` has already replaced that line with
    /// `RevertedChangeStatus`'s own on a permanent rejection, not to show its success line a SECOND
    /// time over it. Both are captured from outside the closure rather than changing the `op` closure's
    /// own signature (`() async throws -> String?`, unchanged), which every other triage action
    /// (archive, star, trash, move) also passes and none of them need richer than a status string;
    /// `applyStoreChange`'s own return type is what changed, from `Void` to `Bool`, and every other
    /// caller simply leaves it discarded (fix round 1).
    @discardableResult
    func mutate(pairs: [(target: MailTarget, add: [String], remove: [String])],
                        clearReadingIfSelected: Bool = false, status: String? = nil,
                        undoName: String? = nil) async -> (outcome: MutateOutcome, reverted: Bool) {
        var outcome = MutateOutcome.nothingNeeded
        let reverted = await applyStoreChange(pairs.map(\.target), clearReadingIfSelected: clearReadingIfSelected) {
            var deltas: [MessageLabelDelta] = []
            var failed = false
            // Each target is its own SQLite transaction, so a throw on the fifth of thirty leaves four
            // committed AND queued to Gmail. Letting it propagate discarded the deltas with it, so no
            // undo was armed and `applyStoreChange`'s `try?` swallowed the status too: thirty
            // conversations asked for, twelve moved, and the app said nothing at all (review I4).
            // GRE-485 established that a live constraint throw is reachable in exactly this path. The
            // order of `pairs` is what decides which targets are even ATTEMPTED before a later one's
            // failure stops the batch, so a caller building `pairs` from something order-unstable (a
            // `Dictionary` or a `Set`) makes its own OWN partial-failure behaviour order-dependent --
            // `createLabel` sorts its accounts for exactly this reason.
            for pair in pairs {
                do {
                    deltas += try await self.storeLabelChange(pair.target, add: pair.add, remove: pair.remove)
                } catch {
                    failed = true
                    break
                }
            }
            outcome = failed
                ? (deltas.isEmpty ? .failed : .partial)
                : (deltas.isEmpty ? .nothingNeeded : .wrote)
            // Armed INSIDE the op, with the optimistic local write, NOT after `applyStoreChange`
            // returns, and that call awaits the network flush, so arming afterwards left ⌘Z dead for
            // as long as Gmail took to answer. The founder measured "a few seconds" (2026-09-22).
            //
            // Assigned and never cleared, so a non-reversible action in between (mark-read-on-open is
            // the common one) does not throw away the undo the user is still expecting. Nothing
            // changed means nothing to undo.
            // Armed from what DID land, so ⌘Z reverses the part that happened.
            if let undoName, let undo = TriageUndo(reversing: deltas, name: undoName) {
                self.pendingUndo = undo
            }
            guard !failed else { return Self.storeFailureLine(anyLanded: !deltas.isEmpty) }
            return status
        }
        return (outcome, reverted)
    }

    /// What a bulk action says when a store write failed part way: what landed stays, armed for ⌘Z
    /// (review I4; for trash, put back and star, review 2-actions-undo #4).
    /// Whether the first line after a triage Undo went up is the action's own confirmation, which then
    /// stays beside Undo for the whole window (founder, 2026-12-17: "keep the count"). The only other
    /// line an action's own change can show first is the store's failure, which must not sit there.
    static func keepsBesideUndo(_ line: String) -> Bool {
        line != storeFailureLine(anyLanded: true) && line != storeFailureLine(anyLanded: false)
    }

    /// The status line for something the queue's check found (fix round 2026-12-20: fail visible).
    /// Each notice is taken once from the store, so a line shows once per occurrence, not per tick.
    static func queueNoticeLine(_ notice: QueueNotice) -> String {
        switch notice {
        case .changesNotSent(1): "1 change made earlier was not sent to Gmail."
        case .changesNotSent(let n): "\(n) changes made earlier were not sent to Gmail."
        case .protectionUnreadable: "Farnsworth couldn't read the keychain items that protect its queue, so earlier sends and changes wait. Check the Outbox for mail that needs your OK."
        case .anotherCopyOpen: "Another copy of Farnsworth is open, so this one stopped sending and changing mail. Quit both, then open Farnsworth again."
        }
    }

    /// Shows whatever the queue's check found since the last call, after a flush.
    private func showQueueNotices() {
        for notice in store.takeQueueNotices() {
            showStatus(Self.queueNoticeLine(notice), duration: revertStatusDuration)
        }
    }

    static func storeFailureLine(anyLanded: Bool) -> String {
        anyLanded ? "Couldn't save all of that. Press ⌘Z to undo the rest." : "Couldn't save that change."
    }

    /// Trash/untrash a whole conversation, or one message with threading off (GRE-372). Goes through the
    /// store's operation-discriminated trash path (NOT a label mutate), then the same optimistic-apply ->
    /// flush orchestration as `mutate`. Trashing always clears the reading pane if it is the selected row
    /// (it just left the mailbox).
    public func trash(_ target: MailTarget) async { await trash([target]) }

    /// The same, over several rows as ONE change (GRE-194). True when Gmail refused it and it was rolled
    /// back, which Block's move of existing mail reports (GRE-577).
    @discardableResult
    public func trash(_ targets: [MailTarget]) async -> Bool {
        guard !targets.isEmpty else { return false }
        return await applyStoreChange(targets, clearReadingIfSelected: true) {
            var deltas: [MessageLabelDelta] = []
            // Caught per target, as in `mutate(pairs:)`: a throw part way must not drop what landed.
            var failed = false
            for target in targets {
                do { deltas += try await self.storeTrash(target) } catch { failed = true; break }
            }
            // Armed with the optimistic write; see `mutate`. The entries carry what the trash took
            // away from each message, so undoing a trashed ARCHIVE does not file it in the Inbox.
            if let undo = TriageUndo(action: .untrash(deltas.map(TriageUndo.MessageUndo.init(reversing:))),
                                     name: "Move to Trash") {
                self.pendingUndo = undo
            }
            guard !failed else { return Self.storeFailureLine(anyLanded: !deltas.isEmpty) }
            return BulkTriage.status("Moved", "to Trash", count: targets.count, mode: self.list.mode)
        }
    }
    public func untrash(_ target: MailTarget) async { await untrash([target]) }

    /// The same, over several rows as ONE change (GRE-194).
    public func untrash(_ targets: [MailTarget]) async {
        guard !targets.isEmpty else { return }
        await applyStoreChange(targets, clearReadingIfSelected: true) {
            // Each ref carries its own account (GRE-205): a bulk put-back over the unified view can
            // span accounts, and undo's re-trash has to land on the same one.
            var changed: [MessageRef] = []
            var failed = false   // per target, as in `trash`
            for target in targets {
                do { changed += try await self.storeUntrash(target) } catch { failed = true; break }
            }
            // Re-trashing restores the whole prior state on its own: `trash` removes INBOX again,
            // whatever the put-back added.
            if let undo = TriageUndo(action: .trash(changed), name: TrashAction.putBack.label.title) {
                self.pendingUndo = undo
            }
            guard !failed else { return Self.storeFailureLine(anyLanded: !changed.isEmpty) }
            return BulkTriage.status("Restored", "from Trash", count: targets.count, mode: self.list.mode)
        }
    }

    // MARK: target -> store (GRE-448 §7.3)
    //
    // The only place a `MailTarget` becomes a store call. A thread goes to the thread-level store
    // functions, unchanged from before GRE-448; a message goes to their message-level twins, which touch
    // that one message and queue one `pending_mutation` for it.

    /// Returns what each message actually lost and gained, for an exact undo (GRE-414).
    @discardableResult
    private func storeLabelChange(_ target: MailTarget, add: [String],
                                  remove: [String]) async throws -> [MessageLabelDelta] {
        switch target {
        case .thread(let account, let id):
            return try await store.applyLabelChange(threadID: id, accountId: account, add: add, remove: remove)
        case .message(let account, let id):
            let delta = try await store.applyLabelChange(messageID: id, accountId: account,
                                                          add: add, remove: remove)
            return delta.isEmpty ? [] : [delta]
        }
    }

    /// A toggle, with an exact undo (GRE-414). The inverse is the opposite label write, applied only
    /// to the messages the toggle actually moved, which the store reports from inside its own write
    /// transaction. This used to be a pair of reads around the call, which is the read-then-write
    /// split GRE-267 was created to remove: two rapid toggles interleave and the second one's "before"
    /// is already the first one's "after" (whole-branch review, I3).
    private func toggle(_ target: MailTarget, labelID: String, scope: ThreadLabelScope,
                        clearReadingIfSelected: Bool = false,
                        status: @escaping (Bool) -> String,
                        undoName: @escaping (Bool) -> String) async {
        await applyStoreChange(target, clearReadingIfSelected: clearReadingIfSelected) {
            let result = try await self.storeToggle(target, labelID: labelID, threadScope: scope)
            // Inside the op, before the flush: see `mutate` for why. Every id in `result.changed`
            // belongs to `target`'s own account, since `storeToggle` scoped the write to it.
            let entries = result.changed.map {
                TriageUndo.MessageUndo(accountId: target.accountId, messageID: $0,
                                       add: result.turnedOn ? [] : [labelID],
                                       remove: result.turnedOn ? [labelID] : [])
            }
            if let undo = TriageUndo(action: .labels(entries),
                                     name: undoName(result.turnedOn)) {
                self.pendingUndo = undo
            }
            return status(result.turnedOn)
        }
    }

    private func storeToggle(_ target: MailTarget, labelID: String,
                             threadScope: ThreadLabelScope) async throws -> LabelToggle {
        switch target {
        case .thread(let account, let id):
            return try await store.toggleLabel(threadID: id, accountId: account, labelID: labelID,
                                               turnOnScope: threadScope, showingTrash: showingTrash)
        case .message(let account, let id):
            // A message toggle is that message by definition, and it always flips, so there is
            // nothing for the store to report back.
            return LabelToggle(turnedOn: try await store.toggleLabel(messageID: id, accountId: account,
                                                                     labelID: labelID),
                               changed: [id])
        }
    }

    /// Which way round the visibility rule runs for the list on screen: Trash is the one place a row
    /// unions over trashed messages instead of ignoring them (GRE-484), and a thread-level label has to
    /// land where the row will show it.
    ///
    /// Deliberately the SAME predicate the reading pane uses, not a second one spelled the same way.
    /// The first cut of this re-implemented it here and dropped `isTrashMailbox`'s search guard, so
    /// during a search launched from Trash the row unioned over live messages while the store was told
    /// to union over trashed ones: the star landed on a trashed draft, the row stayed hollow, and the
    /// next click cleared it. That is the GRE-427 Critical, reached by the two surfaces disagreeing
    /// about one fact, which is GRE-440's lesson one level up.
    private var showingTrash: Bool { isTrashMailbox }

    /// Returns what the trash took from each message, for an exact undo (GRE-414).
    ///
    /// The message branch asks the store rather than assuming. `trash(messageID:)` is unconditional,
    /// and an earlier version read that as "so it always changed" and reported a TRASH it had not
    /// added. Trashing an already-trashed message then armed an undo, and that undo untrashed with
    /// nothing to restore, leaving the message with no labels at all: the GRE-481 "reachable only
    /// through All Mail" state, on the wire as well as locally. Reachable by dropping a trashed
    /// message row onto Trash, which `SidebarView` maps straight to `trash` (re-review, I2).
    private func storeTrash(_ target: MailTarget) async throws -> [MessageLabelDelta] {
        switch target {
        case .thread(let account, let id): return try await store.trash(threadID: id, accountId: account)
        case .message(let account, let id):
            let delta = try await store.trash(messageID: id, accountId: account)
            return delta.isEmpty ? [] : [delta]
        }
    }

    /// Returns the ids actually restored, each with the account it was restored in (GRE-205). Undoing
    /// a put-back needs no labels: re-trashing removes INBOX again by itself. Asks the store whether
    /// the message was trashed at all, for the same reason as `storeTrash`.
    private func storeUntrash(_ target: MailTarget) async throws -> [MessageRef] {
        switch target {
        case .thread(let account, let id):
            return try await store.untrash(threadID: id, accountId: account).map { MessageRef(accountId: account, id: $0) }
        case .message(let account, let id):
            return try await store.untrash(messageID: id, accountId: account) ? [MessageRef(accountId: account, id: id)] : []
        }
    }

    private func storeRecategorize(_ target: MailTarget,
                                   to category: MailCategory) async throws -> [MessageLabelDelta] {
        switch target {
        case .thread(let account, let id):
            return try await store.recategorize(threadID: id, accountId: account, to: category)
        case .message(let account, let id):
            let delta = try await store.recategorize(messageID: id, accountId: account, to: category)
            return delta.isEmpty ? [] : [delta]
        }
    }

    /// Optimistic local apply, reflect in the UI, push to Gmail, then reflect any revert. Shared by the
    /// label-mutate triage (`mutate`) and trash/untrash. The flush is awaited (not backgrounded) so the
    /// flow is deterministic and testable; the UI has already re-rendered from the first `list.load`, so
    /// awaiting does not lag the click. The trailing `sidebar.load()` reflects the unread-badge change.
    /// `op` performs the store change and RETURNS the status line to show, or nil to stay silent
    /// (mark-read-on-open). Returning it rather than taking it as a parameter lets a toggle name its own
    /// direction, which is only known once the STORE has decided it — and means a throwing op shows
    /// nothing, so a failed change never claims success.
    ///
    /// There is no in-flight guard here any more. Toggles used to derive their direction from
    /// `list.rows` before calling, which opened a stale-read window that GRE-267 closed by DROPPING the
    /// second press — correct, but it made rapid ⇧⌘L feel dead (founder live-verify, 2026-09-09).
    /// `MailStore.toggleLabel` now decides direction inside its own write transaction, so concurrent
    /// toggles serialize in SQLite and the race is gone rather than hidden.
    ///
    /// Returns whether the flush permanently rejected anything (GRE-512 spec 3.5): almost every caller
    /// ignores this, since this function already replaces the success line with `RevertedChangeStatus`'s
    /// own when it happens; `mutate(pairs:)` is the one caller that needs to know, so its own caller
    /// (`createLabel`) can tell not to show a success line a second time over it.
    @discardableResult
    private func applyStoreChange(_ target: MailTarget, clearReadingIfSelected: Bool,
                                  _ op: () async throws -> String?) async -> Bool {
        await applyStoreChange([target], clearReadingIfSelected: clearReadingIfSelected, op)
    }

    /// The same orchestration over SEVERAL rows, as ONE change (GRE-194).
    ///
    /// The batch has to be here rather than in a loop over the single-row version, and the reason is
    /// the whole cost model. Looping would run this body N times: N reading-pane reloads, N list
    /// reloads, N badge refreshes and, worst of all, N serialized network flushes, since
    /// `flushSerialized` deliberately chains rather than races. Archiving thirty conversations would
    /// be thirty round trips to Gmail in a fixed order with the list rebuilt between each.
    ///
    /// One pass is also what makes the rest correct rather than merely fast. `pendingUndo` is ONE slot,
    /// so N trips through here would leave ⌘Z undoing only the last row; the status line would flash
    /// N times and settle on the last; and the reading pane would be torn down and rebuilt N times. The
    /// queue already holds every row's mutation by the time the single flush runs, and the flusher
    /// drains the whole queue, so one flush sends them all.
    @discardableResult
    private func applyStoreChange(_ targets: [MailTarget], clearReadingIfSelected: Bool,
                                  _ op: () async throws -> String?) async -> Bool {
        // Where the reader goes next if what they are reading is taken away, worked out from the rows
        // AS THEY STAND, before the change reorders or removes anything (founder, 2026-09-29).
        let successor = clearReadingIfSelected && targets.contains(where: selectedTargets.contains)
            ? Self.successor(removing: Set(targets), in: list.rows.map(\.id), toward: nextSelection) : nil
        // One ledger save for the whole action, not one per message (fix round M3).
        let status = try? await store.queueBatch { try await op() }
        // Every star path converges here, at both levels. The thread star never touched the reading
        // pane, so an open conversation kept showing hollow stars after one — and the next click there
        // found the label already present and silently removed it (GRE-427 review C1).
        await reading.reloadThreadState()
        // …and `reloadList()`, NOT `list.load(selection)`: reloading the sidebar mailbox here is what
        // destroyed search results on every triage (GRE-389 review C-1). The two branches fixed
        // different bugs on this same line, so the merge has to keep both.
        await reloadList()
        showStatus(status)   // with the optimistic change, not after the network flush
        // Whatever was acted on leaves the selection, not the whole of it: a bulk archive of three
        // rows out of five must not deselect the other two.
        if clearReadingIfSelected, targets.contains(where: selectedTargets.contains) {
            selectedTargets.subtract(targets)
            reading.clear()
            // ...and the next message opens, as in Apple Mail and another Mac mail app ("row below"), so triage is
            // one keystroke per message rather than a keystroke and a click (founder, 2026-09-29). Only
            // when nothing else is left selected: a bulk action on part of a selection keeps the rest.
            // Its own task, so a body that must come from Gmail never delays this change's flush.
            if selectedTargets.isEmpty, let next = successor, list.rows.contains(where: { $0.id == next }) {
                selectedTargets = [next]
                openSuccessorTask = Task { [weak self] in await self?.loadOpened(next) }
            }
        }
        let outcome = await flushSerialized()
        let reverted = outcome.reverted
        // Merged, never assigned: a flush covers every account's queue each time it runs (GRE-205,
        // task 11), so an EMPTY report here correctly leaves whatever `deltaFailures` or
        // `reconcileFailures` are still reporting alone, and a non-empty one replaces only the flush
        // slot's own previous report. See `recomputeSyncFailures`.
        flushFailures = outcome.failures
        recomputeSyncFailures()
        // Again after the flush: a permanently-rejected mutation is reverted in the store, and the
        // list picks that up below. Without this the pane would keep the optimistic star until the
        // thread was re-opened (GRE-427 review M7).
        await reading.reloadThreadState()
        await reloadList()
        await refreshBadges()
        // …and SAY so. The reloads above have just put the thread back on screen, and until GRE-415
        // that was the whole of the user's notice: an action they took undoing itself a second later,
        // which is indistinguishable from a glitch and is the same reason the success line exists at
        // all. Last, so the line appears against the repaired list rather than the optimistic one.
        //
        // It REPLACES the success line, deliberately: that line said the change was made, and it no
        // longer is. `showStatus` cancels the pending fade, so the newer message is never blanked by
        // the older one's timer.
        //
        // It also speaks for an action the user never took. Mark-read-on-open passes a nil status
        // because it is implicit, and that reasoning inverts here: implicit or not, they can see the
        // row go bold again, and an unexplained change is the whole thing this exists to prevent.
        showStatus(RevertedChangeStatus.message(for: reverted,
                                                labelName: { id, account in self.labelName(id, account: account) }),
                   duration: revertStatusDuration)
        showQueueNotices()
        pruneSelectionToVisibleRows()
        return !reverted.isEmpty
    }

    /// The row to open when the open one is archived, trashed or otherwise taken away: the first row
    /// BELOW the removed ones that is not itself being removed, else the nearest ABOVE them (the list's
    /// last rows went). Nil when nothing would be left, or when none of `removed` is listed at all.
    /// `toward` is Settings > Viewing > After archive or delete: `.above` prefers the nearest row above
    /// and falls back to below; `.none` opens nothing.
    nonisolated static func successor(removing removed: Set<MailTarget>, in rows: [MailTarget],
                                      toward: NextSelection = .below) -> MailTarget? {
        let indexes = rows.indices.filter { removed.contains(rows[$0]) }
        guard toward != .none, let first = indexes.first, let last = indexes.last else { return nil }
        let below = rows[(last + 1)...].first(where: { !removed.contains($0) })
        let above = rows[..<first].last(where: { !removed.contains($0) })
        return toward == .above ? (above ?? below) : (below ?? above)
    }

    /// The open of the successor row (see `applyStoreChange`), held so a test can await it.
    private(set) var openSuccessorTask: Task<Void, Never>?

    /// Drop selected targets whose rows have left the list (review I2).
    ///
    /// Without this a bulk action that empties its own rows leaves a selection that is INVISIBLE and
    /// still destructive. Unstar three rows in the Starred mailbox: they leave the list, nothing was
    /// passed `clearReadingIfSelected`, and the app is left with three selected targets, no rows,
    /// `canTriage` true, `trashAction` defaulting to `.trash` because there are no rows to say
    /// otherwise, and a pane asserting "3 conversations selected" with nothing highlighted. One ⌘⌫
    /// then trashes three conversations the user cannot see.
    ///
    /// It runs AFTER the reloads, so `orderedSelection`'s deliberate keeping of row-less targets is
    /// untouched: that covers the window DURING an action, and this closes it afterwards. A search is
    /// safe for the same reason, since its results are the rows and a triaged hit deliberately stays
    /// in them.
    ///
    /// `among` narrows it to targets that were selected when the caller's reload BEGAN (the sync's
    /// prune, review 2026-09-28, L2): a row clicked while that reload was reading the store can be
    /// missing from rows built before the click, and its own flow reloads for itself. Nil means every
    /// target, as an action's own prune wants. Either way only targets of the kind the list now shows
    /// are judged (L1): a mode switch flips the list's mode, then awaits before mapping the selection,
    /// and a reload landing in between must leave the old kind's target for the switch to map.
    private func pruneSelectionToVisibleRows(among judged: Set<MailTarget>? = nil) {
        guard !selectedTargets.isEmpty else { return }
        let listed = Set(list.rows.map(\.id))
        let gone = selectedTargets.filter { target in
            guard judged?.contains(target) ?? true, target.isShown(in: list.mode) else { return false }
            return !listed.contains(target)
        }
        guard !gone.isEmpty else { return }
        let survivors = selectedTargets.subtracting(gone)
        selectedTargets = survivors
        if survivors.isEmpty { reading.clear() }
    }

    /// Run `flush.flush()` behind any flush already queued, so opposing mutations reach Gmail in the
    /// order they were made. Awaited (not fire-and-forget) to keep the flow deterministic and testable.
    /// Production never re-enters the coordinator from inside a flush, so the chain cannot await itself.
    ///
    /// Returns what MY flush found rejected, and drops what the one ahead of it did: that caller is
    /// awaiting its own `flushSerialized` and will report its own. The queue is shared, so a rejection
    /// can be reported by a flush other than the one whose action queued it, which is exactly why the
    /// status line is written from the MUTATION rather than from the action (see `RevertedChangeStatus`).
    private func flushSerialized() async -> FlushOutcome {
        let prior = flushChain
        let mine = Task { @MainActor [flush] in
            _ = await prior.value
            return await flush.flush()
        }
        flushChain = mine
        return await mine.value
    }
}

/// What Reset Local Copy did (founder, 2026-09-29).
public enum LocalCopyResetOutcome: Equatable, Sendable {
    /// The account's mail is gone from this Mac and downloading again.
    case reset
    /// Refused: this many changes made here have not reached Gmail yet, and a reset would lose them.
    case unsentChanges(Int)
    /// Refused: this many sends failed and wait in the Outbox; they will not go on their own.
    case failedSends(Int)
    /// Refused: the account's sign-in has expired, so its mail could not be downloaded again.
    case needsSignIn
    /// Refused: the last sync could not reach Gmail for this account (offline, or Gmail failing), so
    /// its mail could not be downloaded again yet.
    case cannotReachGmail(String)
    /// Done, but downloading again failed for now (the next sync retries).
    case downloadFailed(String)
    case failed(String)

    /// What Settings says about it.
    public var message: String {
        switch self {
        case .reset:
            return "Downloading this account's mail again."
        case .unsentChanges(let n):
            return "\(n) \(n == 1 ? "change hasn't" : "changes haven't") reached Gmail yet. "
                + "Try again once they have, so they aren't lost."
        case .failedSends(let n):
            return "\(n) \(n == 1 ? "message" : "messages") in the Outbox failed to send. "
                + "Send or delete \(n == 1 ? "it" : "them") there first, so nothing is lost."
        case .cannotReachGmail(let why):
            return "Farnsworth can't reach Gmail for this account right now (\(why)). "
                + "Reset once it can, so its mail can download again."
        case .needsSignIn:
            return "Sign in to this account again first. Until then its mail can't be downloaded again."
        case .downloadFailed(let why):
            return "This account's mail was removed from this Mac, but downloading it again failed: \(why) "
                + "Farnsworth will keep trying."
        case .failed(let why):
            return why
        }
    }
}

/// One "Show it anyway?" question (GRE-635): the paused account, its title as the scope popup shows
/// it, and the message to open after Show when the question came from a banner or Spotlight.
public struct PausedAccountRequest: Equatable, Sendable, Identifiable {
    public let accountId: String
    public let title: String
    public let open: MessageRef?
    public var id: String { accountId }
    public init(accountId: String, title: String, open: MessageRef?) {
        self.accountId = accountId; self.title = title; self.open = open
    }
}

/// Whether one list row is selected (`MailboxCoordinator.selectionFlag(for:)`).
@MainActor
@Observable
public final class RowSelectionFlag {
    public fileprivate(set) var isSelected: Bool
    init(isSelected: Bool) { self.isSelected = isSelected }
}
