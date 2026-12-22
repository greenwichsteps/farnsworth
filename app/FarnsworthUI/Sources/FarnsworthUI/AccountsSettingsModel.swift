import Foundation
import MailStore

/// Settings > Accounts (GRE-205): add, remove and reorder the accounts a mailbox scope can choose
/// between.
///
/// Every write here takes effect the moment it runs -- add and remove each hit the store (and, for
/// add, a real OAuth round trip) inline, and a drag persists on drop. There is no draft the user could
/// walk away from, which is why this pane does NOT join `WindowCloseGuard` the way
/// `VacationSettingsPane` does: that guard exists because `updateVacation` is a full PUT the user
/// explicitly defers with a Save button, so a window close can discard real unsaved edits. Nothing
/// here is deferred, so there is nothing a close could discard.
@MainActor
@Observable
public final class AccountsSettingsModel {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        /// `Account.title`: the nickname when set, else the address (GRE-384).
        public let title: String
        /// Falls back to the id rather than rendering blank, matching `ScopePicker.title`: an account
        /// that has not synced yet has no resolved address.
        public let address: String
        public let state: State
        /// GRE-383: the Google services this account has switched on.
        public let services: Set<GoogleService>
        /// A line under a switched-on service Google did not grant.
        public let serviceNotes: [GoogleService: String]
        /// GRE-284: both identity scopes granted, so the push relay can be asked to notify while closed.
        public let grantsIdentity: Bool
        /// A switched-off service whose scopes Google still lists as granted (it has no per-scope revoke).

        init(id: String, title: String, address: String, state: State,
             services: Set<GoogleService> = [], serviceNotes: [GoogleService: String] = [:],
             grantsIdentity: Bool = true) {
            self.grantsIdentity = grantsIdentity
            self.id = id; self.title = title; self.address = address; self.state = state
            self.services = services; self.serviceNotes = serviceNotes
        }

        init(account: Account, state: State) {
            let granted = account.grantedScopeSet
            self.init(
                id: account.id, title: account.title, address: account.email ?? account.id, state: state,
                services: account.services,
                serviceNotes: Self.notes(services: account.services, granted: granted),
                grantsIdentity: AccountServices.grantsIdentity(granted))
        }

        /// The line under a switched-on service Google did not grant. A service switched off while
        /// Google still lists it gets no line (founder, 2026-11-04: not necessary).
        static func notes(services: Set<GoogleService>, granted: Set<String>) -> [GoogleService: String] {
            var out: [GoogleService: String] = [:]
            for s in GoogleService.allCases {
                if services.contains(s), !AccountServices.isGranted(s, granted: granted) {
                    out[s] = "Google did not grant access."
                }
            }
            return out
        }

        func with(state: State) -> Row {
            Row(id: id, title: title, address: address, state: state, services: services,
                serviceNotes: serviceNotes, grantsIdentity: grantsIdentity)
        }

        /// One account's sync state (GRE-556), from the mailbox's own facts: its sync failures and its
        /// download progress. Derived only in `of(failure:progress:)`; said only by `line(signingIn:)`.
        public enum State: Equatable, Sendable {
            /// Nothing failed and nothing is downloading.
            case upToDate
            /// This launch's first sync has not reached the account yet, so nothing is known.
            case checking
            /// `updating`: re-checking mail already here after Gmail lost the history ("Updating mail").
            case syncing(done: Int, total: Int, updating: Bool = false)
            /// The last sync could not reach Google from this Mac (`AccountSyncFailure.offline`).
            case offline
            case failed(String)
            /// Google refused this account's stored sign-in: the row offers Sign In Again, which keeps
            /// the account and its mail (founder, 2026-09-29).
            case needsSignIn

            /// A failure outranks progress: it is the more urgent fact, since it says the download has
            /// stopped. Of the failures, an expired sign-in comes first (only signing in fixes it),
            /// then offline, then the rest with their own message.
            /// Until this launch's first sync has walked the account (`synced`), "up to date" would be a
            /// guess, so it is `checking` (founder, 2026-11-26).
            static func of(synced: Bool, failure: AccountSyncFailure?, progress: BackfillProgress?) -> State {
                if let failure {
                    if failure.needsSignIn { return .needsSignIn }
                    if failure.offline { return .offline }
                    return .failed(failure.message)
                }
                if let progress { return .syncing(done: progress.done, total: progress.total, updating: progress.updating) }
                return synced ? .upToDate : .checking
            }

            /// The one line the Accounts pane shows for the account, in its list and beside its
            /// address. A download says what the sidebar's footer says (`DownloadProgressFooter.line`).
            /// A failure says what the status bar says, less the address the pane already shows.
            func line(signingIn: Bool) -> String {
                switch self {
                case .upToDate: return "Up to date"
                case .checking: return "Checking for mail…"
                case .syncing(let done, let total, let updating):
                    return DownloadProgressFooter.line(
                        fraction: total > 0 ? Double(min(done, total)) / Double(total) : nil, updating: updating)
                case .offline: return "Offline"
                case .failed: return "Could not sync"
                case .needsSignIn: return signingIn ? "Finish signing in in your browser." : "Signed out"
                }
            }

            /// Under the line in the account's detail, where the line alone would alarm or leave the
            /// user guessing: the sign-in's reassurance, a failure's own reason.
            var explanation: String? {
                switch self {
                case .needsSignIn: return "Google sign-in expired. Your mail is still here."
                case .failed(let message): return message
                case .upToDate, .checking, .syncing, .offline: return nil
                }
            }
        }
    }

    public private(set) var rows: [Row] = []
    /// The accounts signed in through their owner's own Google client (`app/own-client-design.md`).
    public private(set) var ownClientIDs: Set<String> = []
    /// The Add Account sheet's client step: on from the start in a build with no client of ours.
    @ObservationIgnored public private(set) lazy var addClientStep = OwnClientStepModel(reader: accounts.clientReader)
    /// The account whose client is being switched (signing in again through the other client), if any.
    public private(set) var switchingClient: String?
    /// Held so `cancelSwitchClient` can cancel it; ownership decides who writes state, as in `add()`.
    private var switchTask: Task<Void, Error>?
    /// The move last canceled, until it has let go.
    private var canceledSwitch: Task<Void, Error>?
    /// Guards the Add button. Interactive OAuth opens a browser and can take a while; a dead-looking
    /// button reads as broken rather than busy.
    public private(set) var isAdding = false
    /// The in-flight add, held so `cancelAdd` can cancel it. See `add()` for why ownership of this,
    /// not the error type, decides who may write state.
    private var addTask: Task<String, Error>?
    public private(set) var errorMessage: String?
    /// Per account, the services whose Connect is waiting on Google's page (GRE-383). The pane shows
    /// their switches on and disabled, and a repeat (a double click) is ignored rather than opening a
    /// second page.
    public private(set) var connecting: [String: Set<GoogleService>] = [:]
    /// Held per account and service so `cancelConnect` can cancel them; ownership decides who clears
    /// `connecting`, as in `signInAgain` (a cancelled connect finishing late must not clear a later one).
    private var connectTasks: [String: [GoogleService: Task<Void, Error>]] = [:]
    /// The account whose sign-in-again is waiting on the browser, if any. One at a time, like Add.
    public private(set) var signingInAgain: String?
    /// Held so `cancelSignInAgain` can cancel it; ownership decides who writes state, as in `add()`.
    private var signInAgainTask: Task<Void, Error>?
    /// Fires after a successful sign-in-again, with the account id, so the mailbox window can drop that
    /// account's now-stale failure and sync at once. `MailboxCoordinator` owns the failures this pane
    /// reads, so this pane only reports the fact, as `onAccountsChanged` does (founder, 2026-09-29).
    public var onSignedInAgain: ((String) -> Void)?
    /// Fires after an account granted the identity scopes (GRE-284), with its id. A new grant is not a
    /// defaults write, so the app target wires this to refresh the push registrations.
    public var onIdentityConnected: ((String) -> Void)?
    /// Fires after the Contacts switch changed for an account (GRE-381), with the account and its new
    /// state, so the mailbox's photos follow: on refreshes that account at once rather than in six
    /// hours, off reloads so its photos vanish. Settings is its own window and shares no environment
    /// with the mailbox, so the app target wires this, as it does `onSignedInAgain`.
    public var onContactsChanged: ((String, Bool) -> Void)?
    /// Reset Local Copy (founder, 2026-09-29), answered by the mailbox window's coordinator, which is
    /// what keeps sync away while the cache is emptied. When there is no mailbox to ask it answers
    /// `.failed` rather than resetting behind a sync's back; nil only where Settings is built without
    /// it (tests, previews), which disables the button.
    public var resetLocalCopy: ((String) async -> LocalCopyResetOutcome)?
    /// The account whose reset is running.
    public private(set) var resettingLocalCopy: String?
    /// What the last reset said, success included: a reset that finishes silently looks like nothing
    /// happened, and the mail reappearing takes a while.
    public private(set) var resetNotice: String?

    /// The sheet over this pane (GRE-384): the Account Added form after an add made here. The pane
    /// presents it; nothing else in the app does for an add made here (spec 3.6).
    public private(set) var setup: AccountSetupModel? {
        didSet {
            if oldValue?.accountID != setup?.accountID { onAccountSetupChanged?(setup?.accountID) }
        }
    }

    /// Fires with the account whose sheet this pane now has up, or nil when it has none (GRE-384
    /// final review M2). Wired to `MailboxCoordinator.accountSetupInSettings`, so the mailbox window
    /// neither presents the same account a second time nor keeps a stale sheet for it.
    public var onAccountSetupChanged: ((String?) -> Void)?

    /// Fires after any add or remove, with what remains. This is how the pane reaches the mailbox
    /// window across the scene boundary (Settings is its own `Scene`, separate from the mailbox
    /// `WindowGroup`) for Task 9's scope write and the sign-out wire, without THIS model importing
    /// anything about sessions or coordinators -- it only ever reports the store's own account list.
    public var onAccountsChanged: (([Account]) -> Void)?

    /// The selected account's Description, Categorized Inbox and Notifications, edited in place beside
    /// the list (founder, 2026-11-04: Apple Mail's layout). Nil with nothing selected. Not reported
    /// through `onAccountSetupChanged`: an inline save completes the account's setup in the store, and
    /// `MailboxCoordinator.accountSettingsChanged` withdraws a pending mailbox sheet from that.
    public private(set) var detail: AccountSetupModel?
    /// The account `select` was last asked for, so a slower earlier read cannot install its detail.
    private var selectedID: String?

    private let store: MailStore
    private let accounts: any AccountManaging
    private let notificationDefaults: NotificationDefaults
    /// What `MailboxCoordinator.syncFailures` currently holds (GRE-205, task 11), read fresh every time
    /// `rows` is rebuilt rather than held as a snapshot. A closure rather than a stored coordinator
    /// reference, matching `onAccountsChanged`: this model still never names `MailboxCoordinator` or
    /// `SessionModel`, only asks for the current answer to "what failed".
    /// Defaulted to "nothing failed" so every existing caller (previews, every test that does not care)
    /// is unaffected.
    private let currentFailures: () -> [AccountSyncFailure]
    /// What `MailboxCoordinator.backfillProgress` currently holds (progressive sync, 2026-09-25), read
    /// fresh every time `rows` is rebuilt for the same reason `currentFailures` is: a closure, not a
    /// stored coordinator reference, so this model still never names `MailboxCoordinator`. Defaulted to
    /// "nothing in flight" so every existing caller is unaffected.
    private let currentBackfill: () -> [String: BackfillProgress]
    /// The accounts this launch's sync has reached (`MailboxCoordinator.syncedThisLaunch`). Empty with
    /// no mailbox yet, so every row says it is checking rather than guessing.
    private let currentSynced: () -> Set<String>

    public init(store: MailStore, accounts: any AccountManaging,
                currentFailures: @escaping () -> [AccountSyncFailure] = { [] },
                currentBackfill: @escaping () -> [String: BackfillProgress] = { [:] },
                currentSynced: @escaping () -> Set<String> = { [] },
                notificationDefaults: NotificationDefaults = .standard) {
        self.store = store
        self.accounts = accounts
        self.notificationDefaults = notificationDefaults
        self.currentFailures = currentFailures
        self.currentBackfill = currentBackfill
        self.currentSynced = currentSynced
    }

    public func load() async {
        apply(await listed((try? await store.accounts()) ?? []))
        await loadOwnClients()
    }

    private func loadOwnClients() async {
        var own: Set<String> = []
        for row in rows where await accounts.usesOwnClient(id: row.id) { own.insert(row.id) }
        ownClientIDs = own
    }

    /// A client step for moving an account to its own client: on from the start.
    public func makeClientStep() -> OwnClientStepModel {
        OwnClientStepModel(reader: accounts.clientReader, startOn: true)
    }

    /// Whether this build has a client of ours to go back to.
    public var hasBuiltInClient: Bool { accounts.clientReader.hasBuiltInClient }

    /// Moves an account to its own client, or back to ours with nil, by signing in again through it
    /// (`AccountManaging.switchClient`). A failure changes nothing and says why.
    public func switchClient(id: String, to client: GoogleClientCredentials?) async {
        guard switchTask == nil else { return }
        switchingClient = id
        // A canceled move lets go of the account's notifications as it unwinds (`LiveAccountManagement`),
        // so the next one waits for that rather than overlapping it.
        let task = Task { [accounts, canceledSwitch] in
            _ = await canceledSwitch?.result
            try Task.checkCancellation()
            try await accounts.switchClient(id: id, to: client)
        }
        switchTask = task
        let result = await task.result
        if switchTask == task {   // else `cancelSwitchClient` owns the state
            switch result {
            case .success: errorMessage = nil
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
        // Canceled or not: the rows follow the store, and being told is what registers the account for
        // notifications again.
        _ = await reloadAndNotify()
        if switchTask == task {
            switchTask = nil
            switchingClient = nil
        }
        if canceledSwitch == task { canceledSwitch = nil }
    }

    /// Stop waiting on Google for a move to another client, for a tab that was closed or a client Google
    /// turned away on its own page (review 2026-12-18, accounts #4). The account stays on the client it had:
    /// `AccountManaging.switchClient` keeps nothing until the sign-in is complete.
    public func cancelSwitchClient() {
        guard let task = switchTask else { return }
        task.cancel()
        switchTask = nil
        switchingClient = nil
        canceledSwitch = task
    }

    /// Interactive sign-in for a second (or later) mailbox. On success or failure the list is reloaded
    /// from the store either way, because `AccountManaging.addAccount` promises to leave no row behind
    /// on a throw -- reloading is simply how that promise gets reflected here rather than assumed.
    ///
    /// Adding an account asks nothing (founder decision 2026-09-25): the scope picker is right there,
    /// so a second-account "together or separately?" question would be redundant with it. The new
    /// account's mail simply appears under whatever scope is already selected -- All Accounts by
    /// default -- with no dialog and no scope change of any kind.
    public func add(services: Set<GoogleService>, client: GoogleClientCredentials? = nil) async {
        isAdding = true
        let task = Task { [accounts] in try await accounts.addAccount(services: services, client: client) }
        addTask = task
        // Only the add that still OWNS `addTask` may write `isAdding` or `errorMessage`, the rule
        // `SessionModel.signIn` learned in GRE-270. Branching on the error type instead does not
        // work: a cancelled OAuth wait surfaces as `OAuthError.canceled` or `CancellationError`
        // depending purely on scheduling, and this package cannot see `OAuthError` at all. Ownership
        // is also what stops a cancelled add, unwinding late, from clearing the spinner of a newer
        // add the user started after pressing Cancel.
        let addedID: String
        do {
            addedID = try await task.value
        } catch {
            guard addTask == task else { return }   // cancelAdd, or a newer add, owns the state
            addTask = nil
            isAdding = false
            errorMessage = error.localizedDescription
            // The sheet goes back to the way's step, keeping the typed client, with the reason in it.
            if case .waiting(let way) = addStep { addStep = .signIn(way) }
            await reloadAndNotify()
            return
        }
        guard addTask == task else {
            // Cancel lost the race: the sign-in had already finished and created the account. It is
            // real, so show it, and offer its sheet like any other add. Its steps are over, unless a newer
            // add is waiting on Google in them: that one keeps its sheet (and its Cancel) after Account Added.
            if addTask == nil { addStep = nil }
            await reloadAndNotify()
            await presentAdded(id: addedID)
            return
        }
        addTask = nil
        isAdding = false
        errorMessage = nil
        // The steps are over; Account Added follows in the same sheet.
        addStep = nil
        await reloadAndNotify()
        await presentAdded(id: addedID)
    }

    /// The Add Account sheet's switches (GRE-383), before Google opens.
    public var addServices: Set<GoogleService> = Set(GoogleService.allCases)

    // MARK: - The Add Account sheet's steps

    /// Where the Add Account sheet is, in the welcome screen's steps (founder, 2026-12-11, "Two steps, like
    /// welcome"): the two ways side by side (`SignInWayCards`), then one way's services with the client fields for a
    /// personal project, then the wait for Google. The sheet stays up through the wait: an account Google turns away
    /// from our project stays on Google's "Access blocked" page and never comes back here (live check, 2026-12-11),
    /// so the sheet is where the explanation is offered. nil: no sheet, or Account Added (`setup`) after an add.
    enum AddStep: Equatable { case choice, signIn(SignInWay), waiting(SignInWay) }
    private(set) var addStep: AddStep?

    /// Back to the two ways, only where there was a choice: a build with no client of ours has one way.
    var addCanGoBack: Bool { addClientStep.canUseBuiltIn }

    /// Continue on one of the two ways. The client step keeps what was typed, so Back and in again loses nothing.
    func chooseAddWay(_ way: SignInWay) {
        addClientStep.isOn = way == .own
        addStep = .signIn(way)
    }

    func addGoBack() {
        guard addCanGoBack, case .signIn = addStep else { return }
        addStep = .choice
    }

    /// Continue to Google. Nothing opens until a personal project's client checks out (the reason shows under its
    /// fields); then the sheet waits, and `add` moves it on: Account Added, or back to the step with the reason.
    func continueAdd() async {
        guard case .signIn(let way) = addStep, let choice = addClientStep.choice() else { return }
        addStep = .waiting(way)
        let client: GoogleClientCredentials? = { if case .own(let c) = choice { return c }; return nil }()
        await add(services: addServices, client: client)
    }

    /// "Run it yourself instead" under the refusal: the sign-in through ours stops, and the personal project's step
    /// opens with Back to the two ways.
    func addRunItYourselfInstead() {
        cancelAdd()
        chooseAddWay(.own)
    }

    /// The sheet's Cancel, from any step: a sign-in in flight stops too.
    func dismissAdd() {
        cancelAdd()
        addStep = nil
    }

    /// "Google says Access blocked?" while the sheet waits on our project, by the signing-in screen's rule.
    func addShowsRefusal(offered: Bool) -> Bool {
        SigningInView.showsRefusal(throughOurs: addStep == .waiting(.ours), offered: offered)
    }

    /// The Add button: the sheet starts with every service on each time, as a first sign-in does,
    /// rather than with whatever the last add chose for a different account.
    public func beginAdd() {
        addServices = Set(GoogleService.allCases)
        addClientStep.reset()
        errorMessage = nil
        addStep = addClientStep.canUseBuiltIn ? .choice : .signIn(.own)
    }

    /// GRE-384: every successful add is followed by the Account Added sheet. An id the store does not
    /// hold (`NoAccountManagement` returns "") offers nothing.
    private func presentAdded(id: String) async {
        guard let account = try? await store.account(id: id) else { return }
        setup = AccountSetupModel(account: account, purpose: .added)
    }

    /// Continue on the Account Added sheet: save, then reload the rows and tell the mailbox, which
    /// reloads its sidebar, badges and list (`MailboxCoordinator.accountSettingsChanged`). A failed save
    /// keeps the sheet up.
    public func finishSetup() async {
        guard let current = setup else { return }
        guard await current.save(to: store) else { return }
        setup = nil
        await reloadAndNotify()
    }

    /// The list's selection changed: show that account's controls. An uncommitted Description on the
    /// account being left is saved first, so a click on another row cannot lose it.
    public func select(id: String?) async {
        guard id != selectedID || (id != nil && detail?.accountID != id) else { return }
        selectedID = id
        if let leaving = detail, leaving.accountID != id, leaving.nicknameChanged {
            await saveDetail(leaving, committingDescription: true)
        }
        guard let id else { detail = nil; return }
        let account = try? await store.account(id: id)
        guard selectedID == id else { return }   // a newer selection owns `detail`
        detail = account.map { AccountSetupModel(account: $0, purpose: .editing,
                                                 notificationDefaults: notificationDefaults) }
    }

    /// An inline edit: write `edited` (the detail it came from, which may no longer be the one shown)
    /// to its own account, then refresh the rows in their current order and tell the mailbox.
    /// `committingDescription` normalises the Description field first, as the store will keep it.
    public func saveDetail(_ edited: AccountSetupModel, committingDescription: Bool = false) async {
        if committingDescription {
            guard edited.nicknameChanged else { edited.normalizeNickname(); return }
            edited.normalizeNickname()
        }
        guard await edited.saveEdits(to: store) else { return }
        await refreshRows()
        if let known = try? await store.accounts() { onAccountsChanged?(known) }
    }

    /// Back out of an in-flight add. Closing the Google consent tab sends NOTHING to the loopback, so
    /// the sign-in never completes on its own; without this the pane spun for the 300s backstop with
    /// Add disabled throughout (founder, 2026-09-25, the GRE-270 hang reached from a second entry
    /// point). Cancelling the task is what matters, not just the spinner: it propagates into
    /// `GoogleOAuth`'s wait, which releases its loopback port at once. The spinner clears
    /// synchronously so the pane recovers even if an implementation ignores cancellation, and
    /// `LiveAccountManagement.addAccount` removes anything half-created on the way out.
    public func cancelAdd() {
        guard let task = addTask else { return }   // nothing in flight, or it already finished
        task.cancel()
        addTask = nil
        isAdding = false
        if case .waiting(let way) = addStep { addStep = .signIn(way) }
    }

    /// Sign in again to an account whose Google sign-in expired (`Row.State.needsSignIn`), keeping its
    /// id and all of its mail (founder, 2026-09-29). On a throw (a cancel, or a different mailbox
    /// picked in Google's chooser) nothing changes and the reason shows.
    public func signInAgain(id: String) async {
        guard signInAgainTask == nil, !isAdding else { return }
        signingInAgain = id
        let task = Task { [accounts] in try await accounts.reauthorize(id: id) }
        signInAgainTask = task
        do {
            try await task.value
            guard signInAgainTask == task else { return }
            signInAgainTask = nil
            signingInAgain = nil
            errorMessage = nil
            onSignedInAgain?(id)
        } catch {
            guard signInAgainTask == task else { return }   // cancelSignInAgain owns the state
            signInAgainTask = nil
            signingInAgain = nil
            errorMessage = error.localizedDescription
        }
        refreshStates()
    }

    /// GRE-284: Settings > Notifications' "Sign In Again…" for an account without the identity scopes.
    /// Shares `signInAgainTask`, so it cannot run beside a sign-in-again or an add. A throw (a cancel, a
    /// different mailbox) changes nothing and shows its reason; success reloads the rows so the line goes.
    public func connectIdentity(id: String) async {
        guard signInAgainTask == nil, !isAdding else { return }
        signingInAgain = id
        let task = Task { [accounts] in try await accounts.connectIdentity(id: id) }
        signInAgainTask = task
        do {
            try await task.value
            guard signInAgainTask == task else { return }
            signInAgainTask = nil
            signingInAgain = nil
            errorMessage = nil
            await refreshRows()
            onIdentityConnected?(id)
        } catch {
            guard signInAgainTask == task else { return }
            signInAgainTask = nil
            signingInAgain = nil
            errorMessage = error.localizedDescription
        }
    }

    /// GRE-383. On: ask Google for that one service on this account. Off: stop using it now; Google keeps
    /// listing the grant until the user removes it there (it has no per-scope revoke). A cancel changes
    /// nothing and says nothing; any other error (a different mailbox picked) shows its description.
    /// Always one service, never an empty set.
    ///
    /// A service Google still grants (switched off earlier; Google has no per-scope revoke) goes back
    /// on locally, without a Google page. A repeat while that service's Connect is open is ignored.
    public func setService(_ s: GoogleService, on: Bool, id: String) async {
        if on {
            await switchOn(s, id: id)
            return
        }
        do {
            try await store.setService(id: id, s, enabled: false)
            errorMessage = nil
            if s == .contacts { onContactsChanged?(id, false) }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refreshRows()
    }

    /// The `on` half of `setService`: run the connect as a held task, wait for it, then bring `rows`
    /// and the pending state in line with the store.
    private func switchOn(_ s: GoogleService, id: String) async {
        guard !(connecting[id]?.contains(s) ?? false) else { return }
        connecting[id, default: []].insert(s)
        let task = Task { [store, accounts] in
            if let account = try await store.account(id: id),
               AccountServices.isGranted(s, granted: account.grantedScopeSet) {
                try await store.setService(id: id, s, enabled: true)
            } else {
                try await accounts.connect(id: id, services: [s])
            }
        }
        connectTasks[id, default: [:]][s] = task
        // Whether this call still owns the pending state: false once `cancelConnect` cleared it
        // (or a later Connect took it over), so a cancelled one finishing late changes nothing.
        func owns() -> Bool { connectTasks[id]?[s] == task }
        func release() {
            guard owns() else { return }
            connectTasks[id]?[s] = nil
            if connectTasks[id]?.isEmpty == true { connectTasks[id] = nil }
            connecting[id]?.remove(s)
            if connecting[id]?.isEmpty == true { connecting[id] = nil }
        }
        var failure: Error?
        do { try await task.value } catch { failure = error }
        if let failure {
            if !(failure is CancellationError), owns(), !(await accountIsGone(id)) {
                errorMessage = failure.localizedDescription
            }
        } else if owns() {
            errorMessage = nil
        }
        // Clear the pending state only AFTER the rows reflect the store: clearing first showed the
        // switch off for the length of the refresh (GRE-560).
        await refreshRows()
        // A success counts even when Cancel was pressed meanwhile: a connect that had already been
        // adopted (the token and grant are kept synchronously) is in the store, so the row, and
        // the Contacts closure, follow the store rather than the click.
        if failure == nil, s == .contacts,
           (try? await store.account(id: id))?.services.contains(.contacts) == true {
            onContactsChanged?(id, true)
        }
        release()
    }

    /// True only when the store answers and no longer holds the account. A failed read is not "gone".
    private func accountIsGone(_ id: String) async -> Bool {
        do { return try await store.account(id: id) == nil } catch { return false }
    }

    /// What the confirmation says before a reset. The mail itself is Gmail's and is not touched.
    public func resetConfirmationMessage(for id: String) -> String {
        let name = rows.first(where: { $0.id == id })?.address ?? "this account"
        return "Farnsworth deletes its copy of \(name)'s mail on this Mac and downloads it again from "
            + "Gmail. Nothing in Gmail changes. Downloading a large mailbox again takes a while."
    }

    public func resetLocalCopy(id: String) async {
        guard let resetLocalCopy, resettingLocalCopy == nil else { return }
        resettingLocalCopy = id
        let outcome = await resetLocalCopy(id)
        resettingLocalCopy = nil
        resetNotice = outcome.message
        refreshStates()
    }

    /// Stop waiting on Google for this account's Connect, for a page that was closed (GRE-560). Cancels
    /// the held tasks (the loopback wait resolves on cancellation, GRE-270) and clears the pending
    /// state now; nothing is written and no error shows.
    public func cancelConnect(id: String) {
        guard let tasks = connectTasks[id] else { return }
        tasks.values.forEach { $0.cancel() }
        connectTasks[id] = nil
        connecting[id] = nil
    }

    /// Stop waiting on the browser, for a consent tab that was closed. Nothing changes.
    public func cancelSignInAgain() {
        guard let task = signInAgainTask else { return }
        task.cancel()
        signInAgainTask = nil
        signingInAgain = nil
    }

    /// Removes an account, then reloads `rows` FROM THE STORE rather than dropping the row locally, so
    /// the list can never disagree with what was actually deleted. Removing the LAST account is
    /// allowed (there is nowhere in this pane that refuses it); `onAccountsChanged` is what lets the
    /// caller notice the mailbox has nobody signed in any more and return to onboarding.
    ///
    /// Any account can go, the first one included (founder, 2026-09-29). GRE-205 fix wave C1 used to
    /// refuse the first account while another survived, because the vacation responder was built from
    /// its credentials alone; every service now takes the account per call, vacation last.
    public func remove(id: String) async {
        do {
            try await accounts.removeAccount(id: id)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        await reloadAndNotify()
    }

    /// A drag in the list. Applied to `rows` immediately (so the list does not snap back while the
    /// write is in flight) and persisted via `setAccountOrder`, which is the one place that writes
    /// `sortIndex` at all.
    public func move(fromOffsets: IndexSet, toOffset: Int) async {
        rows.move(fromOffsets: fromOffsets, toOffset: toOffset)
        try? await store.setAccountOrder(rows.map(\.id))
        // The mailbox window's picker, Go menu and ⌃⌘ digits follow the order too; unreported, they
        // kept the old one until relaunch (live check, 2026-12-05). Read back, so what is reported is
        // what was saved.
        if let known = try? await store.accounts() { onAccountsChanged?(known) }
    }

    /// Has to say where the mail still is, or "delete" reads as "lose". Falls back to the id for the
    /// same reason `Row.address` does.
    ///
    /// `unsent` is what removing discards; nil when it could not be read. A message in the Outbox is a Gmail
    /// draft waiting to be sent, so its text is not lost, only the sending.
    func confirmationMessage(for id: String, unsent: Unsent? = Unsent()) -> String {
        let address = rows.first(where: { $0.id == id })?.address ?? id
        let removed = "\(address) will be removed from Farnsworth."
        guard let unsent else {
            return "\(removed) Changes made here that have not reached Gmail, and messages in the Outbox, will be "
                + "discarded. Everything else stays in Gmail, and you can add it back at any time."
        }
        if unsent == Unsent() {
            return "\(removed) Its mail stays in Gmail untouched, and you can add it back at any time."
        }
        var parts = [removed]
        if unsent.changes > 0 {
            parts.append(unsent.changes == 1
                ? "1 change made here has not reached Gmail and will be discarded."
                : "\(unsent.changes) changes made here have not reached Gmail and will be discarded.")
        }
        if unsent.messages > 0 {
            parts.append(unsent.messages == 1
                ? "1 message in the Outbox will not be sent. It stays in Gmail's Drafts."
                : "\(unsent.messages) messages in the Outbox will not be sent. They stay in Gmail's Drafts.")
        }
        parts.append("Everything else stays in Gmail, and you can add the account back at any time.")
        return parts.joined(separator: " ")
    }

    /// The question Remove asks, with what it says about this account worked out (`prepareRemoval`).
    struct Removal: Identifiable, Equatable {
        let id: String
        let address: String
        let message: String
    }
    /// The minus button waits while the question is being worked out.
    private(set) var isPreparingRemoval = false

    /// What to ask before removing `id` (review 2026-12-18, sync #2). The queue of changes and the Outbox are
    /// the two things here Gmail does not hold, and removing the account deletes both. So queued changes are
    /// sent first, for at most `limit`, and the question counts what is left; offline, that is all of it. The
    /// Outbox is not sent: a message there may be inside its Undo Send hold, or refused by Gmail. Nil when
    /// the account is gone, or another question is being worked out.
    func prepareRemoval(id: String, waiting limit: Duration = .seconds(3)) async -> Removal? {
        guard !isPreparingRemoval, let row = rows.first(where: { $0.id == id }) else { return nil }
        isPreparingRemoval = true
        defer { isPreparingRemoval = false }
        if (try? await store.pendingMutations(accountId: id))?.isEmpty == false {
            await Deadline.wait(limit) { [accounts] in await accounts.sendQueuedChanges(id: id) }
        }
        let unsent: Unsent?
        do {
            unsent = Unsent(changes: try await store.pendingMutations(accountId: id).count,
                            messages: try await store.outboxListing(accountId: id).count)
        } catch {
            unsent = nil
        }
        return Removal(id: id, address: row.address, message: confirmationMessage(for: id, unsent: unsent))
    }

    /// What this Mac holds for an account that Gmail does not: changes still queued, and the Outbox.
    struct Unsent: Equatable {
        var changes = 0
        var messages = 0
    }

    /// The freshest failure and backfill progress per account (GRE-205 task 11, progressive sync
    /// 2026-09-25). A row's state is a snapshot from whenever `rows` was last rebuilt, not a live
    /// subscription in itself -- `refreshStates()` below is what makes it feel live, by calling back in
    /// here on the account list this already has, on a timer, without a store read of its own.
    ///
    /// A failure outranks progress: it is the more urgent fact, since it says the download has
    /// stopped. An `accountId == nil` failure (the account LIST itself could not be read) cannot be
    /// attributed to any one row, so it is silently absent here; `SyncFailureStatus.message(for:)` is
    /// what states that case on the transient line, where it belongs.
    /// The accounts the pane lists: all but a row that is not an account yet, the fresh store's
    /// placeholder (review 4-accounts-signin #3), which showed as an account titled "primary".
    private func listed(_ known: [Account]) async -> [Account] {
        let placeholders = (try? await store.placeholderAccountIDs()) ?? []
        return known.filter { !placeholders.contains($0.id) }
    }

    private func apply(_ known: [Account]) {
        let states = currentStates()
        rows = known.map { Row(account: $0, state: states($0.id)) }
    }

    /// One snapshot of failures and progress, as a lookup from account id to row state.
    private func currentStates() -> (String) -> Row.State {
        let failures = Dictionary(currentFailures().compactMap { failure in
            failure.accountId.map { ($0, failure) }
        }, uniquingKeysWith: { _, latest in latest })
        let progress = currentBackfill()
        let synced = currentSynced()
        return { id in Row.State.of(synced: synced.contains(id), failure: failures[id], progress: progress[id]) }
    }

    /// Re-reads failures and progress for the accounts already listed, with no store read. The pane
    /// calls it once a second while it is on screen (progressive sync, 2026-09-25): Settings is its
    /// own `Scene` and cannot observe the coordinator, so a sync that failed while the pane was open
    /// used to stay invisible until the pane was reloaded.
    ///
    /// It keeps the rows it has, IN THEIR CURRENT ORDER, and recomputes only each one's state. It
    /// used to rebuild them from a cached copy of the account list, which `move` never updated, so a
    /// drag snapped back within a second (final review FR-I4). The rows are now the only local copy
    /// of the list, so there is no second one for a drag to leave behind.
    public func refreshStates() {
        let states = currentStates()
        rows = rows.map { $0.with(state: states($0.id)) }
    }

    /// What the pane runs once a second: `refreshStates` plus each row's title and address from the
    /// store (GRE-384 final review M2, pre-flight NOTE 10), so a nickname set from the MAILBOX's
    /// Account Added sheet reaches this list without reopening the pane.
    ///
    /// ORDER-PRESERVING, by the FR-I4 rule above: the rows keep their current order, read AFTER the
    /// store read returns so a drag landing meanwhile is not undone. Only the titles and addresses come
    /// from the store. An account the store no longer holds is dropped; one it holds that is not
    /// listed yet goes at the end. A failed read changes nothing but the states.
    public func refreshRows() async {
        guard let all = try? await store.accounts() else { refreshStates(); return }
        let known = await listed(all)
        let byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let states = currentStates()
        let kept = rows.compactMap { row -> Row? in
            guard let account = byID[row.id] else { return nil }
            return Row(account: account, state: states(row.id))
        }
        let listed = Set(kept.map(\.id))
        let added = known.filter { !listed.contains($0.id) }
            .map { Row(account: $0, state: states($0.id)) }
        rows = kept + added
    }

    /// One store read feeds both `rows` and the notification, so the two can never disagree about
    /// what the store actually holds right now. Returns what it read, so a caller can act on the
    /// SAME list rather than a second, possibly-different read.
    @discardableResult
    private func reloadAndNotify() async -> [Account] {
        let known = (try? await store.accounts()) ?? []
        apply(await listed(known))
        await loadOwnClients()
        onAccountsChanged?(known)
        return known
    }
}
