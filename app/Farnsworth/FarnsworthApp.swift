import SwiftUI
import CoreSpotlight
import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore
import os

@main
struct FarnsworthApp: App {
    /// What the Settings scene shares with the mailbox window (GRE-188): Settings lists trusted senders
    /// from the store, which only the mailbox window's startup opens.
    @State private var services = AppServices()
    /// Only here to send anything still inside its Undo Send window before we quit — see
    /// `TerminationFlush`. The app has no other delegate responsibilities.
    @NSApplicationDelegateAdaptor(TerminationFlush.self) private var termination

    init() {
        #if DEBUG
        KeychainSelfTest.runIfRequested()
        #endif
        // GRE-635: apply the Focus macOS reports now, since one can start or end while the app is quit.
        #if DEBUG
        // A site-screenshot launch stages its own pause, which the Mac's real Focus would overwrite.
        if ShowcaseLaunch.directory != nil { return }
        #endif
        // Before anything opens the store or reads the keychain: one copy per store, then the keychain
        // group move (decision 3, second design). A second copy exits here.
        LaunchGuard.run()
        Task { @MainActor in FocusFilterBridge.shared.startObserving() }
    }

    var body: some Scene {
        // An id (GRE-655) so scripting can open the mailbox window while another window (Settings, Keyboard
        // Shortcuts, Send Feedback) is open, when a Dock click's reopen does nothing. Nothing else opens
        // this scene by id: File > New Window is replaced by New Message (`MailboxMenuCommands`).
        WindowGroup(id: MailboxWindow.id) {
            // No explicit minWidth: the window's floor is DERIVED from the split view's own columns,
            // which is the only value that tracks the sidebar collapsing (GRE-428). A hard number here
            // is a claim about a layout it cannot see — the previous 520 let the window be forced to a
            // width the content could not lay out, which sheared the sidebar labels rather than
            // collapsing anything. Height has no such interaction, so it keeps a plain minimum.
            // The floor is `twoColumnFloor`, now 540 (sidebar 220 + detail 320) since GRE-432 moved the
            // action strip out of the detail column. It is derived, never a constant, so it follows the
            // columns rather than making a claim about them. It exists for the OTHER phases. Removing the
            // minimum outright left onboarding, signing-in, syncing and the failure card with no width
            // constraint whatsoever, since the split-view columns that carry the real floor only exist
            // once you reach `.ready`. The sign-in screen is the first thing a new user sees (review M11).
            RootContainer(services: services, termination: termination)
                .frame(minWidth: MailboxColumns.twoColumnFloor)
                // Not `.frame(minHeight:)`: as an outer frame it replaced the sign-in screen's own minimum
                // and squeezed it into 440pt (founder, 2026-11-09). See `windowHeightFloor`.
                .windowHeightFloor(440)
                .appliesStoredAppearance()
                // A `mailto:` link must not open a second mailbox window (live-checked 2026-09-30:
                // without this, SwiftUI opened one beside the link's New Message). An open mailbox
                // window claims the event, so SwiftUI creates one only when none is open, which a
                // link that LAUNCHES the app needs: `.handlesExternalEvents(matching: [])` on the scene
                // stopped the duplicate but left a link-launched app with no window at all. The link
                // itself reaches `TerminationFlush.application(_:open:)`, which opens the compose window.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        // The ONLY manual sidebar control: View > Show/Hide Sidebar (⌃⌘S). The toolbar deliberately
        // carries no sidebar button — see RootView's `.toolbar(removing: .sidebarToggle)`.
        .commands {
            // Every keyboard accelerator in the mailbox lives in `MailboxMenuCommands`, on real menu
            // items — see that file for why the menu bar owns the keyboard rather than the toolbar.
            MailboxMenuCommands()
            SidebarCommands()
            CommandGroup(after: .toolbar) {
                Menu("Appearance") { AppearanceCommands() }
            }
            // Beside About, where Mac apps put it (Sparkle; see `Updates`).
            CommandGroup(after: .appInfo) { CheckForUpdatesCommand() }
        }

        // Help > Keyboard Shortcuts, and `?` in the Gmail preset (GRE-404).
        Window("Keyboard Shortcuts", id: KeyboardShortcutsView.windowID) {
            KeyboardShortcutsView()
                .appliesStoredAppearance()
        }
        .windowResizability(.contentSize)

        // Help > Send Feedback… (GRE-580). The model lives in `AppServices`, so closing the window keeps
        // what was typed; only Cancel or a sent report empties it.
        Window("Send Feedback", id: FeedbackView.windowID) {
            FeedbackWindowContent(model: services.feedback)
                .appliesStoredAppearance()
        }
        .windowResizability(.contentSize)

        // GRE-448 / GRE-184. macOS supplies the window and the app menu's "Settings…" (⌘,). The panes
        // live in FarnsworthUI so they build and test without the app target.
        Settings {
            SettingsSceneContent(services: services)
                // GRE-586: Settings > Notifications, and the sheet after an add made in Settings.
                .environment(\.notificationPermission, LiveNotificationPermission())
                // GRE-208: Settings > Accounts' Color row writes the mailbox's own owner.
                .environment(\.accountColors, AccountColors.shared)
                // Subscription plan: Settings' trial and subscription section (Task 11).
                .environment(services.subscription)
        }
    }
}

/// The mailbox `WindowGroup`'s scene id.
enum MailboxWindow {
    static let id = "mailbox"
}

/// Holds what both scenes need but only the mailbox window can build (GRE-188). `RootContainer.build()`
/// opens the store after launch, so Settings reads it from here and shows an empty list until then.
@MainActor
@Observable
final class AppServices {
    var store: MailStore?
    /// Gmail's vacation responder, for Settings (GRE-207). Built with the rest of the live services
    /// once the account is signed in; Settings shows a signed-out notice until then.
    var vacation: (any VacationResponding)?
    /// One OAuth identity per account (GRE-205). Held here because uniqueness is a property of this
    /// instance: the Accounts pane and the mailbox window must ask the SAME registry, or each gets
    /// its own provider for the same account.
    var accounts: AccountAuth?
    /// Adding and removing an account from the Accounts pane (GRE-205).
    var accountManagement: (any AccountManaging)?
    /// The mailbox window's session, held here so the Accounts pane (a separate `Scene`) can tell it
    /// an account was added or removed. `weak`, so this is never what keeps the session alive.
    weak var session: SessionModel?
    /// Label management for Settings (GRE-192, GRE-217).
    var labels: (any LabelManaging)?
    /// Gmail's server-side filters for Settings (GRE-203).
    var filters: (any FilterManaging)?
    /// The session's send-as cache, so an account added from Settings is read straight away.
    var sendAsCache: CachedSendAs?
    /// The one address book of photos and names (GRE-381): drawn by the mailbox window, searched by
    /// every compose window, and reloaded when Settings changes a Contacts switch.
    var contactPhotos: ContactPhotos?
    /// Keeps Spotlight in step with the store (GRE-578). Once per process.
    var spotlight: SpotlightIndexer?
    /// GRE-284: this Mac's registrations with the push relay, and when they are refreshed. Once per
    /// process. Settings calls `pushSchedule?.refreshNow()` after anything the defaults do not show.
    var pushRegistrar: PushRegistrar?
    var pushSchedule: PushRefreshSchedule?
    /// "New mail sound" for the notification extension, which cannot read the defaults. Once per process.
    var pushSound: PushSoundMirror?
    /// Subscription plan, Task 10: closed-app notifications' trial and subscription. Once per process, and
    /// only in a build with our Google client (one without has no subscription). Views read it from the
    /// environment (`@Environment(SubscriptionModel.self)`, optional).
    var subscription: SubscriptionModel?
    /// Help > Send Feedback (GRE-580). Counts accounts from the store only when a report is shown or
    /// sent: a number, never an id or an address.
    @ObservationIgnored let feedback: FeedbackModel

    init() {
        // The model outlives no one: it reaches back through a weak box, since `self` cannot be captured
        // before every stored property is set.
        let box = WeakServices()
        feedback = FeedbackModel(accounts: {
            guard let store = box.services?.store else { return 0 }
            return (try? await store.accounts().count) ?? 0
        })
        box.services = self
    }
}

@MainActor
private final class WeakServices {
    weak var services: AppServices?
}

/// The feedback form in its window; `dismissWindow` closes it from Cancel, Close and a sent report.
private struct FeedbackWindowContent: View {
    let model: FeedbackModel
    @Environment(\.dismissWindow) private var dismissWindow
    var body: some View {
        FeedbackView(model: model, close: { dismissWindow(id: FeedbackView.windowID) })
    }
}

/// Reads `services.store` inside a view body, where observation redraws Settings once the store exists.
private struct SettingsSceneContent: View {
    let services: AppServices
    /// The `farnsworth` tool inside this copy of the app (project.yml copies it to Contents/Helpers),
    /// nil if it is missing.
    static var commandLineTool: String? {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/farnsworth").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
    var body: some View {
        SettingsView(store: services.store, vacation: services.vacation,
                     labels: services.labels ?? NoLabelManaging(),
                     filters: services.filters ?? NoFilterManaging(),
                     accountManagement: services.accountManagement ?? NoAccountManagement(),
                     // The sign-out half (GRE-205 task 8) AND the scope re-resolve (task 9): removing
                     // an account while the sidebar scope names it would otherwise leave
                     // `scopedAccounts` holding a deleted id, so every query matches nothing and the
                     // mailbox goes silently empty until relaunch -- `MailboxScope.resolve` already
                     // falls back to `.all`, but only `reloadAccounts()` runs it. `accountsChanged()`
                     // runs first: if it drops the phase out of `.ready` (the last account went), the
                     // coordinator is gone and there is nothing left to reload.
                     onAccountsChanged: { _ in
                         Task {
                             await services.session?.accountsChanged()
                             // An account just added gets its From addresses read now, so its first
                             // compose does not wait on Gmail (review, 2026-10-02).
                             if let cache = services.sendAsCache, let store = services.store {
                                 let ids = (try? await store.accounts().map(\.id)) ?? []
                                 await cache.warmMissing(accountIds: ids)
                             }
                             // GRE-284: an account just added registers for notifications while the
                             // app is quit now, not at the next launch or daily refresh (GRE-205 item 5,
                             // live on the mini 2026-12-07: a re-added account went unregistered). A
                             // removal unregisters through the registrar's own `remove`.
                             services.pushSchedule?.refreshNow()
                             if case .ready(let coordinator)? = services.session?.phase {
                                 // GRE-381: a new account with Contacts on gets them now.
                                 coordinator.accountsChangedForContacts()
                                 // GRE-384: not just the account list. A nickname or a Categorized
                                 // Inbox change reloads the sidebar, the badges and the list too.
                                 await coordinator.accountSettingsChanged()
                             }
                         }
                     },
                     // GRE-205 task 11: the Accounts pane's persistent surface for a failure the
                     // transient status line already announced. Read fresh, not observed -- Settings
                     // is a separate Scene from the mailbox window, so there is no live subscription
                     // to a coordinator that may not even exist yet.
                     currentSyncFailures: {
                         if case .ready(let coordinator)? = services.session?.phase {
                             return coordinator.syncFailures
                         }
                         return []
                     },
                     // Progressive sync (2026-09-25): per-account download progress for the
                     // Accounts pane, read fresh for the same reason as the failures above.
                     currentBackfill: {
                         if case .ready(let coordinator)? = services.session?.phase {
                             return coordinator.backfillProgress
                         }
                         return [:]
                     },
                     // GRE-556: which accounts this launch's sync has reached, so the pane says
                     // "Checking for mail…" rather than "Up to date" before it knows.
                     currentSynced: {
                         if case .ready(let coordinator)? = services.session?.phase {
                             return coordinator.syncedThisLaunch
                         }
                         return []
                     },
                     // GRE-384 final review M2: one presenter per account. The mailbox skips (and
                     // withdraws) the Account Added sheet for whichever account Settings has open.
                     // Through the session, which keeps it for a mailbox that is not open yet.
                     onAccountSetupChanged: { accountID in
                         services.session?.accountSetupInSettings(accountID)
                     },
                     // GRE-381: a Contacts switch. On refreshes that account now; off reloads so its
                     // photos go. With no mailbox (or its loop not started) the photos reload here.
                     onContactsChanged: { id, on in
                         Task {
                             if case .ready(let coordinator)? = services.session?.phase,
                                await coordinator.contactsSwitched(accountId: id, on: on) { return }
                             await services.contactPhotos?.reload()
                         }
                     },
                     // Signed in again from the Accounts pane (2026-09-29): the coordinator owns the
                     // failure that said so, so it drops it and syncs.
                     onSignedInAgain: { id in
                         Task {
                             if case .ready(let coordinator)? = services.session?.phase {
                                 await coordinator.accountSignedInAgain(id)
                             }
                         }
                         // GRE-284: a fresh sign-in may have just granted the identity scopes.
                         services.pushSchedule?.refreshNow()
                     },
                     // GRE-284: an account just granted the identity scopes, which is no defaults write.
                     onIdentityConnected: { _ in services.pushSchedule?.refreshNow() },
                     // Reset Local Copy (2026-09-29) runs in the coordinator, which is what keeps sync
                     // away while the cache is emptied. Nil with no ready mailbox; the pane then says so.
                     resetLocalCopy: {
                         guard case .ready(let coordinator)? = services.session?.phase else { return nil }
                         return { id in await coordinator.resetLocalCopy(accountId: id) }
                     },
                     // GRE-577 review M5: a filter written in Settings may be a block, so the mailbox's
                     // Block/Unblock captions re-read that account's filters now.
                     onFiltersChanged: { id in
                         Task {
                             if case .ready(let coordinator)? = services.session?.phase {
                                 await coordinator.filtersChanged(accountId: id)
                             }
                         }
                     },
                     // GRE-655: Other apps. The ONE consent the scripting bridge checks, so the switches
                     // here and the gate on every command are the same object.
                     scripting: ScriptingSettings(
                         consent: ScriptingBridge.shared.consent,
                         toolPath: Self.commandLineTool,
                         agentInstructions: Bundle.main.url(forResource: "AGENTS", withExtension: "md"),
                         queueProtected: QueueKeyLoader.buildCanProtectQueue))
        // Settings > Signatures reads every account's addresses through this. Only the mailbox window
        // had it, so Settings fell back to `NoSendAs` and told every signed-in user to sign in (found
        // in the 2026-11-10 pre-tester review).
        .environment(\.sendAs, services.sendAsCache ?? NoSendAs())
    }
}

private struct RootContainer: View {
    let services: AppServices
    let termination: TerminationFlush
    @Environment(\.colorScheme) private var colorScheme
    @State private var session: SessionModel?
    @State private var startupError: String?
    /// A crash report from the last run, asked about once at launch (2026-11-11).
    @State private var crashOffer: CrashReports.Report?
    @Environment(\.openWindow) private var openWindow
    // Compose deps are injected via the environment (not through SessionModel, whose
    // constructor is fixed by existing SessionModelTests) — see FarnsworthUI's
    // `EnvironmentValues.composing`/`.selfAddress`, which mirror `\.palette`.
    @State private var compose: (any MailComposing)?
    @State private var outbox: (any Outboxing)?
    /// The From addresses and their Gmail signatures (GRE-199).
    @State private var sendAs: (any SendAsListing)?
    /// The same object as `sendAs`, kept typed so the ready task can warm it.
    @State private var sendAsCache: CachedSendAs?
    /// The invitation banner's Google Calendar calls (GRE-382).
    @State private var calendarAnswering: (any CalendarAnswering)?
    @State private var bodyFetch: (any BodyFetching)?
    @State private var attachmentFetch: (any AttachmentFetching)?
    @State private var selfAddr: String?
    // Held so `selfAddress` can be (re-)resolved once the session reaches `.ready`, i.e. AFTER
    // auth succeeds — resolving it at process boot (inside `build()`) races interactive sign-in
    // on a first install / expired refresh token: the silent call fails the same way
    // `hasSilentCredentials()` does, and nothing re-fetched it after the user signed in.
    @State private var api: (any GmailAPIClient)?

    /// True once `session.phase` is `.ready`. `SessionPhase` isn't `Equatable` (it carries a
    /// `MailboxCoordinator`), so this is the Equatable signal `.task(id:)` below watches;
    /// reading `session?.phase` here during body evaluation is enough for `@Observable` to track
    /// it, the same way `SessionRootView`'s `switch session.phase` reacts to it.
    private var isReady: Bool {
        if case .ready = session?.phase { return true }
        return false
    }

    /// The site-screenshot launch (ShowcaseLaunch.swift) hides the default-mail-app banner. Always false
    /// in Release, which does not contain the showcase.
    private var isShowcase: Bool {
        #if DEBUG
        return ShowcaseLaunch.directory != nil
        #else
        return false
        #endif
    }

    var body: some View {
        Group {
            if let session {
                SessionRootView(session: session)
            } else if let startupError {
                EmptyStateView(message: startupError)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environment(\.palette, colorScheme == .dark ? .dark : .light)
        .environment(\.offersDefaultMailApp, !isShowcase)   // the reading pane's "not the default" banner (GRE-538)
        .environment(\.composing, compose ?? NoComposing())
        .environment(\.selfAddress, selfAddr)
        .environment(\.outbox, outbox ?? NoOutbox())
        .environment(\.sendAs, sendAs ?? NoSendAs())
        .environment(\.bodyFetch, bodyFetch ?? NoBodyFetch())
        .environment(\.attachmentFetch, attachmentFetch ?? NoAttachmentFetch())
        .environment(\.rawSource, services.accounts.map { LiveRawSource(auth: $0) } ?? NoRawSource())
        .environment(\.contactPhotos, services.contactPhotos)
        .environment(\.calendarAnswering, calendarAnswering)
        // GRE-586: the Account Added sheet asks for notification permission on Continue.
        .environment(\.notificationPermission, LiveNotificationPermission())
        .environment(termination.mailto)
        .environment(services.subscription)
        // A `farnsworth:` link opens Settings on Subscription from the model, outside any view (final review).
        .registersSettingsOpener()
        // GRE-578: SwiftUI's route for a clicked Spotlight result, beside AppKit's in `TerminationFlush`;
        // `SpotlightOpenTarget` opens one click once whichever route delivers it.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            if let ref = SpotlightIdentity.ref(activityType: activity.activityType, userInfo: activity.userInfo) {
                termination.spotlight.receive(ref)
            }
        }
        .task { await build() }
        // A closed window kept its whole session (coordinator, rows, caches) until quit, one per reopen,
        // because SwiftUI keeps a closed window's state (memory pass, 2026-12-04). Let it go, once nothing
        // is held for Undo. If this view ever appears again, the `.task` above builds a new one.
        .onDisappear { releaseSessionWhenIdle() }
        // After a crash, ask once whether to send its report: macOS's own report goes to Apple, and the
        // crash took Farnsworth's log with it (2026-11-11). A few seconds in, so it never lands on top
        // of the launch itself.
        .task {
            try? await Task.sleep(for: .seconds(3))
            crashOffer = CrashPrompt.next()
        }
        .alert(CrashPrompt.title, isPresented: Binding(get: { crashOffer != nil }, set: { if !$0 { crashOffer = nil } })) {
            Button("Send Report…") {
                Task {
                    await services.feedback.prepareForCrash()
                    openWindow(id: FeedbackView.windowID)
                }
            }
            .keyboardShortcut(.defaultAction)
            Button("Not Now", role: .cancel) {}
        } message: {
            Text(CrashPrompt.message)
        }
        .task(id: isReady) {
            guard isReady, let store = services.store, let accountsAuth = services.accounts else { return }
            // A Spotlight result clicked before the mailbox was ready opens now (GRE-578).
            termination.spotlight.flush()
            termination.notificationClicks.flush()   // and a clicked banner
            // Every account, not only the migrated one (GRE-205): this round trip is what fills in
            // `account.email`, which the sidebar's scope picker reads for every account's title and
            // which reply-all's self-exclusion reads as the SENDING account's own address (GRE-512;
            // it falls back to that account's primary sendAs identity when this hasn't resolved yet,
            // never to `selfAddr` below, which is the migrated account's alone). **A limit, stated
            // rather than left to be found:** an
            // account whose address never resolves (every retry below exhausted) stays nameless;
            // `ScopePicker.title` already falls back to the account's opaque id for exactly that case.
            //
            // **This loop runs once per launch (`.task(id: isReady)` fires on the `.ready` transition,
            // not again after), so an account added later through the Accounts pane is not reached by
            // it (GRE-205 task 7).** That is mostly moot: `LiveAccountManagement.addAccount` already
            // resolves the new account's address at add time, through the same `confirmSignedIn` ->
            // `adopt` round trip this loop makes. A brand-new id takes `adopt`'s `.added` branch there,
            // which writes the address via `upsertAccount` directly; `setAccountEmail` is the
            // `.updated` branch's write, for a row that already exists, which is what THIS loop uses
            // below to resolve the migrated account's own address. The residual gap is an account
            // whose resolution FAILS at add time (offline, a transient error), which then stays
            // nameless in the scope picker until the next relaunch re-runs this loop; `ScopePicker.title`
            // already falls back to the id, so it degrades visibly rather than blankly.
            let ids = (try? await store.accounts().map(\.id)) ?? []
            let recordedAddress = try? await store.accounts().first { $0.id == Account.migratedID }?.email
            // Every account's From addresses and signatures, read now and in the background, so the
            // first compose of the session waits for nothing (founder, 2026-09-30).
            if let sendAsCache { Task { await sendAsCache.warm(accountIds: ids) } }
            for accountID in ids {
                guard accountID != Account.migratedID || selfAddr == nil else { continue }
                // The already-built shared instance for the migrated account, reused here only to
                // save a token fetch when resolving ITS OWN address below. `\.rawSource` and compose
                // do not reuse it: both build their own per-account client through `AccountAuth`
                // (GRE-512), so this `api` has no reader outside this loop. A fresh client for every
                // other account, wrapping the SAME cached `AccountAuth` entry, so this too costs no
                // extra token fetch.
                let acctAPI: any GmailAPIClient
                if accountID == Account.migratedID, let api { acctAPI = api }
                else {
                    let oauth = await accountsAuth.oauth(for: accountID)
                    acctAPI = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountID)
                }
                // Retry a transient getProfile failure so a network blip doesn't leave the address nil
                // for the whole session (which would leave that account's reply-all unable to drop its
                // own address, since compose reads it off the account row (GRE-512), and leave the
                // account nameless in the scope picker). Backs off; still nil-tolerant if every
                // attempt fails.
                for attempt in 0..<5 {
                    if let addr = await resolveAddress(accountID: accountID, api: acctAPI) {
                        if accountID == Account.migratedID { selfAddr = addr }
                        break
                    }
                    try? await Task.sleep(for: .seconds(Double(attempt + 1) * 2))   // 2,4,6,8,10s
                }
                // Offline, every attempt fails. The session still opens (an offline launch enters the
                // mailbox, 2026-10-15), so fall back to the address the row recorded on an earlier
                // launch rather than leave "me" unrendered all session. Only AFTER the attempts: set
                // first, it would skip the guard above and with it `adopt`'s credential backstop.
                if accountID == Account.migratedID, selfAddr == nil {
                    selfAddr = recordedAddress
                }
            }
        }
    }

    /// Who each account is signed in as, recorded in one place rather than two (GRE-205).
    ///
    /// `AccountManager.adopt` makes the same `/profile` call this used to make directly and writes the
    /// answer onto the account row, so the compose seam and the store cannot disagree about it. That
    /// column is not decoration: it is the ONLY thing that can tell a second sign-in from a duplicate
    /// of this one, and Gmail push identifies an account by address rather than by our opaque id.
    ///
    /// **A refusal here forgets THIS account's credentials, and this is a BACKSTOP rather than the
    /// guard.** It runs after the session is ready, so a sync has already happened; `LiveAuth` is where
    /// a wrong mailbox is actually prevented, per account, before its first sync. What this catches is
    /// a token that reached the Keychain by some other route (the `FarnsworthSyncLive` CLI signs in
    /// interactively into the migrated account's own entry with no check of its own), and forgetting
    /// means the next launch is signed out for that account and has to come back through the path that
    /// does check, rather than repeating the wrong sync every launch.
    ///
    /// A failure to CHECK is not a refusal here, deliberately: this runs at launch, where an offline
    /// start must still open the mailbox from the local store.
    private func resolveAddress(accountID: String, api: any GmailAPIClient) async -> String? {
        guard let store = services.store,
              let adoption = try? await AccountManager(store: store)
                  .adopt(accountID: accountID, api: api) else {
            // Recording the address matters: compose's reply-all reads the sending account's own
            // address off the account row (GRE-512), so an address never written here is one reply-all
            // cannot drop. This fallback only keeps the list's "me" rendering (`selfAddress`) working
            // when the store-side write failed; it cannot repair the row.
            return try? await api.selfAddress()
        }
        if adoption.mustForgetCredentials {
            await services.accounts?.forget(accountID: accountID)
        }
        return adoption.signedInAs
    }

    /// The push registrar over each account's own silent credentials (GRE-284). Nothing here can
    /// prompt: `idToken()` is a refresh, and Gmail's watch goes through `SilentTokenProvider`.
    ///
    /// **It lives for the process, but `build()` runs again for a reopened mailbox window and
    /// replaces `services.accounts`.** So every closure asks `services` for the registry CURRENT at
    /// the call and builds that account's credentials from it; none holds a `GoogleOAuth`, a token
    /// provider or a `LiveGmailAPI` from one `build()` run. A held instance would break the registry's
    /// one-provider-per-account rule: after a reopen and a sign-in again, it would stay expired. The
    /// store is safe to hold: `MailStoreRegistry` gives one per process.
    private static func makePushRegistrar(services: AppServices, store: MailStore) -> PushRegistrar {
        @Sendable func oauth(_ id: String) async throws -> GoogleOAuth {
            guard let auth = await MainActor.run(body: { [weak services] in services?.accounts }) else {
                throw NoAccountRegistry()
            }
            return await auth.oauth(for: id)
        }
        @Sendable func api(_ id: String) async throws -> LiveGmailAPI {
            LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: try await oauth(id)), account: id)
        }
        #if DEBUG
        let environment = PushEnvironment.development
        #else
        let environment = PushEnvironment.production
        #endif
        let deps = PushRegistrar.Deps(
            accounts: {
                var known: [PushRegistrar.Account] = []
                for account in (try? await store.accounts()) ?? [] {
                    guard let address = account.email else { continue }
                    // An account on its own Google client cannot register (`app/own-client-design.md`).
                    let own = (try? await oauth(account.id).ownClient()) != nil
                    // Its Categorized Inbox tabs, so "Inbox only" skips them while the app is closed
                    // too (review 5-notifications-relay #2). A change there reaches the extension
                    // through the refresh every account change runs (`onAccountsChanged`).
                    let hidden = InboxSplit(accounts: [account]).splitOut[account.id] ?? []
                    known.append(PushRegistrar.Account(id: account.id, address: address,
                                                       grantedScopes: account.grantedScopeSet, usesOwnClient: own,
                                                       hiddenFromInbox: MailCategory.splittable
                                                           .filter(hidden.contains).map(\.labelID)))
                }
                return known
            },
            setting: { NotificationDefaults.standard.setting(for: $0) },
            idToken: { try await oauth($0).idToken() },
            watch: { id, topic, labels in
                let w = try await api(id).watch(topicName: topic, labelIds: labels)
                return (w.historyId, Int64(w.expiration))
            },
            stopWatch: { try await api($0).stopWatch() },
            apnsToken: { await PushToken.shared.next() },
            environment: environment,
            // No model (a build without our client, or before `build()` made it): nothing is blocked.
            blockedByEntitlement: { await MainActor.run { [weak services] in services?.subscription?.blocksClosedNotifications ?? false } })
        return PushRegistrar(relay: PushRelayClient(), defaults: .standard, state: PushState(store: SharedPushStore()),
                             legacyAccountID: Account.migratedID, deps: deps)
    }

    /// Drops this window's session after it closes, waiting first for any send held for Undo: its own
    /// wake-up sends it and holds the coordinator weakly (`MailboxCoordinator.heldSendsSettled`). A
    /// compose window still open keeps the coordinator itself alive through its `onSent`, and Quit's
    /// flush holds its own outbox, so neither needs the session.
    private func releaseSessionWhenIdle() {
        guard let closing = session else { return }
        Task { @MainActor in
            if case .ready(let coordinator) = closing.phase { await coordinator.heldSendsSettled() }
            guard session === closing else { return }
            session = nil
        }
    }

    /// Re-runs the push refresh whenever `blocksClosedNotifications` changes. `withObservationTracking` fires once
    /// per change, so each firing re-arms it.
    private static func refreshPushWhenBlockedChanges(_ subscription: SubscriptionModel, services: AppServices) {
        arm(subscription, services: services, last: BlockedMemo(subscription.blocksClosedNotifications))
    }

    @MainActor private final class BlockedMemo {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }

    private static func arm(_ subscription: SubscriptionModel, services: AppServices, last: BlockedMemo) {
        withObservationTracking {
            _ = subscription.blocksClosedNotifications
        } onChange: { [weak services] in
            // onChange runs before the new value lands: read it on the next main-actor turn.
            Task { @MainActor in
                guard let services else { return }
                let now = subscription.blocksClosedNotifications
                if now != last.value {
                    last.value = now
                    services.pushSchedule?.refreshNow()
                }
                arm(subscription, services: services, last: last)
            }
        }
    }

    private func build() async {
        guard session == nil, startupError == nil else { return }
        #if DEBUG
        // Site screenshots only (ShowcaseLaunch.swift): sample mail, no network, no Keychain, no Spotlight.
        if let dir = ShowcaseLaunch.directory {
            do {
                let store = try await ShowcaseLaunch.store(at: dir)
                services.store = store
                let model = SessionModel(store: store, auth: ShowcaseAuth(), sync: NoSync(), flush: NoFlush(),
                                         search: ShowcaseSearch(store: store))
                services.session = model
                session = model
                sendAs = ShowcaseSendAs(store: store)
                Task { await ShowcaseLaunch.stage(model) }
            } catch {
                startupError = "Could not open the showcase mailbox:\n\(error.localizedDescription)"
            }
            return
        }
        #endif
        do {
            let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
                .appendingPathComponent("Farnsworth")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // One store per process, not per window (GRE-578 review I1): this runs again for a mailbox
            // window reopened from the Dock, and a second store's writes went unseen by Spotlight.
            let store = try MailStoreRegistry.store(at: dir.appendingPathComponent("mail.sqlite"),
                                                    queue: QueueKeyLoader.load)
            services.store = store
            // GRE-578. Tracking starts here, BEFORE the launch sync, so whatever that sync changes is
            // recorded for Spotlight too. One indexer per process, on the one store: it spends no network (unlike the
            // backfill loop, which a window owns), and runs off the main thread for the app's life.
            if services.spotlight == nil {
                let indexer = SpotlightIndexer(store: store, index: LiveSpotlightIndex())
                await indexer.prepare()
                services.spotlight = indexer
                termination.spotlight.indexer = indexer
                Task.detached(priority: .utility) { await indexer.run() }
            }
            // Through the registry rather than a bare `GoogleOAuth()`, so this site names the account
            // it is for and a second one needs no new pattern (GRE-205). The registry is HELD on
            // `services`, not built inline: one provider per account is a property of the instance,
            // so a throwaway registry guarantees nothing and a second one would hand out a second
            // provider for an account that already has one.
            // GRE-284 step 2: move each account's refresh token into the shared keychain group (once;
            // a build without the entitlement leaves them where they are). Counts only in the log.
            do {
                let pushLog = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "push")
                var moved = 0, already = 0, none = 0, unavailable = 0, lost = 0
                if let accounts = try? await store.accounts() {
                    for account in accounts {
                        let name = Keychain.refreshTokenAccount(forAccountID: account.id, legacyID: Account.migratedID)
                        switch Keychain.migrateToShared(account: name) {
                        case .moved: moved += 1
                        case .alreadyShared: already += 1
                        case .nothingToMove: none += 1
                        case .sharedUnavailable: unavailable += 1
                        case .lost: lost += 1
                        }
                    }
                    pushLog.notice(
                        "push keychain moved=\(moved, privacy: .public) already=\(already, privacy: .public) none=\(none, privacy: .public) unavailable=\(unavailable, privacy: .public) lost=\(lost, privacy: .public)")
                } else {
                    // Not zero accounts: the store could not say, so nothing was moved this launch.
                    pushLog.notice("push keychain skipped reason=store")
                }
                // Founder 2026-11-30 (ruling R9): tokens an older build wrote WhenUnlocked move to
                // after-first-unlock, so a locked Mac's extension names sender and subject. Writes
                // only items not yet moved; a locked keychain fails here and the next launch retries.
                if let reclass = Keychain.reclassTokens() {
                    pushLog.notice(
                        "push keychain reclass moved=\(reclass.moved, privacy: .public) already=\(reclass.already, privacy: .public) failed=\(reclass.failed, privacy: .public)")
                } else {
                    pushLog.notice("push keychain reclass skipped reason=list")
                }
            }
            // One registry per process, like the store (review 4-accounts-signin #2): this runs again for
            // a mailbox window reopened from the Dock, and a second registry meant a second provider per
            // account. Settings kept the first window's, so its Sign In Again cleared an expired sign-in
            // in a provider sync no longer used, and a removal there forgot tokens the new one still
            // held in memory.
            let auth: AccountAuth
            if let existing = services.accounts {
                auth = existing
            } else {
                auth = AccountAuth(legacyAccountID: Account.migratedID)
                services.accounts = auth
                // GRE-383: every token reply's granted scopes land on that account's row, refreshes
                // included, so a permission removed at myaccount.google.com reads as not granted. Awaited
                // here, before anything below can ask for a token, so no early refresh goes unrecorded.
                // A grant that lost Contacts drops that account's contacts; its photos go with them now,
                // not at the loop's next cycle (final review).
                await auth.observeGrants { id, scopes in
                    if (try? await store.setGrantedScopes(id: id, scopes)) == true {
                        await services.contactPhotos?.reload()
                    }
                }
            }
            // GRE-284: built before account management, whose removal unregisters through it.
            if services.pushRegistrar == nil {
                services.pushRegistrar = Self.makePushRegistrar(services: services, store: store)
            }
            let accountManagement = LiveAccountManagement(auth: auth, store: store, push: services.pushRegistrar)
            services.accountManagement = accountManagement
            let oauth = await auth.oauth(for: Account.migratedID)
            let liveAPI = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: Account.migratedID)
            api = liveAPI
            // Compose and send-as are built on the registry, not on `liveAPI` (GRE-512): every call
            // names its account and builds THAT account's silent-token credentials, so a draft, a
            // send or a From list never reaches another account's Gmail, and never falls through to
            // an interactive sign-in either.
            compose = LiveCompose(auth: auth, store: store)
            services.vacation = LiveVacation(auth: auth)
            // Remembered for the session (founder, 2026-09-30: compose took 1.7-2.4 s, all of it this
            // read), and read for every account once the mailbox is ready (`warm`, below).
            let cachedSendAs = CachedSendAs(LiveSendAs(auth: auth))
            sendAsCache = cachedSendAs
            services.sendAsCache = cachedSendAs
            sendAs = cachedSendAs
            calendarAnswering = LiveCalendarAnswering(store: store, auth: auth, sendAs: cachedSendAs)
            // GRE-511 Task 2: built on the registry, so a call for ANY account builds that account's
            // own credentials, rather than one manager fixed to the migrated account's api. Which
            // account each call actually names is still the migrated account everywhere but Settings
            // (Task 3 replaces the mailbox's own call sites; Task 4 wires the Settings picker).
            services.labels = LiveLabels(auth: auth, store: store)
            services.filters = LiveFilters(auth: auth)
            // GRE-188 §5.2: inline image bytes are a cache, so they live under Caches, not beside the store.
            let inlineImages = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
                .appendingPathComponent("Farnsworth").appendingPathComponent("InlineImages")
            let liveOutbox = LiveOutbox(auth: auth, store: store, inlineImageDirectory: inlineImages)
            outbox = liveOutbox
            termination.outbox = liveOutbox
            termination.mutations = LiveFlush(auth: auth, store: store)
            // GRE-465: drop cached image bytes whose mail is gone, BEFORE anything can fetch a body.
            // The sweep reads the table and the directory at two moments, so a fetch writing a file in
            // between would look unreferenced and be deleted out from under itself. Launch is the one
            // point with nothing in flight. Best-effort and fire-and-forget: it must never delay the
            // window, and a failed sweep simply runs again next launch.
            Task.detached { await InlineImageCache.sweep(directory: inlineImages, store: store) }
            // GRE-381: contact photos are a cache too. The fetcher and the cache are built once, so
            // every reload shares one URL session and one in-flight table.
            let contactPhotoDir = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                              appropriateFor: nil, create: true)
                .appendingPathComponent("Farnsworth").appendingPathComponent("ContactPhotos")
            let contactPhotoCache = ContactPhotoCache(directory: contactPhotoDir, fetcher: LivePhotoFetcher())
            // Photo files of contacts that went while the app was closed. Safe beside the first reload:
            // the cache spares keys in flight and files written after the sweep read the store.
            Task.detached { await ContactPhotos.sweep(store: store, cache: contactPhotoCache) }
            services.contactPhotos = ContactPhotos(
                store: store, cache: contactPhotoCache,
                mac: LiveMacContactsReader(),
                // Read at every reload, never remembered: the switch lives in another window.
                macEnabled: { MacContactsSetting.isEnabled() })
            let liveBody = LiveBodyFetch(auth: auth, store: store, inlineImageDirectory: inlineImages)
            bodyFetch = liveBody
            attachmentFetch = LiveAttachmentFetch(auth: auth)   // GRE-292: re-attach on forward
            // GRE-284 step 3: the notification extension's state, the same shared keychain group the
            // registrar writes.
            let pushState = PushState(store: SharedPushStore())
            let model = SessionModel(
                store: store,
                auth: LiveAuth(auth: auth, accountID: Account.migratedID, store: store, api: liveAPI),
                // The registry rather than a single engine (GRE-205): `LiveSync` builds one engine
                // per account, each over that account's own credentials, and reports which accounts
                // failed rather than throwing on the first.
                sync: LiveSync(auth: auth, store: store),
                flush: LiveFlush(auth: auth, store: store),
                outbox: liveOutbox,
                bodyFetch: liveBody,
                search: LiveSearch(auth: auth, store: store),   // GRE-389, fanned out per account (GRE-205)
                // Paced (founder, 2026-11-24): banners go out oldest first, at least 4 s apart, a
                // backlog folds into one, and one whose message was read while it waited is dropped.
                notifications: PacedNotifications(
                    wrapping: LiveNotifications(),
                    stillUnread: { [store] ref in
                        // A Focus that paused the account (GRE-635) drops its queued banners too.
                        if FocusPauseDefaults.standard.load().silences(ref.accountId) { return false }
                        // A failed read posts the banner: missing one is worse than one too many.
                        return ((try? await store.labelIDs(forMessage: ref.id, accountId: ref.accountId)) ?? ["UNREAD"])
                            .contains("UNREAD")
                    },
                    // The extension does not chime right after one of these (review 2026-12-18, 5 #3).
                    posted: { pushState.setBannerPosted(at: Date()) }),
                // The same `auth`/`store` Settings uses, so a label created in either place is written
                // the same way (GRE-192, GRE-217) and, since GRE-511 Task 2, through the same
                // per-account credential path (a separate `LiveLabels` value, but `auth` and `store`
                // are both reference types, so the two hold no state of their own to disagree about).
                labels: LiveLabels(auth: auth, store: store),
                // The background download of older mail, outside `syncNow`'s guard (progressive sync,
                // 2026-09-25). One engine per pass, built from that account's own credentials.
                backfill: LiveBackfill(auth: auth, store: store),
                // Google contacts at launch and every six hours, per account (GRE-381).
                contacts: LiveContactsRefresh(auth: auth, store: store),
                // The status bar's Sign In, when an account's Google sign-in expired (2026-09-29).
                accounts: accountManagement,
                // Block and Unblock from the message and sender menus (GRE-577): the same
                // filters seam Settings > Filters uses, per account.
                filters: services.filters ?? LiveFilters(auth: auth),
                // Each sync hands its cursors to the extension; mail it bannered is not announced again.
                // A sign-in made in this window refreshes push as Settings' handlers do.
                pushHandoff: .live(state: pushState, accountsChanged: { [weak services] in
                    Task { @MainActor in services?.pushSchedule?.refreshNow() }
                }),
                // Opened mail ranks higher in Spotlight (GRE-784): the process's one indexer, made when
                // the store opened above.
                spotlightUsage: services.spotlight ?? NoSpotlightUsage())
            termination.spotlight.session = model
            FocusFilterBridge.shared.session = model
            // GRE-655: AppleScript and the command line reach the mailbox through this. Seams of their
            // own over the same `auth` and `store` (value types holding no state), replaced by every
            // reopened window's `build()`. The switches are `ScriptingBridge.shared.consent`, not here.
            ScriptingBridge.shared.services = services
            ScriptingBridge.shared.openMailbox = { [openWindow] in openWindow(id: MailboxWindow.id) }
            ScriptingBridge.shared.seams = ScriptEngine.Seams(
                store: store, compose: LiveCompose(auth: auth, store: store), bodies: liveBody,
                attachments: LiveAttachmentFetch(auth: auth), search: LiveSearch(auth: auth, store: store),
                sendAs: services.sendAsCache ?? NoSendAs())
            // Set LAST in this function, after `services.store` (line ~229) and
            // `services.accountManagement` (line ~237), with several `await`s between them. The
            // Accounts pane is reachable the moment `services.store` is non-nil (⌘, is a system menu
            // item, and `SettingsView` builds its model as soon as `store` exists), so there IS a
            // window, early in a fresh launch, where the Accounts pane can add or remove an account
            // and `onAccountsChanged` fires with `services.session` still nil, so `accountsChanged()`
            // silently does not run. This self-corrects: `start()` (called moments later, once
            // `session` exists) independently re-reads `store.accounts()` and decides `.signedOut` vs
            // entering the mailbox from the CURRENT account set, so the window costs a missed sign-out
            // signal, never a wrong one.
            services.session = model
            session = model
            // GRE-284: after the store and the accounts are in place. Refreshes now (off the main
            // actor; a missing push token waits at most 30 s there), daily, and on a switch change.
            // `push.enabled.<id>` is on unless switched off, so every signed-in account registers here.
            if services.pushSchedule == nil, let registrar = services.pushRegistrar {
                let schedule = PushRefreshSchedule { await registrar.refreshAll() }
                services.pushSchedule = schedule
                schedule.start()
            }
            // GRE-284 step 3: the heartbeat is written by the session's own sync ticks (ruling R3);
            // quitting deletes it through this.
            termination.pushHandoff = .live(state: pushState)
            termination.onPushTokenChanged = { [weak services] in services?.pushSchedule?.refreshNow() }
            // Subscription plan, Task 10: refreshed now and on the push schedule's daily tick (no timer of
            // its own); `farnsworth:` links reach it through the app delegate.
            if services.subscription == nil, OAuthClient.hasBuiltIn {
                let subscription = SubscriptionModel(
                    client: EntitlementClient(), store: KeychainEntitlementStore(),
                    deviceId: { pushState.deviceId() }, model: MacModelName.current())
                services.subscription = subscription
                // Awaited by the tick before it refreshes push (renewal gap, final review).
                services.pushSchedule?.onPeriod = { await subscription.refresh() }
                termination.onSubscriptionLink = { url in Task { _ = await subscription.open(url) } }
                Task { await subscription.refresh() }
                // Registration follows the entitlement: a trial starting, a subscription lapsing or the relay
                // beginning to enforce changes whether this Mac may register, so push refreshes at once.
                Self.refreshPushWhenBlockedChanges(subscription, services: services)
            }
            if services.pushSound == nil {
                let mirror = PushSoundMirror(state: pushState)
                services.pushSound = mirror
                mirror.start()
            }
            // The Focus pause as stored, for the extension: a Focus can change while the app is quit,
            // and `FocusFilterBridge` mirrors each change from here on (and `.current` soon).
            pushState.setPaused(FocusPauseDefaults.standard.load().paused)
        } catch {
            startupError = "Could not start Farnsworth:\n\(error.localizedDescription)"
        }
    }
}

/// The push registrar asked for credentials before `build()` set `AppServices.accounts`, or after the
/// services went away (GRE-284). The registrar logs it as an error kind and retries next refresh.
private struct NoAccountRegistry: Error {}

/// Subscription plan, Task 10: the signed entitlement, in the shared data-protection keychain group beside the
/// push state (after first unlock, this Mac only), item `subscription_entitlement`. Never logged.
private struct KeychainEntitlementStore: TokenStore {
    private static let account = "subscription_entitlement"
    func load() -> String? { KeychainStore.shared.get(Self.account) }
    func save(_ token: String?) {
        if let token {
            _ = KeychainStore.shared.set(token, account: Self.account)
        } else {
            KeychainStore.shared.delete(Self.account)
        }
    }
}
