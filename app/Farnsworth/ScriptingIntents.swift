// GRE-655: the Shortcuts actions. Each `perform()` only reads its parameters, asks `ShortcutsActions`
// (FarnsworthScripting, tested headless) for the `ScriptRequest`, and hands it to
// `ScriptingBridge.shared.run`: the same engine and the same permission switches as the command line and
// AppleScript. Nothing here reads the store, the coordinator, the outbox or the switches, and nothing here
// logs (the engine logs the command name, level and outcome only).
//
// Shortcuts runs these in the app's process. Only the three open actions bring Farnsworth forward; the rest
// run in the background, and the bridge reopens the mailbox window itself when a change needs it.
//
// Accounts are typed as addresses, not picked from a list: listing accounts is level 2 data, and an
// account picker would show it with the read switch off.

import AppIntents
import FarnsworthScripting

// MARK: Running a request

/// A `ScriptError` as Shortcuts shows it: the engine's message and nothing else (the engine has already
/// redacted what the read switch hides).
struct ScriptIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

enum ScriptIntents {
    static func run(_ request: ScriptRequest) async throws -> ScriptResult {
        switch await ScriptingBridge.shared.run(request) {
        case .success(let result): return result
        case .failure(let error): throw ScriptIntentError(message: error.message)
        }
    }

    static func message(_ entity: MessageEntity) throws -> MessageID {
        do { return try ShortcutsActions.messageID(entityID: entity.id) } catch {
            throw ScriptIntentError(message: error.message)
        }
    }

    static func request(_ make: () throws(ScriptError) -> ScriptRequest) throws -> ScriptRequest {
        do { return try make() } catch { throw ScriptIntentError(message: error.message) }
    }

    /// Runs a request that answers with no data (open, check, organize).
    static func perform(_ request: ScriptRequest) async throws {
        _ = try await run(request)
    }
}

// MARK: The message entity

/// One message, named "<account address>/<Gmail message id>". Resolving an id reads NOTHING: it gives back
/// a stub that carries only the id (empty details, titled "Message"), so opening a Shortcut in the editor
/// never runs a read, launches a window or shows mail. The action the entity is handed to makes the gated
/// request, so with a switch off it still fails with the permission message. The picker suggests nothing:
/// Shortcuts never lists mail the switch has not allowed.
struct MessageEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Message"
    static let defaultQuery = MessageEntityQuery()

    let id: String
    /// True for a stub resolved from a stored id: no details, and a title that names nothing.
    let isStub: Bool

    @Property(title: "Account")
    var account: String
    @Property(title: "Thread")
    var thread: String
    @Property(title: "Sender")
    var sender: String
    @Property(title: "Subject")
    var subject: String
    @Property(title: "Date")
    var date: Date?
    @Property(title: "Snippet")
    var snippet: String
    @Property(title: "Labels")
    var labels: [String]
    @Property(title: "Unread")
    var unread: Bool
    @Property(title: "Starred")
    var starred: Bool
    /// Filled by Get Message; empty for a message from Find Messages.
    @Property(title: "Body")
    var body: String

    init(_ info: MessageInfo, body: String = "") {
        id = ShortcutsActions.entityID(info)
        isStub = false
        account = info.account
        thread = info.thread
        sender = info.from ?? ""
        subject = info.subject ?? ""
        date = info.date.flatMap { try? Date($0, strategy: .iso8601) }
        snippet = info.snippet ?? ""
        labels = info.labels
        unread = info.unread
        starred = info.starred
        self.body = body
    }

    init(_ detail: MessageDetail) { self.init(detail.info, body: detail.body) }

    /// A stub for a stored id. Holds no mail data; the address and the Gmail id stay out of its title too.
    init(stubID: String) {
        id = stubID
        isStub = true
        account = ""
        thread = ""
        sender = ""
        subject = ""
        date = nil
        snippet = ""
        labels = []
        unread = false
        starred = false
        body = ""
    }

    var displayRepresentation: DisplayRepresentation {
        if isStub { return DisplayRepresentation(title: "Message") }
        return DisplayRepresentation(title: "\(subject.isEmpty ? "(no subject)" : subject)",
                                     subtitle: "\(sender)")
    }
}

struct MessageEntityQuery: EntityQuery {
    /// Stubs, no read. A malformed id is left out rather than failing the whole batch.
    func entities(for identifiers: [String]) async throws -> [MessageEntity] {
        ShortcutsActions.resolvableEntityIDs(identifiers).map { MessageEntity(stubID: $0) }
    }

    /// Nothing: suggesting would mean listing mail while Shortcuts' editor is open, which could launch the
    /// app and reopen its window just to fill a picker. Messages come from Find Messages instead.
    func suggestedEntities() async throws -> [MessageEntity] { [] }
}

// MARK: Level 1: open

struct OpenMailboxIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Mailbox"
    static let description = IntentDescription("Opens Farnsworth's Inbox, for one account or all of them.")
    static let openAppWhenRun = true

    @Parameter(title: "Account", description: "An account's address. Leave it empty for all accounts.")
    var account: String?

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ShortcutsActions.openMailbox(account: account))
        return .result()
    }
}

struct SearchInFarnsworthIntent: AppIntent {
    static let title: LocalizedStringResource = "Search in Farnsworth"
    static let description = IntentDescription("Searches your mail in Farnsworth's window. Gmail search words work.")
    static let openAppWhenRun = true

    @Parameter(title: "Search for")
    var query: String

    static var parameterSummary: some ParameterSummary { Summary("Search Farnsworth for \(\.$query)") }

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ScriptIntents.request { () throws(ScriptError) in
            try ShortcutsActions.search(query)
        })
        return .result()
    }
}

struct NewMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "New Message"
    static let description = IntentDescription("Opens a New Message window, filled in. Nothing is sent until you send it.")
    static let openAppWhenRun = true

    @Parameter(title: "To")
    var to: [String]?
    @Parameter(title: "Subject")
    var subject: String?
    @Parameter(title: "Body", inputOptions: String.IntentInputOptions(multiline: true))
    var body: String?
    @Parameter(title: "Account", description: "The address to send from. Leave it empty for the usual one.")
    var account: String?

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ShortcutsActions.newMessage(to: to, subject: subject, body: body,
                                                                    account: account))
        return .result()
    }
}

struct CheckForMailIntent: AppIntent {
    static let title: LocalizedStringResource = "Check for Mail"
    static let description = IntentDescription("Asks Gmail for new mail now.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ShortcutsActions.checkForMail())
        return .result()
    }
}

// MARK: Level 2: read and organize (the "read and organize" switch)

struct FindMessagesIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Messages"
    static let description = IntentDescription(
        "Lists messages in the Inbox or a label. Needs \"Let other apps read and organize my mail\" in Farnsworth's settings.")
    static let openAppWhenRun = false

    @Parameter(title: "Mailbox", description: "Inbox or a label's name. Leave it empty for the Inbox.")
    var mailbox: String?
    @Parameter(title: "Unread only", default: false)
    var unreadOnly: Bool
    @Parameter(title: "Limit", default: 25, inclusiveRange: (1, 200))
    var limit: Int
    @Parameter(title: "Account", description: "An account's address. Leave it empty for all accounts.")
    var account: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Find messages in \(\.$mailbox)") {
            \.$unreadOnly
            \.$limit
            \.$account
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[MessageEntity]> {
        let request = ShortcutsActions.find(mailbox: mailbox, unreadOnly: unreadOnly, limit: limit, account: account)
        guard case .messages(let found) = try await ScriptIntents.run(request) else {
            throw ScriptIntentError(message: "Farnsworth could not find messages.")
        }
        return .result(value: found.map { MessageEntity($0) })
    }
}

struct GetMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Message"
    static let description = IntentDescription(
        "Reads a message, its body as plain text included. Needs \"Let other apps read and organize my mail\".")
    static let openAppWhenRun = false

    @Parameter(title: "Message")
    var message: MessageEntity

    static var parameterSummary: some ParameterSummary { Summary("Get \(\.$message)") }

    func perform() async throws -> some IntentResult & ReturnsValue<MessageEntity> {
        let id = try ScriptIntents.message(message)
        guard case .message(let detail) = try await ScriptIntents.run(.read(id)) else {
            throw ScriptIntentError(message: "Farnsworth could not read that message.")
        }
        return .result(value: MessageEntity(detail))
    }
}

struct ArchiveMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Archive"
    static let description = IntentDescription(
        "Archives a message. Needs \"Let other apps read and organize my mail\".")
    static let openAppWhenRun = false

    @Parameter(title: "Message")
    var message: MessageEntity

    static var parameterSummary: some ParameterSummary { Summary("Archive \(\.$message)") }

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(.archive(try ScriptIntents.message(message)))
        return .result()
    }
}

struct MarkMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Mark as Read or Unread"
    static let description = IntentDescription(
        "Marks a message read or unread. Needs \"Let other apps read and organize my mail\".")
    static let openAppWhenRun = false

    @Parameter(title: "Message")
    var message: MessageEntity
    @Parameter(title: "Read", default: true)
    var read: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$read, .equalTo, true) {
            Summary("Mark \(\.$message) as read") { \.$read }
        } otherwise: {
            Summary("Mark \(\.$message) as unread") { \.$read }
        }
    }

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ShortcutsActions.mark(try ScriptIntents.message(message), read: read))
        return .result()
    }
}

struct StarMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Star"
    static let description = IntentDescription(
        "Stars or unstars a message. Needs \"Let other apps read and organize my mail\".")
    static let openAppWhenRun = false

    @Parameter(title: "Message")
    var message: MessageEntity
    @Parameter(title: "Starred", default: true)
    var starred: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$starred, .equalTo, true) {
            Summary("Star \(\.$message)") { \.$starred }
        } otherwise: {
            Summary("Unstar \(\.$message)") { \.$starred }
        }
    }

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ShortcutsActions.star(try ScriptIntents.message(message), starred: starred))
        return .result()
    }
}

struct AddLabelIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Label"
    static let description = IntentDescription(
        "Adds one of your labels to a message. Needs \"Let other apps read and organize my mail\".")
    static let openAppWhenRun = false

    @Parameter(title: "Message")
    var message: MessageEntity
    @Parameter(title: "Label")
    var label: String

    static var parameterSummary: some ParameterSummary { Summary("Add \(\.$label) to \(\.$message)") }

    func perform() async throws -> some IntentResult {
        let id = try ScriptIntents.message(message)
        try await ScriptIntents.perform(ScriptIntents.request { () throws(ScriptError) in
            try ShortcutsActions.label(id, name: label, adding: true)
        })
        return .result()
    }
}

struct RemoveLabelIntent: AppIntent {
    static let title: LocalizedStringResource = "Remove Label"
    static let description = IntentDescription(
        "Removes one of your labels from a message. Needs \"Let other apps read and organize my mail\".")
    static let openAppWhenRun = false

    @Parameter(title: "Message")
    var message: MessageEntity
    @Parameter(title: "Label")
    var label: String

    static var parameterSummary: some ParameterSummary { Summary("Remove \(\.$label) from \(\.$message)") }

    func perform() async throws -> some IntentResult {
        let id = try ScriptIntents.message(message)
        try await ScriptIntents.perform(ScriptIntents.request { () throws(ScriptError) in
            try ShortcutsActions.label(id, name: label, adding: false)
        })
        return .result()
    }
}

// MARK: Level 3: send (the "send mail" switch)

/// No confirmation of its own: the send switch is the consent, and the send waits out the Undo Send delay
/// with the Undo offer, as a send from the window does.
struct SendMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Send Message"
    static let description = IntentDescription(
        "Sends a message, with your Undo Send delay. Needs \"Let other apps send mail without asking\" in Farnsworth's settings.")
    static let openAppWhenRun = false

    @Parameter(title: "To")
    var to: [String]
    @Parameter(title: "Cc")
    var cc: [String]?
    @Parameter(title: "Subject")
    var subject: String
    @Parameter(title: "Body", inputOptions: String.IntentInputOptions(multiline: true))
    var body: String
    @Parameter(title: "Account", description: "The address to send from. Needed when you have more than one account.")
    var account: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Send message to \(\.$to)") {
            \.$cc
            \.$subject
            \.$body
            \.$account
        }
    }

    func perform() async throws -> some IntentResult {
        try await ScriptIntents.perform(ShortcutsActions.send(to: to, cc: cc, subject: subject, body: body,
                                                              account: account))
        return .result()
    }
}
