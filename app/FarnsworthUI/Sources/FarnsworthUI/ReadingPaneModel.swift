import Foundation
import MailStore

public enum RenderBody: Equatable, Sendable {
    case plain(visible: String, quoted: String?)
    /// The whole message, quoted history included: the email view finds the quote in its DOM and folds
    /// it in place (GRE-275), so there is no second "trimmed" document.
    case html(String)
    /// Not stored yet and being fetched from Gmail right now (founder, 2026-09-29). The pane shows the
    /// conversation at once and says this body is on its way, instead of leaving the previous email up
    /// until every body has arrived, which read as the app stalling.
    case loading
    /// The fetch ran and the body is still not stored. Said plainly, rather than drawn as an empty
    /// message that looks like mail with nothing in it.
    case unavailable
}

/// A received attachment surfaced in the reading pane (GRE-291). Metadata only: `id` is the Gmail
/// `attachmentId`; the bytes are fetched on demand (via the `AttachmentFetching` seam) when the user
/// downloads it, never held here.
public struct ReadingAttachment: Identifiable, Equatable, Sendable {
    public let id: String
    public let messageID: String
    public let filename: String
    public let mimeType: String
    public let size: Int?

    /// The sender's file name as Farnsworth shows and saves it (GRE-588): the sender chooses it, so
    /// control, format and bidi characters are removed (a right-to-left override made
    /// `invoice\u{202E}fdp.exe` read as `invoiceexe.pdf`), along with path separators. Typographic
    /// quotes stay: they are ordinary in names. Nothing left reads "attachment".
    static func shownName(_ raw: String?) -> String {
        let kept = (raw ?? "").unicodeScalars.filter { !UnsubscribeOffer.isHidden($0) && $0 != "/" && $0 != ":" }
        let name = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name == "." || name == ".." ? "attachment" : name
    }
}

/// A label shown as a removable chip beside the subject (GRE-447 spec §8.5).
public struct LabelChip: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// The label's own Gmail colour, when it has one (GRE-407, founder 2026-09-23). Nil for Inbox,
    /// which is a mailbox and carries no colour, and for a user label the account never coloured.
    ///
    /// The raw hex rather than a resolved colour, for the same reason `RowChip` holds one: what it
    /// resolves to depends on the theme, and the theme is not known here.
    public let colorHex: String?

    public init(id: String, name: String, colorHex: String? = nil) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
    }
}

public struct ReadingMessage: Identifiable, Equatable, Sendable {
    public let id: String
    /// Which account this message belongs to (GRE-205 bare-id scoping, Task 6). Set from the load's own
    /// `target.accountId`/`accountId` parameter, never re-derived from the row: every message the pane
    /// shows at once comes from the same scoped read, so they all carry the same value. This is what lets
    /// an attachment download or a body re-fetch pass the RIGHT account without asking the coordinator.
    public let accountId: String
    public let sender: String
    /// The sender's lowercased address. Seeds the avatar colour (spec §9.1).
    public let senderAddress: String
    /// The same address with its case intact, for showing and copying (GRE-480). `senderAddress` above
    /// is normalised for the avatar colour and the trusted-sender comparison and must not be displayed.
    public let senderAddressDisplay: String
    /// The full timestamp, "Sep 7, 2026 at 12:03 PM" (spec §9.7), shown collapsed and open.
    public let date: String
    /// The same instant as `5/2/26` (GRE-450). Both forms are carried because the row picks between
    /// them by the width it is given, and only the view knows that. Formatting per render would put a
    /// `DateFormatter` in the layout pass of every message in a conversation.
    public let dateCompact: String
    public let snippet: String
    /// `var`, and refreshed by `reloadThreadState` alongside `isStarred`, because it goes stale
    /// IMMEDIATELY: `loadOpened` renders the pane and THEN marks the conversation read, so every
    /// unread message is drawn with `isUnread == true` and is read a moment later. As a `let` this
    /// left the collapsed row's unread dot showing on a message that had just been read, and it made
    /// GRE-476's read toggle caption itself backwards (whole-branch review, finding 1).
    public var isUnread: Bool
    /// Per-MESSAGE star. `var` because starring updates this one message in place: reloading the pane
    /// would re-seed `expanded` and reset every web view's scroll.
    public var isStarred: Bool
    /// Carries Gmail's `SENT` label (spec §8.1). Decided by the label, never by comparing addresses, so
    /// mail sent from a send-as alias still counts.
    public let isSent: Bool
    /// Carries Gmail's `DRAFT` label (GRE-468). Decided by the label, never by emptiness or by
    /// comparing addresses, for the same reason `isSent` is: an unsent reply is otherwise
    /// indistinguishable from one you sent, which is the defect this fixes.
    public let isDraft: Bool
    /// Whether this message is in the Trash (GRE-481), so a draft's own control can offer Put Back
    /// rather than offering to trash something already there.
    public let isInTrash: Bool
    public let to: [Person]
    public let cc: [Person]
    public let bcc: [Person]
    /// `var`, with `attachments` and `hasRemoteImages`: a body that arrives after the pane opened is
    /// filled in place (`fillBodies`), which keeps `expanded` and the scroll.
    public var body: RenderBody
    public var attachments: [ReadingAttachment]
    /// Carries Gmail's `SPAM` label (GRE-188 §7.1): the Always setting and sender trust do not apply to it,
    /// and its bar offers no Always button.
    public let isInSpam: Bool
    /// The HTML body references remote images (`RemoteImageScan`). Decides only whether the bar shows.
    public var hasRemoteImages: Bool
    /// `var` because Load images and Always upgrade it in place, which keeps `expanded` and the scroll.
    public var imagePolicy: ImagePolicy
    /// Whether Gmail confirmed the From address's domain (security review L2): a trusted sender's images
    /// load only when it did, and the bar says why when it did not. Nil: never checked (older mail).
    public var senderAuthenticated: Bool? = nil
    /// Gmail labelled it SENT or DRAFT and it is not a forward (GRE-542 and its 2026-11-02 follow-up):
    /// the user's own words, so its remote images load. Decided once where the message is built, and read
    /// by the trust re-pass, so the two cannot disagree. A var only so the memberwise init can default it.
    public var isOwnMail: Bool = false
    /// The email's calendar invitation, read from its stored `text/calendar` part (GRE-382); nil when it
    /// has none. `var` because a body that arrives after the pane opened is filled in place.
    public var invite: CalendarInvite?
    /// What sign-in detection needs besides the body (GRE-571); nil when the message has no date.
    public var loginContext: LoginCode.Context? = nil
    /// The body's words and links for sign-in detection, parsed once, off the main actor, when the body is
    /// built or filled in, and only while `LoginCode.mayOffer` holds at that moment (I2): nil for a message
    /// past the window or in an excluded label, for a body built `.loading` and for one filled
    /// `.unavailable`. Not cleared later: a refresh that redraws a bodiless arrival as `.loading` keeps the
    /// words of the empty body it read, and an expired message keeps its words (detection says no anyway).
    public var loginWords: LoginCode.BodyWords? = nil
    /// What the sender's List-Unsubscribe offers (GRE-574), or nil: no usable header, or the message is
    /// in Spam (founder, 2026-11-06: unsubscribing there confirms the address to the spammer), or it is
    /// the user's own (SENT or DRAFT). Decided once where the message is built, so the bar and the menu
    /// item cannot disagree.
    public var unsubscribe: UnsubscribeOffer?
    /// This message's own subject, shown in its header only when it differs from the conversation's
    /// title (`ReadingPaneModel.ownSubject`; founder, 2026-11-28, another Mac mail app's way).
    public var subject: String = ""
}

extension ReadingMessage {
    /// The sign-in code and link of this message, if offered at `now` (GRE-571). Nil without both the
    /// context and the parsed words.
    func loginOffer(now: Date) -> LoginCode.Offer? {
        guard let loginContext, let loginWords else { return nil }
        return LoginCode.detect(context: loginContext, text: loginWords.text, links: loginWords.links, now: now)
    }
}

@MainActor
@Observable
public final class ReadingPaneModel {
    private let store: MailStore
    public private(set) var subject: String = ""
    public private(set) var messages: [ReadingMessage] = []
    public private(set) var expanded: Set<String> = []
    /// Messages the user has unfolded from a count circle (spec §6). Reset per conversation.
    public private(set) var revealed: Set<String> = []
    public private(set) var labelChips: [LabelChip] = []
    /// What is loaded, so `reloadThreadState()` knows what to re-read without being told: a conversation,
    /// or one message on its own with threading off (GRE-448 §8.3).
    public private(set) var target: MailTarget?
    /// Which account the open target belongs to (GRE-205), for `MailboxCoordinator.setScope` to compare
    /// against the newly scoped accounts. Assigned at the same commit point as `target`, for the same
    /// reason: assigned early, a scope change during a body fetch would already show the wrong answer
    /// while the previous conversation is still on screen, so a narrowing that should leave it alone
    /// would instead read it as out of scope and clear it.
    public private(set) var accountID: String?
    /// Settings > General > Load remote images (GRE-188 §7.4), pushed in by `RootView`. Read when a
    /// message is built, so a change applies to the next message rendered, not to the pane already open.
    public var remoteImageSetting: RemoteImageSetting = RemoteImageSetting.defaultValue
    /// Messages whose remote images the user loaded with "Load images" in this app session (§7.1 rule 3).
    /// Never persisted, and deliberately not reset by `clear()`.
    private(set) var imagesLoadedThisSession: Set<String> = []
    /// Messages loaded with "Load images" whose bar now offers "Always load from" the sender (founder,
    /// 2026-11-28: the blocked bar offers only Load images, so it stays one line). Emptied for a sender
    /// once they are trusted, and per message when the offer is closed. In memory, like the set above.
    private var alwaysLoadOffers: Set<String> = []

    public init(store: MailStore) { self.store = store }

    /// Where a held operation pauses in tests (GRE-435). See `beforeCommit`.
    enum CommitPoint: Sendable { case load, threadState, trustedSenders }

    /// TEST SEAM, `nil` in production (GRE-435, spec §8.6). Awaited just before each generation check so
    /// a test can hold one load or refresh at its commit point while another runs. It exists because
    /// every await in `load` is a store read no test can pause, and a test that merely runs a load and a
    /// star write concurrently passes with the guards deleted.
    var beforeCommit: (@MainActor (CommitPoint) async -> Void)?

    private var loadGeneration = 0

    /// Bumped once per load that COMMITS, and never otherwise. The conversation view scrolls to the
    /// newest message when this changes (GRE-478).
    ///
    /// Not `messages.didSet`, and not `loadGeneration`, and both alternatives are wrong in ways that
    /// would be found only in use. Keying on the message array would re-scroll whenever a message is
    /// merely removed, so throwing a draft away (GRE-476) would yank the pane to the bottom, and so
    /// would a star refresh if it ever rebuilt the array. Keying on `loadGeneration` would scroll for a
    /// load that LOST to a newer one and never put its conversation on screen.
    public private(set) var committedLoads = 0

    /// Bumped once per `refreshMessages` that actually CHANGES the conversation (GRE-449).
    ///
    /// Exists so the "nothing arrived, so touch nothing" guarantee is observable. Asserting the ids and
    /// the expansion state cannot see it: replacing the array with an equal one leaves both identical
    /// while re-identifying every row for SwiftUI, which is the churn the guard exists to avoid. Same
    /// shape as `committedLoads` above, and measured the same way: a mutation that removes the guard
    /// fails the test that names it.
    public private(set) var messageRefreshCommits = 0
    private var stateGeneration = 0

    /// The newest message's row (index n-1 is never folded, so this always exists when there is
    /// anything to show). Where the pane opens is `openingAnchorID`, which depends on the order.
    var newestItemID: String? { chronologicalItems.last?.id }

    /// Settings > Viewing > Conversation order (founder, 2026-12-01). Pushed by `RootView`; seeded from
    /// the stored preference so a load before the first push already draws the right way up.
    public var conversationOrder: ConversationOrder = .stored

    /// The id `ConversationView` gives the top of the conversation (its subject header).
    static let conversationTopID = "conversation-top"

    /// Where the pane scrolls when a conversation opens: the newest message. Oldest first that is the
    /// last row; newest first it is the first row, so the anchor is the top of the conversation, which
    /// keeps the subject in view rather than scrolling it away.
    var openingAnchorID: String? {
        guard let newest = newestItemID else { return nil }
        return conversationOrder == .newestFirst ? Self.conversationTopID : newest
    }

    /// The rows the conversation view draws, in the chosen order. The fold rules run oldest first
    /// either way (the first message and the newest two never fold); newest first only turns the
    /// result upside down.
    var layoutItems: [ConversationItem] {
        conversationOrder == .newestFirst ? chronologicalItems.reversed() : chronologicalItems
    }

    private var chronologicalItems: [ConversationItem] {
        ConversationLayout.items(messageIDs: messages.map(\.id), expanded: expanded,
                                 unread: Set(messages.filter(\.isUnread).map(\.id)), revealed: revealed)
    }

    var allExpanded: Bool { !messages.isEmpty && messages.allSatisfy { expanded.contains($0.id) } }

    /// True while the pane shows one message on its own (GRE-448 §8.3). It has no fold to expand and
    /// nothing to collapse into, so the view withholds Expand All and collapse-on-tap.
    var isSingleMessage: Bool {
        if case .message = target { return true }
        return false
    }

    func message(_ id: String) -> ReadingMessage? { messages.first { $0.id == id } }

    /// `showingTrash` is whether the user is looking at the Trash mailbox. It decides which half of a
    /// partially trashed thread the conversation shows (see `shown`). The model is not told which
    /// mailbox is selected in general, and deliberately still is not: this is the one distinction that
    /// changes what a conversation contains.
    ///
    /// `accounts` has no default (GRE-205): it is the coordinator's scope, held here the same way
    /// `showingTrash` is, so `reloadThreadState()` and `refreshMessages()` (which run later, on their
    /// own triggers, with no target argument to carry it) agree with the load that committed rather
    /// than re-deriving the scope from the message itself. Resolving each message's own account by a
    /// bare-id lookup is ambiguous once two accounts can share a message id (GRE-205's known residual,
    /// closed for every store call by GRE-205 Task 8), and the chips should describe what the user is
    /// LOOKING AT, which is the coordinator's scope, not a fact about the message.
    /// `loadingBodies` are the messages whose bodies are being fetched right now: they show as
    /// `.loading` until `fillBodies` renders them.
    public func load(_ target: MailTarget, accounts: Set<String>, showingTrash: Bool = false,
                     loadingBodies: Set<String> = []) async {
        self.showingTrash = showingTrash
        loadGeneration += 1
        let generation = loadGeneration
        let contents = await self.contents(target, accounts: accounts, showingTrash: showingTrash,
                                           loading: loadingBodies)

        OpenProbe.shared.step("built", target)   // timing only, off unless asked for (`OpenProbe`)
        await beforeCommit?(.load)
        // §8.6 rule 1: only a newer load or `clear()` cancels this one. A star refresh deliberately does
        // not, because dropping the load would leave the pane on the previous conversation.
        guard generation == loadGeneration else { return }
        commit(contents, target: target, accounts: accounts, loadingBodies: loadingBodies)
        // §8.6 rule 2: stars and chips come from a read made AFTER the messages exist. A refresh that
        // landed mid-load mutated the old array; this supersedes it rather than losing it (GRE-435).
        await reloadThreadState()   // §8.6 rule 2
        OpenProbe.shared.step("state", target)
        // Sender trust, for the same reason: an "Always load" written while this load was held would
        // otherwise leave these messages blocked (GRE-188). Generation-guarded like every other await here:
        // this one suspends in a store read, and a newer load can commit meanwhile, leaving this one about
        // to apply a trusted set read before the user removed a sender from it.
        await applyTrustedSenders(loadGeneration: generation)
    }

    /// Puts a built conversation on screen: everything one load commits, together and with no await, so
    /// SwiftUI draws it in one pass. Shared by `load` and `showPrebuilt`, which must commit the same way.
    private func commit(_ contents: Contents, target: MailTarget, accounts: Set<String>,
                        loadingBodies: Set<String>) {
        // §8.6 rule 5: assigned here, after the guard, never at the top of `load`. A refresh reads
        // `target`; set early, a refresh during a held load would read B's stars and chips and apply
        // them to A's messages, which are still on screen.
        self.target = target
        // GRE-205: `scopedAccounts` and `accountID` move with `target`, for the identical reason. Both
        // used to be read as `self` properties from inside the contents builder while
        // those ran (i.e. BEFORE this guard), which is why moving only the assignment down here first
        // broke chip computation: this load's own contents were being built from `self.scopedAccounts`,
        // which a concurrently in-flight, not-yet-committed second load could have already overwritten.
        // `accounts` is threaded through `contents(_:accounts:...)` as an explicit parameter now
        // instead, exactly like `threadID`/`messageID` already are, so the two computations above never
        // touch the stored property at all; `self.scopedAccounts` exists solely for `reloadThreadState()`
        // and `refreshMessages()`, which run later, on their own triggers, and must agree with whichever
        // load actually committed.
        self.scopedAccounts = accounts
        self.accountID = contents.accountID
        committedLoads += 1
        subject = contents.subject
        messages = contents.messages
        builtFrom = contents.builtFrom
        loadingBodyIDs = loadingBodies.intersection(contents.messages.map(\.id))
        // GRE-188 §7.1 rule 3, with no await since the guard: a "Load images" click made while this load
        // was held reaches the messages it brings.
        applyImagesLoadedThisSession()
        expanded = Self.defaultExpanded(contents.messages)
        revealed = []
        labelChips = contents.chips
        OpenProbe.shared.step("commit", target)
    }

    // MARK: Built ahead (open probe, 2026-12-30)

    /// A conversation built before it was opened, and what it was built for.
    private struct Prebuilt {
        let contents: Contents
        let accounts: Set<String>
        let showingTrash: Bool
        let imageSetting: RemoteImageSetting
        let builtAt: Date
    }

    /// The rows next to the open one, built ahead so arrowing onto one shows it in the same turn as its
    /// selection. The List hands a selection over synchronously and the store reads asynchronously, so a
    /// conversation built at the click always landed a whole window layout after its row's highlight.
    /// Replaced by each `prebuild`, and each used once.
    @ObservationIgnored private var prebuilt: [MailTarget: Prebuilt] = [:]
    /// The `loadGeneration` that `showPrebuilt` committed, so the open that follows knows not to load
    /// the conversation again (`isShowingPrebuilt`).
    @ObservationIgnored private var prebuiltCommit: Int?

    /// How long a built conversation may wait to be shown. What changed in the store since is caught up
    /// by the open that follows (`settlePrebuilt`); this bounds what only time changes, such as whether a
    /// login code is still offered.
    static let prebuiltLifetime: TimeInterval = 120

    /// Builds each of `targets` for `accounts` and `showingTrash`, replacing whatever was built before.
    /// A conversation with a body not stored is left out: it would show as loading, and the open that
    /// fetches it goes the usual way.
    func prebuild(_ targets: [MailTarget], accounts: Set<String>, showingTrash: Bool,
                  now: Date = Date()) async {
        var next: [MailTarget: Prebuilt] = [:]
        let setting = remoteImageSetting
        for target in targets {
            guard !Task.isCancelled else { return }
            let contents = await self.contents(target, accounts: accounts, showingTrash: showingTrash)
            guard !contents.messages.isEmpty, contents.builtFrom.values.allSatisfy(\.bodyStored) else { continue }
            next[target] = Prebuilt(contents: contents, accounts: accounts, showingTrash: showingTrash,
                                    imageSetting: setting, builtAt: now)
        }
        guard !Task.isCancelled else { return }
        prebuilt = next
    }

    /// Shows `target` from what `prebuild` made, synchronously, if it was built for this scope and this
    /// image setting and is still fresh. Returns whether it did; if not, the caller's `load` shows it.
    @discardableResult
    func showPrebuilt(_ target: MailTarget, accounts: Set<String>, showingTrash: Bool,
                      now: Date = Date()) -> Bool {
        guard let built = prebuilt.removeValue(forKey: target), built.accounts == accounts,
              built.showingTrash == showingTrash, built.imageSetting == remoteImageSetting,
              now.timeIntervalSince(built.builtAt) <= Self.prebuiltLifetime else { return false }
        // A newer commit, exactly as a load's: any load still in flight now loses its generation check.
        loadGeneration += 1
        self.showingTrash = showingTrash
        // Remote images start blocked (security review, 2026-12-30). Whether they may load was decided
        // from the trusted list and the Spam label as they stood at the build, and either may have
        // changed since; `settlePrebuilt` decides afresh and only ever upgrades. A "Load images" click
        // this session is applied by `commit`, as for any load.
        var messages = built.contents.messages
        for i in messages.indices { messages[i].imagePolicy = .embeddedOnly }
        let contents = Contents(subject: built.contents.subject, messages: messages, chips: built.contents.chips,
                                accountID: built.contents.accountID, builtFrom: built.contents.builtFrom)
        commit(contents, target: target, accounts: accounts, loadingBodies: [])
        prebuiltCommit = loadGeneration
        return true
    }

    /// Whether the pane shows `target` from `showPrebuilt` and nothing has replaced it since.
    func isShowingPrebuilt(_ target: MailTarget) -> Bool {
        prebuiltCommit == loadGeneration && self.target == target
    }

    /// What a load does after its commit, for a conversation `showPrebuilt` put up, plus catching up with
    /// anything that arrived, left or changed in the store since it was built: in place, as a sync does,
    /// so nothing on screen reloads. Returns the arrived messages whose bodies are not stored.
    ///
    /// The refresh comes FIRST: it rebuilds any message whose labels changed since the build (moved to
    /// Spam, say) before the trusted list is applied, so remote images are allowed only on facts read now.
    func settlePrebuilt() async -> Set<String> {
        let generation = loadGeneration
        let arrived = await refreshMessages()
        guard generation == loadGeneration else { return [] }
        await reloadThreadState()
        if let target { OpenProbe.shared.step("state", target) }
        // The refresh above can lose to a sync's own (it returns having applied nothing), leaving a
        // message moved to Spam since the build still marked as not in Spam. So Spam is read here, and
        // a failed read allows nothing (security review 2, 2026-12-30).
        guard let target, let spam = await spamIDs(target), generation == loadGeneration else { return arrived }
        await applyTrustedSenders(loadGeneration: generation, alsoInSpam: spam)
        return arrived
    }

    /// Which of the target's messages are in Spam now, or nil when the store could not say.
    private func spamIDs(_ target: MailTarget) async -> Set<String>? {
        switch target {
        case .thread(let accountId, let threadID):
            return try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "SPAM")
        case .message(let accountId, let messageID):
            guard let labels = try? await store.labelIDs(forMessage: messageID, accountId: accountId) else { return nil }
            return labels.contains("SPAM") ? [messageID] : []
        }
    }

    /// Everything one load commits together.
    private struct Contents {
        let subject: String
        let messages: [ReadingMessage]
        let chips: [LabelChip]
        /// Which account the shown messages belong to (GRE-205). Nil only when there is nothing to show.
        let accountID: String?
        /// What each message was built from, for `refreshMessages` to tell what changed (`BuiltFrom`).
        let builtFrom: [String: BuiltFrom]
    }

    /// Set by `load`, read by `refreshMessages`. Held because `reloadThreadState` and any later refresh
    /// must agree with the load that committed; `load` itself passes its own argument down.
    private(set) var showingTrash = false
    /// Assigned by `load`, at its commit point (GRE-205), never read from inside `contents`: it takes
    /// the scope as an explicit `accounts` parameter instead, precisely so this stored value can be safe
    /// to read here, at leisure, from `reloadThreadState()` and `refreshMessages()`, which call
    /// `chips(for:accounts:)` on their own triggers, long after `load` returned, and must agree with
    /// whichever load actually committed rather than one still in flight.
    private(set) var scopedAccounts: Set<String> = []

    /// What a shown message was built from (perf P2, 2026-10-14): its stored row, the label-derived
    /// facts `ReadingMessage` holds as `let`, and whether its body was stored. `refreshMessages` keeps a
    /// shown message as it is when all of these still read the same, instead of re-reading its body and
    /// re-rendering it; star and unread are `var`s it sets from the fresh read either way.
    ///
    /// A message whose body was NOT stored is never kept: the rebuild is what shows a body that a sync
    /// stored later. A stored body never changes under the same id (Gmail messages are immutable, and a
    /// re-saved draft gets a new id), so the row and these flags are everything a rebuild could change.
    private struct BuiltFrom: Equatable {
        let row: Message
        let isSent: Bool, isDraft: Bool, isInTrash: Bool, isInSpam: Bool
        var bodyStored: Bool
    }

    /// One owner for `BuiltFrom` of the label-derived facts, so a refresh compares exactly what was built.
    private static func builtFrom(_ m: Message, _ f: Facts, bodyStored: Bool) -> BuiltFrom {
        BuiltFrom(row: m, isSent: f.sent.contains(m.id), isDraft: f.draft.contains(m.id),
                  isInTrash: f.trash.contains(m.id), isInSpam: f.spam.contains(m.id), bodyStored: bodyStored)
    }

    /// Bumped once per `fillBodies` that commits; `filledAt` records the tick at which each message was
    /// last filled. A refresh compares against the tick it started at, so a fill that landed during its
    /// reads wins over the older body it read (review of P2, 2026-10-14).
    private var fillTick = 0
    private var filledAt: [String: Int] = [:]

    /// Keyed by message id, for the messages on screen. Committed with them by `load` and
    /// `refreshMessages`; `fillBodies` marks a body stored once it lands.
    private var builtFrom: [String: BuiltFrom] = [:]
    /// Parsed invitations (GRE-382): the .ics is parsed once per message, not on every render.
    @ObservationIgnored private var inviteMemo = InviteMemo()

    /// The cheap half of building a conversation: the stored rows in the order the pane shows them, and
    /// each label-derived fact as a set of ids. No body, attachment, image or trusted-sender read.
    /// `refreshMessages` reads only this to decide whether anything arrived or left.
    private struct Facts {
        let shown: [Message]
        let unread: Set<String>, starred: Set<String>, sent: Set<String>, spam: Set<String>
        let draft: Set<String>, trash: Set<String>
    }

    /// `showingTrash` is passed rather than read from `self` for the same reason `accounts` is in
    /// `contents`: `load` must build from its own arguments, not from state a concurrent load set.
    private func facts(for target: MailTarget, showingTrash: Bool) async -> Facts {
        switch target {
        case .thread(let accountId, let threadID):
            let msgs = (try? await store.messages(inThread: threadID, accountId: accountId)) ?? []
            let unread = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "UNREAD")) ?? []
            let starred = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "STARRED")) ?? []
            let sent = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "SENT")) ?? []
            let spam = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "SPAM")) ?? []
            let draft = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "DRAFT")) ?? []
            let trash = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "TRASH")) ?? []
            return Facts(shown: Self.conversation(msgs, trashed: trash, showingTrash: showingTrash),
                         unread: unread, starred: starred, sent: sent, spam: spam, draft: draft, trash: trash)
        case .message(let accountId, let messageID):
            guard let m = try? await store.message(id: messageID, accountId: accountId) else {
                return Facts(shown: [], unread: [], starred: [], sent: [], spam: [], draft: [], trash: [])
            }
            let labels = (try? await store.labelIDs(forMessage: messageID, accountId: accountId)) ?? []
            func own(_ label: String) -> Set<String> { labels.contains(label) ? [messageID] : [] }
            return Facts(shown: [m], unread: own("UNREAD"), starred: own("STARRED"), sent: own("SENT"),
                         spam: own("SPAM"), draft: own("DRAFT"), trash: own("TRASH"))
        }
    }

    /// Subject, chips and owning account for what `facts` shows. A thread with nothing under this
    /// account, or a single message that is gone, has no owner; the single message has no chips either.
    private func header(for target: MailTarget, _ f: Facts, accounts: Set<String>) async
        -> (subject: String, chips: [LabelChip], accountID: String?) {
        // Nil only when the account has NOTHING under this target at all: `facts` reads with the
        // target's account already applied, and `shown` falls back rather than filtering to empty.
        let accountID: String? = f.shown.isEmpty ? nil : target.accountId
        let chips: [LabelChip]
        if case .message = target, f.shown.isEmpty {
            chips = []
        } else {
            // Read with the messages so the chips arrive in the same commit, not a render later (ruling
            // R10). `owner` is what actually narrows the label set to the account that owns the shown mail.
            chips = await self.chips(for: target, accounts: accounts, owner: accountID)
        }
        return (f.shown.first?.subject ?? "(no subject)", chips, accountID)
    }

    /// `target.accountId` is the TARGET's own account, threaded down from `load` the same way the thread
    /// or message id is (Task 6). Every store read below is scoped to it, so there is nothing left to
    /// infer: the old `sorted.first?.accountId ?? all.first?.accountId` fallback chain read a returned
    /// row's own account back out to guess which mailbox had been asked for, which is exactly backwards
    /// now that the caller already knows.
    ///
    /// For a single message (GRE-448 §8.3), its own subject, flags and chips, never its thread's.
    private func contents(_ target: MailTarget, accounts: Set<String>, showingTrash: Bool,
                          loading: Set<String> = []) async -> Contents {
        let f = await facts(for: target, showingTrash: showingTrash)
        let trusted = f.shown.isEmpty ? [] : Set((try? await store.trustedSenders()) ?? [])
        OpenProbe.shared.step("facts", target)
        var out: [ReadingMessage] = []
        var built: [String: BuiltFrom] = [:]
        for m in f.shown {
            let (message, stored) = await build(m, accountId: target.accountId, f, trusted: trusted,
                                                loading: loading.contains(m.id))
            out.append(message)
            built[m.id] = Self.builtFrom(m, f, bodyStored: stored)
        }
        OpenProbe.shared.step("messages", target)
        let head = await header(for: target, f, accounts: accounts)
        return Contents(subject: head.subject, messages: out, chips: head.chips, accountID: head.accountID,
                        builtFrom: built)
    }

    private func build(_ m: Message, accountId: String, _ f: Facts, trusted: Set<String>,
                       loading: Bool) async -> (ReadingMessage, stored: Bool) {
        await makeMessageAndStored(m, accountId: accountId, unread: f.unread, starred: f.starred,
                                   sent: f.sent, spam: f.spam, draft: f.draft, trusted: trusted,
                                   trash: f.trash, loading: loading)
    }

    /// One `ReadingMessage` from a stored message. Separate from `load` so non-threaded mode (GRE-448)
    /// can build a single message without a thread around it.
    ///
    /// `accountId` is the target's own account, passed straight through: every
    /// body/image/attachment read below is scoped to it, and it is stamped onto the `ReadingMessage` this
    /// returns so a later attachment download or body re-fetch can carry the right account without
    /// asking the coordinator again (Task 6).
    ///
    /// `loading` says a fetch for this body is in flight, so a body not stored yet is `.loading` rather
    /// than an empty message.
    func makeMessage(_ m: Message, accountId: String, unread: Set<String>, starred: Set<String>,
                     sent: Set<String>, spam: Set<String>, draft: Set<String>, trusted: Set<String>,
                     trash: Set<String> = [], loading: Bool = false) async -> ReadingMessage {
        await makeMessageAndStored(m, accountId: accountId, unread: unread, starred: starred, sent: sent,
                                   spam: spam, draft: draft, trusted: trusted, trash: trash, loading: loading).0
    }

    /// `makeMessage`, also saying whether the body was stored (`BuiltFrom.bodyStored`).
    private func makeMessageAndStored(_ m: Message, accountId: String, unread: Set<String>,
                                      starred: Set<String>, sent: Set<String>, spam: Set<String>,
                                      draft: Set<String>, trusted: Set<String>, trash: Set<String>,
                                      loading: Bool) async -> (ReadingMessage, stored: Bool) {
        // Built first, so the body is parsed for sign-in words only while it could still offer some (I2).
        var loginContext: LoginCode.Context? = nil
        if let date = m.internalDate {
            var labels: Set<String> = []
            if spam.contains(m.id) { labels.insert("SPAM") }
            if trash.contains(m.id) { labels.insert("TRASH") }
            if sent.contains(m.id) { labels.insert("SENT") }
            if draft.contains(m.id) { labels.insert("DRAFT") }
            loginContext = LoginCode.Context(subject: m.subject ?? "", snippet: HTMLEntities.decode(m.snippet ?? ""),
                                             senderAddress: DisplayName.address(m.sender ?? ""),
                                             receivedAt: date, labels: labels)
        }
        let content = await renderedContent(m.id, accountId: accountId, loading: loading,
                                            parseLogin: loginContext.map { LoginCode.mayOffer($0, now: Date()) } ?? false)
        let render = content.body
        let hasRemoteImages = content.hasRemoteImages
        let attachments = content.attachments
        let header = m.sender ?? ""
        let senderAddress = DisplayName.address(header)
        let senderAddressDisplay = DisplayName.addressAsWritten(header)
        let isInSpam = spam.contains(m.id)
        // A forward carries someone else's whole email, so it is not the user's own for images (founder,
        // 2026-11-02); a reply's quote is accepted as before.
        let isOwnMail = (sent.contains(m.id) || draft.contains(m.id)) && !Self.looksForwarded(subject: m.subject ?? "")
        var message = ReadingMessage(id: m.id, accountId: accountId, sender: DisplayName.from(header),
                              senderAddress: senderAddress,
                              senderAddressDisplay: senderAddressDisplay,
                              date: m.internalDate.map { ConversationDate.format($0) } ?? "",
                              dateCompact: m.internalDate.map { ConversationDate.compact($0) } ?? "",
                              snippet: HTMLEntities.decode(m.snippet ?? ""), isUnread: unread.contains(m.id),
                              isStarred: starred.contains(m.id), isSent: sent.contains(m.id),
                              isDraft: draft.contains(m.id),
                              isInTrash: trash.contains(m.id),
                              to: DisplayName.people(inList: m.toRecipients ?? ""),
                              cc: DisplayName.people(inList: m.cc ?? ""),
                              bcc: DisplayName.people(inList: m.bcc ?? ""),
                              body: render, attachments: attachments,
                              isInSpam: isInSpam, hasRemoteImages: hasRemoteImages,
                              imagePolicy: Self.imagePolicy(messageID: m.id, senderAddress: senderAddress,
                                                            senderAuthenticated: m.senderAuthenticated,
                                                            isInSpam: isInSpam, isOwn: isOwnMail,
                                                            setting: remoteImageSetting,
                                                            trusted: trusted,
                                                            loadedThisSession: imagesLoadedThisSession),
                              senderAuthenticated: m.senderAuthenticated,
                              isOwnMail: isOwnMail, invite: content.invite,
                              unsubscribe: Self.unsubscribeOffer(m, isInSpam: isInSpam,
                                                                 isOwn: sent.contains(m.id) || draft.contains(m.id)))
        message.loginContext = loginContext
        message.loginWords = content.loginWords
        message.subject = m.subject ?? ""
        return (message, content.stored)
    }

    /// GRE-574: the offer, or nil in Spam and on the user's own mail. Parsed per build; the header is a
    /// few hundred bytes, and a message is rebuilt only when its row or label facts change.
    static func unsubscribeOffer(_ m: Message, isInSpam: Bool, isOwn: Bool) -> UnsubscribeOffer? {
        guard !isInSpam, !isOwn else { return nil }
        return UnsubscribeOffer.parse(listUnsubscribe: m.listUnsubscribeHeader, post: m.listUnsubscribePostHeader)
    }

    /// A message's body, remote-image flag and attachments, as stored now. Shared by `makeMessage` and
    /// `fillBodies`, so a body that arrives after the pane opened renders exactly as one that was there.
    ///
    /// No stored body is `.loading` while a fetch is in flight and an empty plain body otherwise, which
    /// is what it always was: a message the open flow never tried to fetch (one a sync brought into an
    /// open conversation, say) is not claimed to be unavailable.
    ///
    /// `parseLogin` says the message may still offer a sign-in code or link (`LoginCode.mayOffer`), so its
    /// words are worth reading (I2); they are read from the RAW HTML, off the main actor, in `renderedHTML`.
    private func renderedContent(_ messageID: String, accountId: String, loading: Bool, parseLogin: Bool) async
        -> (body: RenderBody, hasRemoteImages: Bool, attachments: [ReadingAttachment], stored: Bool,
            invite: CalendarInvite?, loginWords: LoginCode.BodyWords?) {
        let body = try? await store.body(messageID: messageID, accountId: accountId)
        let render: RenderBody
        var hasRemoteImages = false
        var loginWords: LoginCode.BodyWords? = nil
        if let raw = body?.html, !raw.isEmpty {
            // GRE-188 §6.1: the document carries the message's embedded images. The
            // open flow fetched the body, and so saved the bytes, before this. `rewrite` early-exits on a
            // body with no `cid:`, so most messages skip the query entirely.
            let images: [String: InlineImage] = raw.range(of: "cid:", options: .caseInsensitive) == nil
                ? [:] : ((try? await store.inlineImages(forMessage: messageID, accountId: accountId)) ?? [:])
            let rendered = await Self.renderedHTML(raw, images: images,
                                                   mark: InlineImageHTML.mark(accountId: accountId, messageId: messageID),
                                                   loginWords: parseLogin)
            hasRemoteImages = rendered.hasRemoteImages
            loginWords = rendered.loginWords
            render = .html(rendered.html)
        } else if body == nil, loading {
            render = .loading
        } else {
            let (visible, quoted) = QuotedText.splitPlain(body?.plain ?? "")
            render = .plain(visible: visible, quoted: quoted)
            // Plain text needs no parsing: the words are the visible text itself.
            if parseLogin { loginWords = LoginCode.BodyWords(render) }
        }
        let attachments = ((try? await store.attachments(forMessage: messageID, accountId: accountId)) ?? [])
            .filter { !$0.id.hasPrefix("inline-") }   // inline body images (GRE-188), not downloadable chips
            .map {
                ReadingAttachment(id: $0.id, messageID: $0.messageId,
                                  filename: ReadingAttachment.shownName($0.filename),
                                  mimeType: $0.mimeType ?? "application/octet-stream", size: $0.size)
            }
        let invite = inviteMemo.invite(accountId: accountId, messageId: messageID, text: body?.calendar)
        return (render, hasRemoteImages, attachments, body != nil, invite, loginWords)
    }

    /// Bodies that were being fetched when the pane opened have been fetched, or have failed: render
    /// them IN PLACE (founder, 2026-09-29). In place, like a star or Load images, because reloading the
    /// pane would re-seed `expanded` and reset every web view's scroll while the user reads.
    ///
    /// Only for the conversation that is still open, and only if no newer load has committed since:
    /// bodies for mail the user has moved on from have nothing to fill. One still not stored after its
    /// fetch is `.unavailable`, said plainly, rather than an empty message.
    public func fillBodies(_ ids: Set<String>, for target: MailTarget) async {
        guard self.target == target, !ids.isEmpty else { return }
        let generation = loadGeneration
        var filled: [String: (RenderBody, Bool, [ReadingAttachment], stored: Bool, CalendarInvite?,
                              LoginCode.BodyWords?)] = [:]
        // GRE-574 review M4: the download that stored a body also captured an older message's
        // List-Unsubscribe, so the bar appears with the body rather than on the next sync's refresh.
        var offers: [String: UnsubscribeOffer?] = [:]
        for message in messages where ids.contains(message.id) {
            let parseLogin = message.loginContext.map { LoginCode.mayOffer($0, now: Date()) } ?? false
            let content = await renderedContent(message.id, accountId: message.accountId, loading: false,
                                                parseLogin: parseLogin)
            let wasWaiting = message.body == .loading
            let usable = content.stored || !wasWaiting
            filled[message.id] = (usable ? content.body : .unavailable,
                                  content.hasRemoteImages, content.attachments, content.stored, content.invite,
                                  usable ? content.loginWords : nil)
            if let row = try? await store.message(id: message.id, accountId: message.accountId) {
                offers[message.id] = Self.unsubscribeOffer(row, isInSpam: message.isInSpam,
                                                           isOwn: message.isSent || message.isDraft)
            }
        }
        guard generation == loadGeneration, self.target == target else { return }
        loadingBodyIDs.subtract(ids)
        fillTick += 1
        for index in messages.indices {
            let id = messages[index].id
            guard let (body, remote, attachments, stored, invite, words) = filled[id] else { continue }
            messages[index].body = body
            messages[index].hasRemoteImages = remote
            messages[index].attachments = attachments
            messages[index].invite = invite
            messages[index].loginWords = words
            if let offer = offers[id] { messages[index].unsubscribe = offer }
            // So `refreshMessages` keeps this rendered body rather than reading it again, and a refresh
            // in flight knows this fill is newer than its own body read.
            builtFrom[id]?.bodyStored = stored
            filledAt[id] = fillTick
        }
    }

    /// Bodies being fetched for the open conversation, by message id: what `fillBodies` has yet to fill.
    /// Committed with the load and read by `refreshMessages`, so a sync that rebuilds the conversation
    /// meanwhile keeps them `.loading` rather than drawing them empty.
    public private(set) var loadingBodyIDs: Set<String> = []

    /// Builds both rendered forms of one HTML body: the whole message and the part before its quoted
    /// history, each with its `cid:` references rewritten from the saved bytes (§6.1).
    ///
    /// `nonisolated`, so the file reads, the base64 encoding of up to 10 MB an image, and the quote split
    /// all stay off the main actor. A missing or unreadable file leaves that image blank, as an unknown id
    /// does.
    ///
    /// The split runs on the RAW body and each half is inlined separately, rather than inlining once and
    /// splitting the inflated string. For a body whose images are images the two orders agree: the cut
    /// lands on the `<` that opens a tag and the rewrite only replaces `src=` plus a `cid:` value, so no
    /// match can straddle it. They do not cost the same. `makeMessage` is `@MainActor`, and a split over a
    /// body carrying a 4 MB inlined image measured 2,390 ms on this machine (1 MB: 609 ms), which is a
    /// main-actor freeze on ordinary mail. Over the raw body it is 0.04 ms, and both rewrites together
    /// take 4 ms out here.
    ///
    /// Splitting the raw body is also the safer of the two orders: `divRplyFwdMsg` is the one quote marker
    /// with no quote characters in it, so an image's own base64 can spell it, and inlining first let those
    /// bytes invent a quote boundary in a message that has none (`testAnImagesOwnBytesCannotInventAQuoteBoundary`).
    ///
    /// It diverges the other way too, and that one is accepted rather than fixed: a `cid:` VALUE that spells
    /// a marker, such as `<img src="cid:gmail_quote">`, is still in the raw body when the split reads it, so
    /// the cut now lands on that `<img>` where inlining first would have removed the marker and found no
    /// quote at all. It needs a sender to name a Content-ID `gmail_quote` or `divRplyFwdMsg` on purpose, it
    /// is visible in the message source, and `full` recovers everything behind the toggle, so the cost is a
    /// "..." that should not be there. `testACIDValueSpellingAQuoteMarkerCutsTheBodyThere` pins it.
    ///
    /// The remote-image scan runs here too, on `raw`, for two reasons. It reads the WHOLE message, not the
    /// trimmed form on screen, so the bar can appear for remote images that sit in collapsed quoted
    /// history. That is the chosen error direction (spec §6.3): opening the quote re-renders in the same
    /// web view under the same policy, so a trimmed scan would leave those images with no bar and no way
    /// to ever load them. A bar whose Load images changes nothing visible is the cheaper mistake. And it
    /// reads `raw` rather than the inlined form, which is the same whole message: the rewrite only
    /// replaces `src=` plus a `cid:` value and base64 holds no `:`, so no pattern's match can be created
    /// or destroyed, while an inlined `data:` URI of several megabytes contains the letters `http` by
    /// chance, which defeats `RemoteImageScan`'s cheap pre-check and puts four regex passes over those
    /// megabytes through here. Being in this helper keeps a future pathological pattern off the main actor
    /// as well.
    ///
    /// `loginWords` (GRE-571, I2): also read the body's sign-in words, from `raw` and here, off the main
    /// actor. From `raw` because the inlined form can carry megabytes of base64 (0.14 s on a 6.7 MB body
    /// at -O, on the main actor, before this moved), and the words and anchors are the same in both.
    nonisolated static func renderedHTML(
        _ raw: String, images: [String: InlineImage], mark: String, loginWords: Bool = false
    ) async -> (html: String, hasRemoteImages: Bool, loginWords: LoginCode.BodyWords?) {
        var bytes: [String: InlineImageBytes] = [:]
        for (contentID, image) in images
        where InlineImageHTML.inlinableTypes.contains(image.mimeType.lowercased()) {
            if let data = try? Data(contentsOf: image.fileURL) {
                bytes[contentID] = InlineImageBytes(mimeType: image.mimeType, data: data)
            }
        }
        return (html: InlineImageHTML.rewrite(html: raw, images: bytes, mark: mark),
                hasRemoteImages: RemoteImageScan.references(html: raw),
                loginWords: loginWords ? LoginCode.BodyWords(.html(raw)) : nil)
    }

    /// The subject a message's header shows, or nil when it says nothing the conversation's title does not
    /// (founder, 2026-11-28). Reply and forward prefixes, case and runs of spaces are not a difference, so
    /// an ordinary "Re:" in a thread shows nothing and a renamed reply shows its subject as written.
    nonisolated static func ownSubject(_ subject: String, title: String) -> String? {
        let own = subjectKey(subject)
        guard !own.isEmpty, own != subjectKey(title) else { return nil }
        return subject.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lowercased, spaces collapsed, leading "Re:", "Fwd:" and "Fw:" removed however many there are.
    nonisolated private static func subjectKey(_ subject: String) -> String {
        var s = subject.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let prefix = ["re:", "fwd:", "fw:"].first(where: { s.hasPrefix($0) }) {
            s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    /// A forward, by its subject: "Fwd:" or "Fw:", the forms `Composer.forwardSubject` and Gmail write. A
    /// forward whose subject was retyped is missed (its images then load); a fresh message titled "FW:" is
    /// blocked unnecessarily, which is the safe side.
    static func looksForwarded(subject: String) -> Bool {
        let s = subject.trimmingCharacters(in: .whitespaces).lowercased()
        return s.hasPrefix("fwd:") || s.hasPrefix("fw:")
    }

    /// Which policy a message gets (§7.1): remote images load after "Load images" on this message in this
    /// session, or, outside Spam, when the setting is Always, the message is the user's own, or the exact
    /// sender address is trusted. `trusted` holds lowercased addresses, as the store keeps them.
    ///
    /// Trust also needs `senderAuthenticated` not to be `false` (security review L2): the address is the
    /// From header, which any sender can write, so a trusted address counts only when Gmail confirmed the
    /// message comes from that domain. Nil (never checked: mail synced before this was kept) keeps the old
    /// answer, so a trusted sender's existing mail does not go blank after an update.
    ///
    /// `isOwn` (GRE-542): Gmail labelled it SENT or DRAFT, so the user wrote it. Keyed on the LABEL, never
    /// on the From address, which any sender can forge: trusting "from me" would fire a forged message's
    /// tracking pixels on open. Accepted knowingly: a sent reply quotes the original's images too.
    static func imagePolicy(messageID: String, senderAddress: String, senderAuthenticated: Bool?,
                            isInSpam: Bool, isOwn: Bool,
                            setting: RemoteImageSetting, trusted: Set<String>,
                            loadedThisSession: Set<String>) -> ImagePolicy {
        if loadedThisSession.contains(messageID) { return .remoteAllowed }
        if isInSpam { return .embeddedOnly }
        if setting == .always || isOwn { return .remoteAllowed }
        let address = senderAddress.lowercased()
        return !address.isEmpty && senderAuthenticated != false && trusted.contains(address)
            ? .remoteAllowed : .embeddedOnly
    }

    /// "Load images" on one message (§7.2): that message only, for the rest of the app session.
    public func loadImages(messageID: String) {
        imagesLoadedThisSession.insert(messageID)
        // Spam ignores trust and an address-less message cannot be trusted, so neither is offered Always;
        // nor is a message Gmail could not verify (L2): trusting a sender from a forged message is the hole.
        if let m = messages.first(where: { $0.id == messageID }), !m.isInSpam, !m.senderAddress.isEmpty,
           m.senderAuthenticated != false {
            alwaysLoadOffers.insert(messageID)
        }
        applyImagesLoadedThisSession()
    }

    /// Whether this message's bar offers "Always load from" its sender: after Load images, until the
    /// sender is trusted or the offer is closed.
    public func offersAlwaysLoad(messageID: String) -> Bool {
        alwaysLoadOffers.contains(messageID)
            && messages.contains { $0.id == messageID && $0.imagePolicy == .remoteAllowed }
    }

    public func closeAlwaysLoadOffer(messageID: String) {
        alwaysLoadOffers.remove(messageID)
    }

    /// "Always load from <address>" (§7.2): trusts the exact address, then loads remote images in every open
    /// message from it. Mail in Spam stays blocked.
    public func alwaysLoadImages(from address: String) async {
        do {
            try await store.trustSender(address: address)
        } catch {
            // The trust was not saved, so the next load will ask again and nothing on screen may claim
            // otherwise. The click still does the weaker half of what was asked: load these messages for
            // this session, so it is never a silent no-op.
            loadImagesThisSession(from: address)
            return
        }
        let trusted = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fromThem = Set(messages.filter { $0.senderAddress.lowercased() == trusted }.map(\.id))
        alwaysLoadOffers.subtract(fromThem)
        await applyTrustedSenders()
    }

    private func applyImagesLoadedThisSession() {
        for i in messages.indices where imagesLoadedThisSession.contains(messages[i].id) {
            messages[i].imagePolicy = .remoteAllowed
        }
    }

    /// Every open message from one address, loaded for this session only (§7.1 rule 3). Spam is excluded,
    /// matching the trusted path: the session set overrides Spam only for a message the user clicked itself.
    private func loadImagesThisSession(from address: String) {
        let wanted = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return }
        for m in messages where !m.isInSpam && m.senderAuthenticated != false && m.senderAddress.lowercased() == wanted {
            imagesLoadedThisSession.insert(m.id)
        }
        applyImagesLoadedThisSession()
    }

    /// Re-reads the trusted list and upgrades every open message the policy now allows, outside Spam. It
    /// never downgrades: removing a sender in Settings applies the next time a message renders, not to the
    /// pane already open (§7.4). Keyed by address rather than by index, so whichever messages the pane
    /// holds when the read returns, the result is right.
    ///
    /// It asks `imagePolicy` rather than restating "not Spam and the address is trusted": the two
    /// statements had already drifted, since only `imagePolicy` lowercases the address and rejects an empty
    /// one. That also means a message already allowed by the Always setting or by a click this session
    /// stays allowed here, which is the same answer either way.
    ///
    /// `loadGeneration` is passed by `load` only, and drops the apply if a newer load committed during the
    /// read above. A direct call (an "Always load" click) passes nil, because it has no load to be stale to.
    /// `alsoInSpam` counts as Spam on top of what each message says (`settlePrebuilt`).
    private func applyTrustedSenders(loadGeneration generation: Int? = nil, alsoInSpam: Set<String> = []) async {
        let trusted = Set((try? await store.trustedSenders()) ?? [])
        await beforeCommit?(.trustedSenders)
        if let generation, generation != loadGeneration { return }
        for i in messages.indices
        where Self.imagePolicy(messageID: messages[i].id, senderAddress: messages[i].senderAddress,
                               senderAuthenticated: messages[i].senderAuthenticated,
                               isInSpam: messages[i].isInSpam || alsoInSpam.contains(messages[i].id),
                               isOwn: messages[i].isOwnMail,
                               setting: remoteImageSetting,
                               trusted: trusted, loadedThisSession: imagesLoadedThisSession) == .remoteAllowed {
            messages[i].imagePolicy = .remoteAllowed
        }
    }

    /// Re-read stars and label chips in place (spec §8.5), without touching `expanded`, `revealed`,
    /// bodies or scroll. Every star route, chip removal and background sync converges here.
    ///
    /// Replaces `reloadStars()`, and keeps its reasoning: re-reading from the STORE rather than being
    /// handed a value is what makes it correct for both levels of star. The thread-level star never
    /// touched this model, and the pane kept showing hollow stars after one; the next click found the
    /// label present and silently removed it (GRE-427 review C1).
    ///
    /// For a single message (GRE-448) it reads that message's labels only, so a sibling's star or label
    /// never lights the message on screen.
    public func reloadThreadState() async {
        guard let target else { return }
        stateGeneration += 1
        let generation = stateGeneration
        // Scoped to the target's own account (Task 6), same reasoning as `chips(for:...)` below.
        let accountId = target.accountId
        let starred: Set<String>, unread: Set<String>
        switch target {
        case .thread(_, let threadID):
            starred = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "STARRED")) ?? []
            unread = (try? await store.messageIDs(inThread: threadID, accountId: accountId, withLabel: "UNREAD")) ?? []
        case .message(_, let messageID):
            let labels = (try? await store.labelIDs(forMessage: messageID, accountId: accountId)) ?? []
            starred = labels.contains("STARRED") ? [messageID] : []
            unread = labels.contains("UNREAD") ? [messageID] : []
        }
        let chips = await chips(for: target, accounts: scopedAccounts, owner: accountID)

        await beforeCommit?(.threadState)
        // §8.6 rule 3: two refreshes can finish out of order, and only the newest may apply. The target
        // check drops a refresh for a conversation or message that has since been replaced.
        guard generation == stateGeneration, target == self.target else { return }
        for i in messages.indices {
            messages[i].isStarred = starred.contains(messages[i].id)
            messages[i].isUnread = unread.contains(messages[i].id)
        }
        labelChips = chips
    }

    /// Bring messages that arrived or vanished since the load into the OPEN conversation (GRE-449).
    ///
    /// A reply landing while you read was invisible until you left the thread and came back: `syncNow`
    /// deliberately never reloaded the pane, because a full `load` re-seeds which messages are open and
    /// resets every web view's scroll (GRE-281), and `reloadThreadState` only refreshes stars and chips.
    ///
    /// This merges instead of reloading. Surviving messages keep their identity, so `expanded` and
    /// `revealed` are carried across untouched and nothing the reader has open closes under them.
    ///
    /// **A new message arrives COLLAPSED, even though it is unread.** `defaultExpanded` opens unread
    /// mail, and following that here would expand a message under someone mid-read and move everything
    /// below it. A new collapsed row at the end changes nothing above it. That is a judgement call, not
    /// a derived rule: flipping it is one line and the test names the behaviour so the change is
    /// deliberate.
    ///
    /// Guarded exactly like `reloadThreadState`, and for the same reason: this runs from `syncNow`, so
    /// it can be in flight while the user opens a different conversation. It must never apply one
    /// thread's messages to another (§8.6 rules 3 and 5).
    ///
    /// **Cheap when nothing changed** (perf P2, 2026-10-14). It runs on every sync tick and after every
    /// compose autosave, and it used to build the whole conversation (every body read, rendered, its
    /// inline images base64-encoded, its HTML scanned) before comparing ids and, almost always, throwing
    /// the result away. Now it reads the rows and label ids first (`facts`), and stops there when the
    /// shown ids are unchanged, which is all the old comparison ever looked at. When they did change, it
    /// builds only the messages that are new or whose row, label-derived facts or unstored body could
    /// read differently (`BuiltFrom`); every other shown message is kept as it is on screen, with star
    /// and unread set from the fresh read exactly as a rebuild would.
    ///
    /// **Returns the messages it ADDED whose body is not stored**, shown as loading (live, 2026-10-16).
    /// A delta stores only metadata, so a reply arriving here had a header and an empty body until the
    /// conversation was opened again; the caller fetches these and `fillBodies` renders them in place.
    @discardableResult
    public func refreshMessages() async -> Set<String> {
        guard let target else { return [] }
        stateGeneration += 1
        let generation = stateGeneration
        let loads = loadGeneration
        let fillsAtStart = fillTick
        // The COMMITTED scope, not a fresh one: this runs on its own trigger (a sync), long after the
        // load that opened `target` returned, so it must agree with whatever that load committed rather
        // than reading a scope change that has not been applied to this pane at all (GRE-205).
        let accounts = scopedAccounts
        let f = await facts(for: target, showingTrash: showingTrash)
        let after = f.shown.map(\.id)
        let snapshot = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // Build what changed: what arrived, and any shown message whose row or sent/draft/trash/spam
        // facts differ from what it was built from, the same ids or not. A draft's local copy is
        // written before the sync fills in its sender, and comparing ids alone left it nameless until
        // the conversation was reselected (GRE-543, 2026-11-02). The comparison reads nothing: `f`
        // already holds the rows. Bodies still being fetched stay `.loading` (`loadingBodyIDs`),
        // rather than drawing empty until `fillBodies` arrives.
        var built: [String: (message: ReadingMessage, from: BuiltFrom)] = [:]
        var head: (subject: String, chips: [LabelChip], accountID: String?)?
        var arrivedWithoutBody = Set<String>()
        // The trigger compares the row and its facts only, never `bodyStored`: a message whose body was
        // never stored would otherwise count as changed on every tick and churn the pane (P2). A body
        // stored since still shows on the next rebuild, as before.
        let rowChanged = f.shown.contains { m in
            guard let was = builtFrom[m.id] else { return false }   // new: the ids differ anyway
            return was != Self.builtFrom(m, f, bodyStored: was.bodyStored)
        }
        if after != messages.map(\.id) || rowChanged {
            let stale = f.shown.filter { m in
                guard snapshot[m.id] != nil, let was = builtFrom[m.id], was.bodyStored else { return true }
                return was != Self.builtFrom(m, f, bodyStored: true)
            }
            let trusted = stale.isEmpty ? [] : Set((try? await store.trustedSenders()) ?? [])
            let loading = loadingBodyIDs
            for m in stale {
                var (message, stored) = await build(m, accountId: target.accountId, f, trusted: trusted,
                                                    loading: loading.contains(m.id))
                if snapshot[m.id] == nil, !stored {
                    message.body = .loading
                    arrivedWithoutBody.insert(m.id)
                }
                built[m.id] = (message, Self.builtFrom(m, f, bodyStored: stored))
            }
            head = await header(for: target, f, accounts: accounts)
        }

        await beforeCommit?(.threadState)
        guard generation == stateGeneration, loads == loadGeneration, target == self.target else { return [] }
        // Nothing arrived, left or changed: leave the array alone rather than replacing it with an
        // equal one, which would churn every row's identity in SwiftUI for no reason.
        guard after != messages.map(\.id) || rowChanged else { return [] }
        let current = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [ReadingMessage] = []
        var nextBuiltFrom: [String: BuiltFrom] = [:]
        for m in f.shown {
            // On screen NOW, so a `fillBodies`, star or Load images that landed during the reads above
            // is kept, not overwritten by the snapshot.
            let shown = current[m.id] ?? snapshot[m.id]
            if let fresh = built[m.id] {
                var (message, from) = fresh
                if let shown, (filledAt[m.id] ?? 0) > fillsAtStart {
                    // `fillBodies` rendered this message while the reads above ran, so what is on screen
                    // is newer than this build's body read, whichever way the fetch went: a body that
                    // landed, `.unavailable` for one that saved nothing, or a re-render of a stored body.
                    (message.body, message.hasRemoteImages, message.attachments, message.invite, message.loginWords)
                        = (shown.body, shown.hasRemoteImages, shown.attachments, shown.invite, shown.loginWords)
                    from.bodyStored = builtFrom[m.id]?.bodyStored ?? from.bodyStored
                } else if !from.bodyStored, shown?.body == .unavailable {
                    // An earlier fetch ran and saved nothing, and this read found nothing either: still
                    // said plainly, not drawn as an empty message.
                    message.body = .unavailable
                }
                next.append(message)
                nextBuiltFrom[m.id] = from
            } else if var message = shown, let from = builtFrom[m.id] {
                message.isUnread = f.unread.contains(m.id)
                message.isStarred = f.starred.contains(m.id)
                next.append(message)
                nextBuiltFrom[m.id] = from
            }
            // Neither built nor on screen cannot happen: a message is only left unbuilt when it was in
            // `snapshot` with a `builtFrom`, and both are replaced only by a load, which the generation
            // check above has ruled out.
        }
        let surviving = Set(after)
        expanded.formIntersection(surviving)
        revealed.formIntersection(surviving)
        messages = next
        builtFrom = nextBuiltFrom
        messageRefreshCommits += 1
        if let head {
            subject = head.subject
            labelChips = head.chips
            accountID = head.accountID
        }
        // Only what is ON SCREEN as loading: a fill that landed during the reads already replaced it.
        let awaiting = arrivedWithoutBody.filter { id in next.first { $0.id == id }?.body == .loading }
        loadingBodyIDs.formUnion(awaiting)
        return awaiting
    }

    /// The conversation's union of labels, or one message's own (GRE-448).
    ///
    /// `accounts` takes the COORDINATOR's scope (GRE-205), and `owner` is the account of the messages
    /// this load actually committed (`Contents.accountID`). Since Task 6 that value comes straight from
    /// the TARGET's own `accountId` (nil only when the account had nothing to show), never read back off
    /// a loaded row and never a fresh bare-id lookup of the message's account, which is ambiguous once
    /// two accounts can share a bare message id (GRE-205's known residual, closed for every store call
    /// by GRE-205 Task 8).
    ///
    /// **Narrowed to the account that owns the shown mail (`owner`), within that scope.** A label id is
    /// only unique inside one account, so resolving the ids against every account in scope named BOTH
    /// accounts' `Label_3` on one conversation ("Travel" and "Receipts" on a trip). A message can only
    /// carry its own account's labels, so the owner's label set is the only one that can describe it;
    /// intersecting with the scope still keeps an out-of-scope account's labels out.
    private func chips(for target: MailTarget, accounts: Set<String>, owner: String?) async -> [LabelChip] {
        let accounts = owner.map { accounts.intersection([$0]) } ?? accounts
        let ids: Set<String>
        // Scoped to the TARGET's own account (Task 6): `target` already carries it, so this no longer
        // needs to trust an ambiguous bare-id lookup on a colliding thread/message id (GRE-205's known
        // residual, and one of the bare-id READ paths this slice closes).
        switch target {
        case .thread(let account, let threadID):
            ids = (try? await store.labelIDs(inThread: threadID, accountId: account)) ?? []
        case .message(let account, let messageID):
            ids = (try? await store.labelIDs(forMessage: messageID, accountId: account)) ?? []
        }
        let labels = (try? await store.allLabels(accounts: accounts)) ?? []
        return Self.chips(labelIDs: ids, labels: labels)
    }

    /// Inbox first, then user labels by name, case-insensitively; nothing else (spec §8.5). Pure, so the
    /// order and the exclusions are tested without a store.
    static func chips(labelIDs: Set<String>, labels: [Label]) -> [LabelChip] {
        var out: [LabelChip] = labelIDs.contains("INBOX") ? [LabelChip(id: "INBOX", name: "Inbox")] : []
        out += labels
            .filter { $0.type == "user" && labelIDs.contains($0.id) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { LabelChip(id: $0.id, name: $0.name, colorHex: $0.bgColor) }
        return out
    }

    /// Expand or collapse the whole conversation (header button and View menu). Expanding also reveals
    /// every fold; collapsing restores the compact folded form (spec §6).
    ///
    /// Drafts are included, deliberately, and this does NOT contradict `defaultExpanded` below. That
    /// rule is that a draft never opens ITSELF; Expand All is the user asking for everything. Excluding
    /// drafts here would make a draft's full text unreachable in the conversation, because its own row
    /// tap routes to compose rather than expanding it, and the founder decision (design §5.1) is that a
    /// draft reads as a normal row whose text is visible in the thread.
    public func setAllExpanded(_ isExpanded: Bool) {
        let all = Set(messages.map(\.id))
        expanded = isExpanded ? all : []
        revealed = isExpanded ? all : []
    }

    /// Unfold the messages behind a count circle.
    public func reveal(_ ids: [String]) { revealed.formUnion(ids) }

    public func toggleExpanded(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    public func clear() {
        loadGeneration += 1    // §8.6 rule 4
        // Redundant today with the `target` check in `reloadThreadState()`; kept so rule 4 does not
        // depend on that check.
        stateGeneration += 1
        subject = ""
        messages = []
        expanded = []
        revealed = []
        labelChips = []
        loadingBodyIDs = []
        builtFrom = [:]
        filledAt = [:]
        target = nil   // so a later `reloadThreadState()` cannot re-read something that is gone
        accountID = nil
    }

    /// A thread's messages as the conversation shows them: oldest first, then `shown`'s trash rule.
    /// The one owner of that order, because two things read it (GRE-523): the pane, and a list row's
    /// Reply, which must answer the same message the pane's Reply would without opening the row.
    static func conversation(_ msgs: [Message], trashed: Set<String>, showingTrash: Bool) -> [Message] {
        shown(msgs.sorted { ($0.internalDate ?? .distantPast) < ($1.internalDate ?? .distantPast) },
              trashed: trashed, showingTrash: showingTrash)
    }

    /// The message a Reply, Forward or Gmail link acts on for `target`, WITHOUT loading it (GRE-523):
    /// the newest message the pane would show that is not a draft, which is `newestAnswerable` after a
    /// `load`. A query, so it touches none of the pane's state, and `showingTrash` is passed rather than
    /// read from `self`, because the pane may be showing a different conversation from a different
    /// mailbox.
    ///
    /// Not a draft (review 2026-09-28, U1): a thread whose newest message is your autosaved reply used to
    /// answer the DRAFT, quoting your own unfinished text. Gmail answers the newest real message.
    ///
    /// A `.message` target is itself: non-threaded mode shows exactly the message named (a draft row is
    /// never offered Reply: `MailListMenu.isOnlyDrafts`).
    func newestAnswerableMessage(of target: MailTarget, showingTrash: Bool) async -> MessageRef? {
        switch target {
        case .message(let account, let id):
            return MessageRef(accountId: account, id: id)
        case .thread(let account, let threadID):
            let msgs = (try? await store.messages(inThread: threadID, accountId: account)) ?? []
            let trash = (try? await store.messageIDs(inThread: threadID, accountId: account, withLabel: "TRASH")) ?? []
            let drafts = (try? await store.messageIDs(inThread: threadID, accountId: account, withLabel: "DRAFT")) ?? []
            return Self.conversation(msgs, trashed: trash, showingTrash: showingTrash)
                .last { !drafts.contains($0.id) }
                .map { MessageRef(accountId: account, id: $0.id) }
        }
    }

    /// The newest open-conversation message a Reply or Forward answers: the newest shown that is not a
    /// draft (review 2026-09-28, U1). The toolbar and the menu bar read it; so does the rule above,
    /// for a row that is not open.
    var newestAnswerable: ReadingMessage? { messages.last { !$0.isDraft } }

    /// Which of a thread's messages the conversation shows (GRE-476).
    ///
    /// Gmail keeps BOTH labels on a trashed draft (`["DRAFT", "TRASH"]`, probed against the live account
    /// 2026-09-18), and `messages(inThread:)` has no TRASH filter, so without this a draft the user threw
    /// away would keep rendering its Draft badge and the action would look dead. It is not draft-specific:
    /// message-level trash has existed since GRE-448 and a trashed ordinary message stayed in the thread
    /// too (founder decision, 2026-09-18: one filter fixes both).
    ///
    /// In the Trash mailbox the rule INVERTS: that mailbox lists a thread because one of its messages is
    /// trashed, so it must show that message and not its untrashed siblings. The first cut filtered
    /// regardless of mailbox with only an all-trashed fallback, which meant opening a partially trashed
    /// thread from Trash showed the one message that was NOT in the trash and hid the one that was
    /// (founder report and whole-branch review, 2026-09-18, both within hours of it shipping).
    ///
    /// Each direction keeps a fallback, so neither can empty the pane: a thread with nothing trashed
    /// opened from Trash still renders, as does a fully trashed thread opened from anywhere else.
    /// A `.message` target is not filtered at all, because it is one message the user named by id.
    static func shown(_ msgs: [Message], trashed: Set<String>, showingTrash: Bool) -> [Message] {
        let kept = showingTrash ? msgs.filter { trashed.contains($0.id) }
                                : msgs.filter { !trashed.contains($0.id) }
        return kept.isEmpty ? msgs : kept
    }

    /// Drop one message from the open conversation without reloading it (GRE-476).
    ///
    /// The optimistic half of throwing a draft away: in threaded mode `applyStoreChange` only refreshes
    /// stars and chips, and its `clearReadingIfSelected` cannot fire, because the selection is the THREAD
    /// while the target is one message. With threading off the selection is that same message, so the
    /// pane is cleared outright and this removal is redundant instead. A full `load` would work but re-seeds `expanded`, collapsing every message
    /// the user had open, so the row is removed in place instead. A permanently rejected trash leaves the
    /// pane missing the row until the conversation is reopened, which the store-backed load then repairs.
    /// So can a `load` that was already suspended in its store reads when the trash was written: it
    /// commits the pre-trash list afterwards. That needs a re-open of the SAME thread overlapping the
    /// confirmation, and the next load repairs it, so it is documented rather than guarded.
    public func removeMessage(_ id: String) {
        messages.removeAll { $0.id == id }
        expanded.remove(id)
        revealed.remove(id)
    }

    /// Single-message thread: expand it. Otherwise: expand the latest plus any unread.
    ///
    /// A draft never opens ITSELF: its row routes to compose, so a draft the pane expanded on its own
    /// would be a message body nobody can edit. This matters because a draft reply is usually the
    /// newest message, which is exactly what the `msgs.last` seed below would pick. An explicit
    /// Expand All still expands it (see `setAllExpanded`); only the automatic seed excludes it.
    ///
    /// GRE-477: when the newest message IS a draft, the seed opens nothing THAT THE DRAFT DISPLACED,
    /// but unread mail still opens. Filtering drafts out first
    /// and then falling through to the single-message branch was a defect GRE-468 introduced: a thread
    /// holding one real message and one draft reply is not a single-message thread, and it opened the
    /// ORIGINAL full height with the draft the user came for collapsed below the fold (founder report,
    /// 2026-09-18, reproduced from their own store). Two collapsed rows put the draft one click away.
    /// A draft that is not the newest changes nothing, and neither does a trashed one, which is not in
    /// the conversation at all.
    private static func defaultExpanded(_ msgs: [ReadingMessage]) -> Set<String> {
        let openable = msgs.filter { !$0.isDraft }
        // A trailing draft suppresses the "expand the newest" half of the seed, because the newest thing
        // in the conversation is work to resume and its row opens compose. It must NOT suppress the
        // unread half: a thread of read mail, an unread reply, and a draft autosaved after it would
        // otherwise open with the unread message collapsed and no indication of which row to click
        // (whole-branch review, 2026-09-18; the founder's report was a 2-message thread and the first
        // cut returned [] unconditionally).
        if msgs.last?.isDraft == true { return Set(openable.filter(\.isUnread).map(\.id)) }
        guard openable.count > 1 else { return Set(openable.map(\.id)) }
        var set = Set(openable.filter(\.isUnread).map(\.id))
        if let last = openable.last { set.insert(last.id) }
        return set
    }
}
