import AppIntents
import FarnsworthUI

/// The Focus filter (GRE-635): a Focus names the accounts it pauses, and Farnsworth leaves them out of
/// All Accounts and keeps them silent until the Focus ends.
///
/// What macOS does, probed live (`app/gre-635-focus-filter-findings.md`): while the app runs,
/// `perform()` runs in its own process when a Focus starts AND when it ends (then with the parameter
/// cleared). Nothing runs while the app is quit, so `FocusFilterBridge` reads `.current` at launch and
/// again whenever the app becomes active.
///
/// GRE-284 step 3 (ruling R8): this file is compiled into the app AND the notification extension, so
/// the extension can ask `.current` itself while the app is quit. Only `perform()` is app-only (it
/// reaches the running mailbox through `FocusFilterBridge`); the type name, title, description and
/// parameter are the ones a configured Focus already references, so they must not change.
struct PauseAccountsFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Pause Accounts"
    static let description: IntentDescription? = IntentDescription(
        "Leaves these accounts out of All Accounts and silences their notifications while the Focus is on.")

    @Parameter(title: "Pause")
    var accounts: [FocusAccountEntity]?

    var displayRepresentation: DisplayRepresentation {
        let titles = (accounts ?? []).map(\.title)
        return DisplayRepresentation(title: titles.isEmpty ? "Pause nothing" : "Pause \(titles.joined(separator: ", "))")
    }

    /// Nil or empty is the end of a Focus: nothing paused.
    var pausedIDs: Set<String> { Set((accounts ?? []).map(\.id)) }

    #if FARNSWORTH_NSE
    /// macOS runs a Focus filter in the app, never in the extension; nothing to do here.
    func perform() async throws -> some IntentResult { .result() }
    #else
    func perform() async throws -> some IntentResult {
        await FocusFilterBridge.shared.apply(paused: pausedIDs)
        return .result()
    }
    #endif
}

/// One account as the filter offers it. Read from `FocusAccountDirectory` only, never the database.
/// In the extension the title is empty: the directory lives in the app's defaults, which the
/// sandboxed extension cannot read, and only the ids matter there.
struct FocusAccountEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Account"
    static let defaultQuery = FocusAccountQuery()

    let id: String
    let title: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct FocusAccountQuery: EntityQuery {
    /// An id whose account was removed is dropped, so a Focus naming it pauses nothing for it.
    func entities(for identifiers: [String]) async throws -> [FocusAccountEntity] {
        #if FARNSWORTH_NSE
        // Every id is kept: an id whose account was removed matches no push key, so it pauses nothing.
        identifiers.map { FocusAccountEntity(id: $0, title: "") }
        #else
        FocusAccountDirectory.standard.entries(for: identifiers).map { FocusAccountEntity(id: $0.id, title: $0.title) }
        #endif
    }

    func suggestedEntities() async throws -> [FocusAccountEntity] {
        #if FARNSWORTH_NSE
        []
        #else
        FocusAccountDirectory.standard.load().map { FocusAccountEntity(id: $0.id, title: $0.title) }
        #endif
    }
}
