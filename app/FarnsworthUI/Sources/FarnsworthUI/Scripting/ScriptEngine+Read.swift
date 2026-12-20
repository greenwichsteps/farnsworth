import FarnsworthScripting
import Foundation
import MailStore

/// The level-2 read commands (GRE-655): everything here reads `seams.store`, fetching from Gmail only
/// what the store does not hold yet (a body, an attachment's bytes, a server search).
extension ScriptEngine {
    /// The system labels `labels` lists, in this order, ahead of the account's own labels.
    static let listedSystemLabels = ["INBOX", "STARRED", "IMPORTANT", "SENT", "DRAFT"]

    /// How many threads `list --unread` reads before filtering. Unread mail past this many threads of a
    /// mailbox is not found; the cap keeps one request from loading a whole mailbox.
    static let unreadScanLimit = 2_000

    func accounts() async throws -> ScriptResult {
        let all = try await resolver.signedIn()
        return .accounts(all.map { AccountInfo(address: ScriptTargetResolver.address($0), name: $0.displayName) })
    }

    func labels(account: String?) async throws -> ScriptResult {
        let accounts = try await resolver.scope(account)
        let order = Dictionary(uniqueKeysWithValues: accounts.enumerated().map { ($1.id, $0) })
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let system = Self.listedSystemLabels
        let labels = try await seams.store.allLabels(accounts: Set(byID.keys))
            .filter { $0.type == "user" || system.contains($0.id) }
            .sorted { l, r in
                if l.accountId != r.accountId { return order[l.accountId, default: 0] < order[r.accountId, default: 0] }
                let li = system.firstIndex(of: l.id) ?? system.count, ri = system.firstIndex(of: r.id) ?? system.count
                if li != ri { return li < ri }
                return l.name.localizedCaseInsensitiveCompare(r.name) == .orderedAscending
            }
        return .labels(labels.compactMap { label in
            byID[label.accountId].map {
                LabelInfo(account: ScriptTargetResolver.address($0), id: label.id, name: label.name, type: label.type)
            }
        })
    }

    func list(mailbox: String?, unreadOnly: Bool, limit: Int, account: String?) async throws -> ScriptResult {
        let accounts = try await resolver.scope(account)
        let ids = Set(accounts.map(\.id))
        let limit = Self.clamp(limit)
        let fetch = unreadOnly ? max(limit, Self.unreadScanLimit) : limit
        let store = seams.store

        var threads: [ThreadSummary]
        let wanted = mailbox?.trimmingCharacters(in: .whitespaces)
        if wanted == nil || wanted?.caseInsensitiveCompare("inbox") == .orderedSame {
            threads = try await store.threadSummariesInInbox(accounts: ids, limit: fetch)
        } else if let wanted {
            // The same name can be a label in several accounts, each with its own id.
            let matches = try await store.allLabels(accounts: ids)
                .filter { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
            guard !matches.isEmpty else {
                throw ScriptError(code: .notFound, message: "No mailbox or label named \(wanted).")
            }
            let groups = Dictionary(grouping: matches, by: \.id).mapValues { Set($0.map(\.accountId)) }
            threads = []
            for (labelID, owners) in groups.sorted(by: { $0.key < $1.key }) {
                threads += try await store.threadSummaries(inLabel: labelID, accounts: owners, limit: fetch)
            }
            threads.sort(by: Self.newestFirst)
        } else {
            threads = []
        }
        if unreadOnly { threads = threads.filter { $0.unreadCount > 0 } }
        threads = Array(threads.prefix(limit))

        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let names = try await labelNames(ids)
        var rows: [MessageInfo] = []
        for thread in threads {
            guard let account = byID[thread.accountId],
                  let newest = try await store.messages(inThread: thread.id, accountId: thread.accountId).last
            else { continue }
            // Flags and labels describe the whole conversation, so `--unread` and the row agree.
            rows.append(info(newest, account: account, labelIDs: Set(thread.labelIds), names: names,
                             unread: thread.unreadCount > 0))
        }
        return .messages(rows)
    }

    func search(query: String, limit: Int, account: String?) async throws -> ScriptResult {
        let accounts = try await resolver.scope(account)
        let ids = Set(accounts.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let limit = Self.clamp(limit)
        let outcome: SearchOutcome
        do {
            outcome = try await seams.search.search(query, localOnly: false, accounts: ids)
        } catch {
            throw ScriptError(code: .failed, message: "The search did not finish. Check the connection and try again.")
        }
        let names = try await labelNames(ids)
        var rows: [MessageInfo] = []
        for ref in outcome.messages where rows.count < limit {
            // Defense in depth, as in `MailStore.messageSummaries(refs:accounts:)`: a hit outside the
            // requested accounts is dropped even if the seam returned it.
            guard let account = byID[ref.accountId],
                  let message = try await seams.store.message(id: ref.id, accountId: ref.accountId) else { continue }
            let labels = try await seams.store.labelIDs(forMessage: ref.id, accountId: ref.accountId)
            rows.append(info(message, account: account, labelIDs: labels, names: names))
        }
        return .messages(rows)
    }

    func read(_ ref: MessageID) async throws -> ScriptResult {
        let (account, message) = try await resolver.message(ref)
        let names = try await labelNames([account.id])
        return .message(try await detail(message, account: account, names: names))
    }

    func thread(_ ref: MessageID) async throws -> ScriptResult {
        let (account, messages) = try await resolver.thread(ref)
        let names = try await labelNames([account.id])
        var details: [MessageDetail] = []
        for message in messages { details.append(try await detail(message, account: account, names: names)) }
        return .thread(details)
    }

    func attachments(_ ref: MessageID, saveTo: String?) async throws -> ScriptResult {
        // The folder is checked before the message, so a bad path costs no lookup and no download.
        let folder = try saveTo.map { try Self.existingFolder($0, library: Self.userLibrary) }
        let (account, message) = try await resolver.message(ref)
        let files = try await seams.store.attachments(forMessage: message.id, accountId: account.id)
            .filter { !$0.id.hasPrefix("inline-") }
            .sorted { ($0.filename ?? "", $0.id) < ($1.filename ?? "", $1.id) }
        var infos: [AttachmentInfo] = []
        for file in files {
            var savedTo: String?
            if let folder {
                guard let data = await seams.attachments.fetchAttachment(
                    messageID: message.id, accountId: account.id, attachmentID: file.id) else {
                    throw ScriptError(code: .failed,
                                      message: "Could not download \(Self.savedName(file.filename)).")
                }
                savedTo = try Self.writeWithoutOverwriting(data, in: folder, named: file.filename).path
            }
            infos.append(AttachmentInfo(id: file.id, filename: file.filename, mimeType: file.mimeType,
                                        size: file.size, savedTo: savedTo))
        }
        return .attachments(infos)
    }

    // MARK: Building results

    /// Label names by account, then id, for the accounts a request covers.
    func labelNames(_ accounts: Set<String>) async throws -> [String: [String: String]] {
        var names: [String: [String: String]] = [:]
        for label in try await seams.store.allLabels(accounts: accounts) {
            names[label.accountId, default: [:]][label.id] = label.name
        }
        return names
    }

    /// `unread` overrides the message's own UNREAD label (a `list` row reports its conversation).
    func info(_ m: Message, account: Account, labelIDs: Set<String>, names: [String: [String: String]],
              unread: Bool? = nil) -> MessageInfo {
        let named = names[account.id] ?? [:]
        let labels = labelIDs.map { named[$0] ?? $0 }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return MessageInfo(
            account: ScriptTargetResolver.address(account), id: m.id, thread: m.threadId, from: m.sender,
            to: AddressParser.recipients(m.toRecipients ?? ""), cc: AddressParser.recipients(m.cc ?? ""),
            subject: m.subject, date: m.internalDate?.formatted(.iso8601), snippet: m.snippet, labels: labels,
            unread: unread ?? labelIDs.contains("UNREAD"), starred: labelIDs.contains("STARRED"),
            hasAttachments: m.hasAttachments)
    }

    func detail(_ m: Message, account: Account, names: [String: [String: String]]) async throws -> MessageDetail {
        let labels = try await seams.store.labelIDs(forMessage: m.id, accountId: account.id)
        return MessageDetail(info: info(m, account: account, labelIDs: labels, names: names),
                             body: try await bodyText(m, account: account))
    }

    /// The stored body, fetched from Gmail first when the store has none. Plain text when there is any,
    /// else the HTML's text (`ReceivedMailText`: linear, capped, off the main actor, no remote loads).
    ///
    /// A fetch writes a body row whenever it succeeds, with nil text for a message that has none, so a
    /// row is "the message's text" even when empty. No row after the fetch means the fetch failed
    /// (offline, Gmail refused): `.failed`, never an empty body a caller would take as the message.
    func bodyText(_ m: Message, account: Account) async throws -> String {
        let store = seams.store
        var body = try await store.body(messageID: m.id, accountId: account.id)
        if body == nil || (body?.plain == nil && body?.html == nil) {
            await seams.bodies.fetchBody(messageID: m.id, accountId: account.id)
            body = try await store.body(messageID: m.id, accountId: account.id)
        }
        guard let body else {
            throw ScriptError(code: .failed, message: "Farnsworth could not fetch the message text.")
        }
        if let plain = body.plain, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return plain }
        return await ReceivedMailText.text(body.html)
    }

    private static func newestFirst(_ l: ThreadSummary, _ r: ThreadSummary) -> Bool {
        let ld = l.latestDate ?? .distantPast, rd = r.latestDate ?? .distantPast
        if ld != rd { return ld > rd }
        return (l.accountId, l.id) < (r.accountId, r.id)
    }

    // MARK: Saving attachments

    /// The real home's Library, from the user database rather than `$HOME` or a sandbox container.
    static var userLibrary: URL {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library", isDirectory: true)
            .resolvingSymlinksInPath()
    }

    /// The folder a caller asked to save into, symlinks resolved, or `.usage`. The app's working folder
    /// is not the caller's, so only a full path means what the caller meant. Refused, because a file
    /// placed there can run or configure something without the user opening it: anything inside
    /// `library` (LaunchAgents, Application Support), any hidden folder, anything inside an app bundle.
    static func existingFolder(_ path: String, library: URL) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw ScriptError(code: .usage, message: "Give the folder to save into as a full path.")
        }
        let folder = URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath()
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ScriptError(code: .usage, message: "There is no folder at \(path).")
        }
        let parts = folder.standardizedFileURL.pathComponents
        if isWithin(folder, library) {
            throw ScriptError(code: .usage, message: "Farnsworth does not save attachments inside the Library folder.")
        }
        if parts.contains(where: { $0.hasPrefix(".") }) {
            throw ScriptError(code: .usage, message: "Farnsworth does not save attachments in a hidden folder.")
        }
        if parts.contains(where: { $0.lowercased().hasSuffix(".app") }) {
            throw ScriptError(code: .usage, message: "Farnsworth does not save attachments inside an app.")
        }
        return folder
    }

    /// Whether `folder` is `library` or inside it, by FILE IDENTITY (device and inode), not spelling: the
    /// default volume ignores case (`~/library`), and `/System/Volumes/Data/...` is a second spelling of
    /// every user folder. Walks from `folder` up through each ancestor. A missing library holds nothing.
    static func isWithin(_ folder: URL, _ library: URL) -> Bool {
        guard let target = identity(library) else { return false }
        // By components, not `deletingLastPathComponent`, which turns "/" into "/.." and never stops.
        var parts = folder.standardizedFileURL.pathComponents
        while !parts.isEmpty {
            if identity(URL(fileURLWithPath: NSString.path(withComponents: parts))) == target { return true }
            parts.removeLast()
        }
        return false
    }

    private static func identity(_ url: URL) -> [UInt64]? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino]
    }

    /// The sender's file name as the reading pane shows and saves it (control, format and bidi
    /// characters gone), with "/" and ":" as dashes and no leading dots, so it cannot leave the folder
    /// or hide itself. Leading dots, whitespace and combining marks go together, scalar by scalar, so
    /// ". .zshenv" and a dot carrying an accent are not hidden names either.
    static func savedName(_ filename: String?) -> String {
        let dashed = filename?.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let shown = ReadingAttachment.shownName(dashed).unicodeScalars
        let start = shown.firstIndex { u in
            guard u != "." else { return false }
            if u.properties.isWhitespace { return false }
            switch u.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: return false
            default: return true
            }
        } ?? shown.endIndex
        let name = String(String.UnicodeScalarView(shown[start...])).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "attachment" : name
    }

    /// Writes `data` as `name` in `folder`, or as "name 2.ext", "name 3.ext" and so on when taken. Never
    /// replaces a file. Every saved file is quarantined as a mail attachment (GRE-583), and one that
    /// cannot be marked is removed and the save reported as failed, as the reading pane's save does.
    static func writeWithoutOverwriting(_ data: Data, in folder: URL, named filename: String?) throws -> URL {
        let name = savedName(filename)
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        for n in 1...1_000 {
            let candidate = n == 1 ? name : (ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            let url = folder.appendingPathComponent(candidate, isDirectory: false)
            if FileManager.default.fileExists(atPath: url.path) { continue }
            do {
                try data.write(to: url, options: .withoutOverwriting)
            } catch {
                // Taken between the check and the write: try the next name. Anything else is a real failure.
                if FileManager.default.fileExists(atPath: url.path) { continue }
                throw ScriptError(code: .failed, message: "Could not save \(candidate) in \(folder.path).")
            }
            do {
                try AttachmentQuarantine.mark(url)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw ScriptError(code: .failed,
                                  message: "Could not mark \(candidate) as a mail attachment, so it was not saved.")
            }
            return url
        }
        throw ScriptError(code: .failed, message: "Could not find a free name for \(name) in \(folder.path).")
    }
}
