import AppKit
import Foundation
import MailStore

public enum SessionPhase {
    case checking
    case signedOut
    case signingIn
    case syncing
    case ready(MailboxCoordinator)
    case failed(String)
}

@MainActor
@Observable
public final class SessionModel {
    public private(set) var phase: SessionPhase = .checking
    /// First-run Phase 1 progress (done, total messages) for the syncing screen; nil when not syncing
    /// or when the sync reports no progress. Reset once the sync completes.
    public private(set) var syncProgress: (done: Int, total: Int)?
    private var isStarting = false
    /// What onboarding's service switches start as (GRE-383), read when it is shown. When every
    /// account's sign-in expired, onboarding signs the app's first account in again (`LiveAuth` is
    /// built for `Account.migratedID`), so the switches start from that account's own and a sign-in
    /// again cannot switch back on what the user switched off. All on for a new install.
    public private(set) var onboardingServices: Set<GoogleService> = Set(GoogleService.allCases)

    /// What the signed-out window shows (the welcome screen, `app/invitation-design.md`).
    enum Welcome: Equatable {
        /// The two ways to sign in, side by side (`SignInWayView`).
        case choice
        /// The sign-in for one way (`OnboardingView`); nil is the single screen with both ways in it. `back`: where
        /// Back goes, nil for no Back. Only a step the person moved to has one (the choice, or, after "Run it
        /// yourself instead", the step they left), so neither a build with no client of ours nor someone signing
        /// in again is ever shown the choice.
        indirect case signIn(SignInWay?, back: Welcome?)
    }
    /// Set with `.signedOut` when onboarding opens (`firstWelcome`), then moved only by the person: Continue
    /// (`chooseWay`), Back (`goBack`), "Run it yourself instead" (`runItYourselfInstead`). A step the person
    /// moved to outlasts a failed sign-in (`showOnboarding`) until a sign-in works. Not part of `phase`, so none
    /// of these writes can race a sign-in's ownership of it.
    private(set) var welcome: Welcome = .choice
    /// Whether the sign-in in flight goes through our Google client (no client of the person's own). Until Google
    /// verifies Farnsworth, our project lets in only the accounts on its test-user list, so the signing-in screen
    /// offers to explain a refusal (`SigningInView.showsRefusal`).
    private(set) var signsInThroughOurs = false
    /// Someone whose mail is already on this Mac, signing in again (review 2026-12-18, accounts #3).
    enum Returning: Equatable {
        /// The one account to sign in with, by address: another is refused.
        case account(String)
        /// The first account was removed and more than one other is signed out: any of them will do.
        case several
    }
    /// Set with `.signedOut` when onboarding opens, so the sign-in can say the mail is kept; nil for a new
    /// install, whose screen it otherwise looks exactly like.
    private(set) var returning: Returning?
    /// The account whose Account Added sheet Settings has up (`AccountsSettingsModel.onAccountSetupChanged`).
    /// Kept here because an add made while signed out opens its sheet before there is a mailbox to tell.
    private var setupOpenInSettings: String?

    /// Settings opened (or closed, with nil) an Account Added sheet: the mailbox, now or once it opens, does
    /// not present the same one.
    public func accountSetupInSettings(_ accountID: String?) {
        setupOpenInSettings = accountID
        if case .ready(let coordinator) = phase { coordinator.accountSetupInSettings(accountID) }
    }

    /// The in-flight interactive sign-in, held so `cancelSignIn` can cancel it. Cancelling propagates
    /// into `GoogleOAuth.waitForCode`, which tears down the loopback listener and resumes.
    private var signInTask: Task<Void, Error>?
    private let store: MailStore
    private let auth: any Authenticating
    /// The first sign-in's client step (`app/own-client-design.md`): on from the start in a build with
    /// no client of ours.
    @ObservationIgnored public private(set) lazy var ownClientStep = OwnClientStepModel(reader: auth.clientReader)
    private let sync: any MailSyncing
    private let flush: any MutationFlushing
    private let outbox: any Outboxing
    private let bodyFetch: any BodyFetching
    private let search: any Searching

    public init(store: MailStore, auth: any Authenticating, sync: any MailSyncing, flush: any MutationFlushing,
                outbox: any Outboxing = NoOutbox(), bodyFetch: any BodyFetching = NoBodyFetch(),
                search: any Searching = NoSearch(),
                notifications: any Notifying = NoNotifications(),
                labels: any LabelManaging = NoLabelManaging(),
                backfill: any Backfilling = NoBackfill(),
                contacts: any ContactsRefreshing = NoContactsRefresh(),
                accounts: any AccountManaging = NoAccountManagement(),
                filters: any FilterManaging = NoFilterManaging(),
                pushHandoff: PushHandoff = .none,
                spotlightUsage: any SpotlightUsageRecording = NoSpotlightUsage()) {
        self.store = store; self.auth = auth; self.sync = sync; self.flush = flush; self.outbox = outbox
        self.pushHandoff = pushHandoff
        self.spotlightUsage = spotlightUsage
        self.bodyFetch = bodyFetch
        self.search = search
        self.notifications = notifications
        self.labels = labels
        self.backfill = backfill
        self.contacts = contacts
        self.accounts = accounts
        self.filters = filters
    }

    /// The notification extension's cursors and bannered ids, handed to the coordinator (GRE-284 step 3).
    private let pushHandoff: PushHandoff

    /// Where opened mail is reported to Spotlight, handed to the coordinator (GRE-784).
    private let spotlightUsage: any SpotlightUsageRecording

    /// Gmail's filters, handed to the coordinator for Block and Unblock (GRE-577).
    private let filters: any FilterManaging

    /// Handed to the coordinator, for the status bar's Sign In when an account's sign-in expired.
    private let accounts: any AccountManaging

    private let notifications: any Notifying
    /// Managing the label SET, for the sidebar's menu (GRE-192, GRE-217).
    private let labels: any LabelManaging
    /// The background download of older mail, handed to the coordinator (progressive sync, 2026-09-25).
    private let backfill: any Backfilling
    /// The Google contacts refresh, handed to the coordinator (GRE-381).
    private let contacts: any ContactsRefreshing

    /// Called on launch: silently reuse a token if possible, else show onboarding.
    /// Re-entrancy guarded (GRE-270): SwiftUI can re-invoke the driving `.task`, and a second
    /// overlapping `start()` would otherwise run `enterData` (and a second first sync) concurrently.
    /// `@MainActor` makes the check-then-set atomic.
    ///
    /// **Signed out only when NO account has credentials** (GRE-205), not when one hardcoded account
    /// does not. A store read failure is treated the same as "no accounts": onboarding, rather than a
    /// crash on launch.
    public func start() async {
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        let accounts = (try? await store.accounts()) ?? []
        var anySignedIn = false
        for account in accounts where await auth.hasSilentCredentials(accountID: account.id) {
            anySignedIn = true
            break
        }
        if anySignedIn { await enterData() }
        else { await showOnboarding(accounts) }
    }

    /// The welcome step is worked out before anything is written, so the switches, the step, the client step
    /// and `.signedOut` land together, with no suspension between them.
    ///
    /// A step the person moved to in this run (one with a Back) is kept, client step and all: after a failed
    /// sign-in, Try Again returns them where they were. The store cannot say which way they chose: `LiveAuth`
    /// records the mailbox's address before its last step and, if that step fails, puts the account's client
    /// back to none, so the store then reads as someone signing in again through ours.
    private func showOnboarding(_ accounts: [Account]) async {
        onboardingServices = AccountServices.initialChoices(for: accounts.first { $0.id == Account.migratedID })
        returning = await returningPerson(accounts)
        if case .signIn(_, back: _?) = welcome {
            phase = .signedOut
            return
        }
        let (step, client) = await firstWelcome(accounts)
        show(step)
        if case .signIn(.own?, _) = step, let client {
            ownClientStep.clientID = client.id
            ownClientStep.clientSecret = client.secret
        }
        phase = .signedOut
    }

    /// Who is coming back, from the accounts that have an address AND have synced: an address alone can be
    /// left by a first sign-in that failed at its last step, with no mail behind it. The first account when
    /// it is one of them, since it is the one the welcome screen signs in.
    private func returningPerson(_ rows: [Account]) async -> Returning? {
        guard let unsynced = try? await store.accountsMissingSyncState() else { return nil }
        let kept = rows.filter { $0.email != nil && !unsynced.contains($0.id) }
        if let first = kept.first(where: { $0.id == Account.migratedID }) ?? (kept.count == 1 ? kept.first : nil),
           let address = first.email {
            return .account(address)
        }
        return kept.isEmpty ? nil : .several
    }

    /// Moves the welcome screen to `step`, the client step following its way: on for the person's own client
    /// (whatever they typed is kept), off for ours. The choice and the single screen leave it as it is.
    private func show(_ step: Welcome) {
        switch step {
        case .signIn(.own?, _): ownClientStep.isOn = true
        case .signIn(.ours?, _): ownClientStep.isOn = !ownClientStep.canUseBuiltIn
        case .choice, .signIn(nil, _): break
        }
        welcome = step
    }

    /// Where the welcome screen opens (`app/invitation-plan.md`, Task 3), in this order:
    /// 1. A build with no client of ours has one way, the person's own client: straight to it.
    /// 2. An account signing in again (the account onboarding signs in, `Account.migratedID`, has signed in before;
    ///    the same test as `AccountServices.initialChoices`): straight back to its own way, never the choice
    ///    (design, "Returning people"). An account on its own client gets that client filled in, so Google's
    ///    button is ready and nothing has to be found again; it can still be replaced there.
    /// 3. Some other account signed in before (the first one was removed, the rest are signed out): which way the
    ///    next sign-in takes is not known, so the single screen with both.
    /// 4. Anyone else chooses.
    private func firstWelcome(_ rows: [Account]) async -> (Welcome, GoogleClientCredentials?) {
        let again = rows.contains { $0.id == Account.migratedID && $0.email != nil }
        let client = again ? await accounts.ownClient(id: Account.migratedID) : nil
        if !auth.clientReader.hasBuiltInClient { return (.signIn(.own, back: nil), client) }
        if again { return (.signIn(client == nil ? .ours : .own, back: nil), client) }
        if rows.contains(where: { $0.email != nil }) { return (.signIn(nil, back: nil), nil) }
        return (.choice, nil)
    }

    /// Continue on the choice: that way's sign-in, with Back to the choice.
    func chooseWay(_ way: SignInWay) {
        show(.signIn(way, back: .choice))
    }

    /// Back from a way's sign-in to where the step says.
    func goBack() {
        guard case .signIn(_, back: let back?) = welcome else { return }
        show(back)
    }

    /// "Run it yourself instead" on the signing-in screen, after Google turned an account away from our project:
    /// the sign-in in flight is canceled (`cancelSignIn` owns that phase change) and the free way's sign-in
    /// opens. Its Back goes to the choice for someone who chose, and for someone who was never shown the choice
    /// (signing in again, or the single screen), to the step they left, so they still never see it.
    func runItYourselfInstead() {
        let left = welcome
        cancelSignIn()
        if case .signIn(_, back: nil) = left {
            show(.signIn(.own, back: left))
        } else {
            show(.signIn(.own, back: .choice))
        }
    }

    /// "Try again" from the `.failed` card (GRE-270): return to `.checking` and re-run startup, which
    /// re-enters the mailbox if credentials are valid (a transient sync failure) or shows onboarding
    /// again if sign-in itself failed. Previously `.failed` was a dead end needing an app relaunch.
    public func retry() async {
        phase = .checking
        await start()
    }

    /// The "Sign in with Google" button. `services` are the Google services the user chose to switch
    /// on alongside Gmail (GRE-383).
    public func signIn(services: Set<GoogleService>, client: GoogleClientCredentials? = nil) async {
        phase = .signingIn
        signsInThroughOurs = client == nil
        let task = Task { [auth] in try await auth.signInInteractively(services: services, client: client) }
        signInTask = task
        // Only the sign-in that still OWNS `signInTask` may write `phase`. Matching on the error type
        // instead does not work: `GoogleOAuth` resolves a cancelled wait with `OAuthError.canceled`,
        // not `CancellationError` (and `FarnsworthUI` cannot even see `OAuthError` — it links MailStore
        // only), so a `catch is CancellationError` arm never fires and the catch-all overwrites the
        // `.signedOut` that `cancelSignIn` just set with a `.failed` card. Ownership is also what stops
        // a slow unwind from sign-in #1 clobbering a newer sign-in #2 or an already-`.ready` session.
        defer { if signInTask == task { signInTask = nil } }
        do {
            try await task.value
            guard signInTask == task else { return }
            // Past the point of no return: auth succeeded, so Cancel no longer applies. Releasing
            // ownership here stops a Cancel pressed during `enterData()` (phase is still `.signingIn`
            // across its first awaits) from writing `.signedOut` only for `enterData` to overwrite it.
            signInTask = nil
            // The way chosen for this sign-in is spent: a later welcome screen (the last account removed) starts
            // over from the store, not from what was chosen now (`showOnboarding` keeps a chosen step).
            welcome = .choice
            // Registers for closed-app notifications now, not at the next launch (review 2026-12-18, 5 #1).
            // Before the first sync: the account is signed in whatever that sync does.
            pushHandoff.accountsChanged()
            await enterData()
        } catch {
            guard signInTask == task else { return }   // cancelSignIn, or a newer sign-in, owns the phase
            // OAuthError is a LocalizedError, so this is user-facing (e.g. "Sign-in was canceled."),
            // not the raw "…(OAuthError error N.)". No "Sign-in failed:" prefix — the messages stand alone.
            phase = task.isCancelled ? .signedOut : .failed(error.localizedDescription)
        }
    }

    /// Back out of an in-flight interactive sign-in (GRE-270). Closing the consent tab sends NOTHING
    /// back to the loopback, so the flow never completes on its own and `.signingIn` was a dead end —
    /// force-quit was the only exit. Sets `.signedOut` directly rather than waiting for the cancelled
    /// task to unwind, so the UI recovers immediately even if the auth implementation ignores
    /// cancellation.
    public func cancelSignIn() {
        guard let task = signInTask else { return }   // nothing in flight (or already succeeded)
        task.cancel()
        signInTask = nil
        phase = .signedOut
    }

    /// Apply a Phase 1 progress tick. Ticks hop to the main actor via separate tasks, so guard
    /// monotonic — a late-arriving smaller `done` must not make the bar jump backward.
    private func setSyncProgress(_ done: Int, _ total: Int) {
        if done >= (syncProgress?.done ?? 0) { syncProgress = (done, total) }
    }

    /// Re-evaluate after the Accounts pane changes something. Removing the last account forgets the
    /// last credential, so this lands on `.signedOut` and the window shows onboarding again.
    ///
    /// The other way round too (review 2026-12-18, accounts #2): an account added in Settings while this
    /// window shows the welcome screen opens the mailbox, which nothing else would do before a relaunch.
    /// The phase leaves `.signedOut` before anything is awaited, so Google's button cannot start a sign-in
    /// underneath the mailbox opening.
    ///
    /// **Guarded to `.ready` and `.signedOut` on purpose, and DO NOT broaden it to cover `.syncing`.** Only the task
    /// that owns a phase transition may write `phase`, which is GRE-270's Cancel bug verbatim: a
    /// second writer set `.signedOut` while a still-running sign-in later overwrote it with `.failed`,
    /// and the fix there was ownership, not a wider guard. `enterData()` owns every transition out of
    /// `.syncing`; if `accountsChanged()` could also write `.signedOut` from there, it could set that
    /// while `enterData` is suspended mid-`await`, and `enterData` would then land `.ready` or
    /// `.failed` straight over it. Removing the last account WHILE `.syncing` is real (⌘, is a system
    /// menu item and `services.store` is set before the sync starts, in `FarnsworthApp`), and it is
    /// still handled correctly: the sole account's sync then has nothing to sync against, so it fails,
    /// `enterData` lands `.failed`, and `retry()` re-reads the (now empty) account set and resolves to
    /// `.signedOut` on its own; see
    /// `testRemovingTheLastAccountWhileSyncingLandsOnFailedThenSignsOut`.
    public func accountsChanged() async {
        switch phase {
        case .ready, .signedOut: break
        default: return
        }
        var anySignedIn = false
        let accounts = (try? await store.accounts()) ?? []
        for account in accounts where !anySignedIn {
            anySignedIn = await auth.hasSilentCredentials(accountID: account.id)
        }
        // Read again after the waits above: a sign-in may have started on the welcome screen meanwhile.
        switch phase {
        case .ready where !anySignedIn:
            await showOnboarding(accounts)
        case .signedOut where anySignedIn:
            // The step chosen there is spent, as after a sign-in made there (`signIn`).
            welcome = .choice
            phase = .checking
            await start()
        default: break
        }
    }

    /// Open the mailbox: when no account has synced yet, Phase 1 (the newest 2,000 messages per
    /// account) runs behind the spinner; otherwise it opens at once and freshens with a background
    /// delta, which also gives any account without a cursor its Phase 1. The rest of each mailbox
    /// arrives later through the backfill, never behind the spinner.
    ///
    /// **Which accounts have never synced, rather than whether ONE hardcoded account has** (GRE-205).
    /// The old question, `store.syncState()` defaulted to `Account.migratedID`, made "have I synced?"
    /// a fact about that one row rather than about the store: deleting it flipped a healthy
    /// multi-account install back into "first run" and first-synced against an account that no longer
    /// existed. One set answers three questions at once: a newly added account is missing a cursor, a
    /// deleted account is simply not in it, and a fresh install has every account in it.
    ///
    /// **Reaches `.ready` the moment at least one account synced** (review finding, GRE-205 fix round
    /// 1). Only when EVERY account in `missing` failed does this stay `.failed`. "Nothing worked" is a
    /// failure; "something worked" is a mailbox with a problem in it, and the problem account's mail
    /// (never fetched) is not lost by anything downstream deciding to enter the mailbox anyway. The
    /// single-account case is unchanged: with one account, "something worked" and "everything worked"
    /// are the same fact.
    private func enterData() async {
        let missing = (try? await store.accountsMissingSyncState()) ?? []
        let all = ((try? await store.accounts()) ?? []).map(\.id)
        var firstSyncFailures: [AccountSyncFailure] = []
        // The splash only when NO account can show mail yet (progressive sync, 2026-09-25). Blocking
        // on every account without a cursor locked a synced mailbox behind a new account's hours-long
        // first sync. Now a first sync is Phase 1 (bounded: one listing plus 2,000 messages), and an
        // account added later gets it from the launch sync below, in the background.
        if !missing.isEmpty && Set(missing) == Set(all) {
            // Reset BEFORE the sync (not after): the ticks hop to the main actor via separate tasks, so
            // nil-ing after would race them (and would leave the monotonic guard stuck high for a later
            // re-sync). Reset here resets the guard; the leftover final value is invisible under .ready.
            syncProgress = nil
            phase = .syncing
            let failures = await sync.initialSync(accounts: missing, onProgress: { [weak self] done, total in
                Task { @MainActor in self?.setSyncProgress(done, total) }
            })
            let failedIDs = Set(failures.compactMap(\.accountId))
            let succeeded = Set(missing).subtracting(failedIDs)
            guard !succeeded.isEmpty else {
                // Every account we tried failed: nothing to show, so this genuinely is a failure.
                let message = failures.first?.message ?? "Sync failed."
                phase = .failed("Sync failed: \(message)")
                return
            }
            firstSyncFailures = failures
        }
        // Recover rows a crash stranded mid-send. Must NOT move into MailboxCoordinator.start(), which
        // can run more than once / concurrently and would reset a row a live flush just claimed. Once
        // per store, so once per process (review 3-compose-send #5): this runs again for every reopened
        // mailbox window, while the closed window's coordinator may still be sending a row.
        try? await store.resetSendingOutboxRowsOnce()
        let coordinator = MailboxCoordinator(store: store, flush: flush, sync: sync, backfill: backfill,
                                             contacts: contacts,
                                             outbox: outbox,
                                             bodyFetch: bodyFetch, search: search,
                                             notifications: notifications, labels: labels,
                                             accounts: accounts,
                                             filters: filters,
                                             // GRE-208: the instance Settings > Accounts writes.
                                             accountColors: .shared,
                                             initialSyncFailures: firstSyncFailures,
                                             // GRE-574: the one-click POST and the sender's page.
                                             oneClick: LiveOneClickUnsubscriber(),
                                             openURL: { NSWorkspace.shared.open($0) },
                                             pushHandoff: pushHandoff,
                                             spotlightUsage: spotlightUsage)
        if let setupOpenInSettings { coordinator.accountSetupInSettings(setupOpenInSettings) }
        // `.ready` as soon as the first mailbox is listed, so the window does not wait for the unread
        // counts, which `start()` reads after it (overnight perf P5). Once only: the fallback below
        // covers a `start` that returned without calling back.
        var shown = false
        await coordinator.start(listReady: { [weak self] in
            shown = true
            self?.phase = .ready(coordinator)
        })
        if !shown {
            phase = .ready(coordinator)
            // GRE-635 fix round 1: a Focus written after `start`'s last re-read but before this
            // `.ready` found nothing to tell. Idempotent when nothing changed. (On the `listReady` path
            // the session is `.ready` before `start`'s re-read, so there is no such window.)
            await coordinator.focusChanged()
        }
        // Route the launch delta through the coordinator's guarded syncNow() so it shares the
        // single-in-flight guard with the manual/timer/post-send triggers (no double delta if the
        // user hits refresh during the launch window) and reloads the sidebar (unread badges) too.
        // Launch: covers "I made a label in Gmail, then came back to the app" (GRE-485).
        // Unconditional since progressive sync: this is also what gives a never-synced account its
        // Phase 1, via `MailSyncing.delta()`.
        Task { [weak coordinator] in await coordinator?.syncNow(reconcilingLabels: true) }
    }
}
