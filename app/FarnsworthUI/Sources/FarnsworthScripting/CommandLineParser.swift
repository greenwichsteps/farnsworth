import Foundation

/// Turns CLI arguments into a `ScriptRequest`. Spellings follow the design's command list.
/// `help` is handled by the CLI itself. No command exists for Trash, Spam, delete, filters, forwarding,
/// vacation, signatures, account settings or unsubscribe, so each is a usage error.
public enum CommandLineParser {
    public static let defaultLimit = 25
    public static let maxLimit = 200

    private static let valueFlags: Set<String> = [
        "--account", "--to", "--cc", "--bcc", "--subject", "--body", "--limit", "--mailbox", "--save",
    ]
    private static let boolFlags: Set<String> = ["--all", "--send", "--unread"]

    private struct Parsed {
        var positionals: [String] = []
        var values: [String: [String]] = [:]
        var bools: Set<String> = []
    }

    private static func usage(_ message: String) -> ScriptError {
        ScriptError(code: .usage, message: message)
    }

    private static func tokenize(_ args: ArraySlice<String>, allowed: Set<String>) throws(ScriptError) -> Parsed {
        var p = Parsed()
        var i = args.startIndex
        while i < args.endIndex {
            let a = args[i]
            i += 1
            guard a.hasPrefix("--") else { p.positionals.append(a); continue }
            guard allowed.contains(a) else { throw usage("Unknown option \(a).") }
            if boolFlags.contains(a) {
                p.bools.insert(a)
            } else {
                guard i < args.endIndex else { throw usage("\(a) needs a value.") }
                p.values[a, default: []].append(args[i])
                i += 1
            }
        }
        return p
    }

    private static func one(_ p: Parsed, _ what: String) throws(ScriptError) -> String {
        guard p.positionals.count == 1, !p.positionals[0].isEmpty else {
            throw usage("Expected exactly one \(what).")
        }
        return p.positionals[0]
    }

    private static func none(_ p: Parsed) throws(ScriptError) {
        if !p.positionals.isEmpty { throw usage("Unexpected argument \(p.positionals[0]).") }
    }

    private static func account(_ p: Parsed) -> String? { p.values["--account"]?.last }

    private static func message(_ p: Parsed, _ what: String = "message id") throws(ScriptError) -> MessageID {
        MessageID(account: account(p), id: try one(p, what))
    }

    private static func limit(_ p: Parsed) throws(ScriptError) -> Int {
        guard let s = p.values["--limit"]?.last else { return defaultLimit }
        guard let n = Int(s) else { throw usage("--limit needs a number.") }
        return min(max(n, 1), maxLimit)
    }

    private static func compose(_ p: Parsed) throws(ScriptError) -> Compose {
        try none(p)
        return Compose(to: p.values["--to"] ?? [], cc: p.values["--cc"] ?? [], bcc: p.values["--bcc"] ?? [],
                       subject: p.values["--subject"]?.last ?? "", body: p.values["--body"]?.last ?? "",
                       account: account(p))
    }

    public static func parse(_ args: [String]) throws(ScriptError) -> ScriptRequest {
        guard let command = args.first else { throw usage("No command given. Run farnsworth help.") }
        let rest = args.dropFirst()
        let acct: Set<String> = ["--account"]
        let composeFlags: Set<String> = ["--to", "--cc", "--bcc", "--subject", "--body", "--account"]

        switch command {
        case "version":
            try none(try tokenize(rest, allowed: []))
            return .version
        case "open":
            let p = try tokenize(rest, allowed: acct)
            guard let kind = p.positionals.first else { throw usage("open needs inbox, label, search or message.") }
            let tail = Array(p.positionals.dropFirst())
            switch kind {
            case "inbox":
                guard tail.isEmpty else { throw usage("open inbox takes no argument.") }
                return .open(.inbox(account: account(p)))
            case "label", "search", "message":
                guard tail.count == 1, !tail[0].isEmpty else { throw usage("open \(kind) needs one argument.") }
                switch kind {
                case "label": return .open(.label(name: tail[0], account: account(p)))
                case "search": return .open(.search(tail[0]))
                default: return .open(.message(MessageID(account: account(p), id: tail[0])))
                }
            default:
                throw usage("open needs inbox, label, search or message.")
            }
        case "draft":
            return .draft(try compose(try tokenize(rest, allowed: composeFlags)))
        case "save-draft":
            return .saveDraft(try compose(try tokenize(rest, allowed: composeFlags)))
        case "send":
            return .send(try compose(try tokenize(rest, allowed: composeFlags)))
        case "reply":
            let p = try tokenize(rest, allowed: ["--all", "--send", "--body", "--account"])
            return .reply(try message(p), all: p.bools.contains("--all"), body: p.values["--body"]?.last,
                          send: p.bools.contains("--send"))
        case "check":
            let p = try tokenize(rest, allowed: acct)
            try none(p)
            return .check(account: account(p))
        case "accounts":
            try none(try tokenize(rest, allowed: []))
            return .accounts
        case "labels":
            let p = try tokenize(rest, allowed: acct)
            try none(p)
            return .labels(account: account(p))
        case "list":
            let p = try tokenize(rest, allowed: ["--mailbox", "--unread", "--limit", "--account"])
            try none(p)
            return .list(mailbox: p.values["--mailbox"]?.last, unreadOnly: p.bools.contains("--unread"),
                         limit: try limit(p), account: account(p))
        case "search":
            let p = try tokenize(rest, allowed: ["--limit", "--account"])
            return .search(query: try one(p, "query"), limit: try limit(p), account: account(p))
        case "read": return .read(try message(try tokenize(rest, allowed: acct)))
        case "thread": return .thread(try message(try tokenize(rest, allowed: acct), "thread id"))
        case "attachments":
            let p = try tokenize(rest, allowed: ["--save", "--account"])
            return .attachments(try message(p), saveTo: p.values["--save"]?.last)
        case "label", "unlabel":
            let p = try tokenize(rest, allowed: acct)
            guard p.positionals.count == 2, !p.positionals[1].isEmpty else {
                throw usage("\(command) needs a message id and a label name.")
            }
            let m = MessageID(account: account(p), id: p.positionals[0])
            return command == "label" ? .label(m, label: p.positionals[1]) : .unlabel(m, label: p.positionals[1])
        case "mark-read": return .markRead(try message(try tokenize(rest, allowed: acct)))
        case "mark-unread": return .markUnread(try message(try tokenize(rest, allowed: acct)))
        case "star": return .star(try message(try tokenize(rest, allowed: acct)))
        case "unstar": return .unstar(try message(try tokenize(rest, allowed: acct)))
        case "archive": return .archive(try message(try tokenize(rest, allowed: acct)))
        case "move-to-inbox": return .moveToInbox(try message(try tokenize(rest, allowed: acct)))
        case "send-draft": return .sendDraft(try message(try tokenize(rest, allowed: acct), "draft id"))
        default:
            throw usage("Unknown command \(command). Run farnsworth help.")
        }
    }

    public static let help = """
    farnsworth: work with your mail in Farnsworth from a terminal, a script or an agent.

    Open (always allowed):
      open inbox | label NAME | search QUERY | message ID   [--account ADDRESS]
      draft [--to A] [--cc A] [--bcc A] [--subject S] [--body B] [--account ADDRESS]
      reply ID [--all] [--body B] [--account ADDRESS]
      check [--account ADDRESS]
      version | help

    Read and organize (needs "Let other apps read and organize my mail"):
      accounts
      labels [--account ADDRESS]
      list [--mailbox inbox|LABEL] [--unread] [--limit N] [--account ADDRESS]
      search QUERY [--limit N] [--account ADDRESS]
      read ID | thread ID | attachments ID [--save DIR]
      label ID NAME | unlabel ID NAME
      mark-read ID | mark-unread ID | star ID | unstar ID | archive ID | move-to-inbox ID
      save-draft [same options as draft]

    Send (needs "Let other apps send mail without asking"):
      send [same options as draft]
      reply ID --send [--all] [--body B]
      send-draft ID

    ID is a Gmail message id; add --account when you have more than one account.
    --limit defaults to 25 and is at most 200. Output is JSON. Exit codes: 0 ok, 1 usage or not found,
    2 permission, 3 Farnsworth not ready.
    """
}
