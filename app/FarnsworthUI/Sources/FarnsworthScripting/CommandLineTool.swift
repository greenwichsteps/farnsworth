import Foundation

/// The testable half of the `farnsworth` command line tool (`app/FarnsworthCLI/main.swift` is the rest:
/// finding or launching the app and sending the Apple event). Everything here is pure: arguments to a
/// plan, Apple event errors to `ScriptError`, the reply to a result, and a result to the JSON it prints.
public enum CommandLineTool {
    /// What the tool does with its arguments. `help` and `version` are answered by the tool itself and
    /// send no Apple event, so neither launches the app nor triggers the Automation prompt.
    public enum Plan: Equatable, Sendable {
        case help
        case version
        case send(ScriptRequest)
    }

    /// The Apple event timeout. The app may wait up to 30 s for a mailbox window before doing the work.
    public static let timeoutSeconds: TimeInterval = 120
    /// How long the tool waits for a launched app to finish launching.
    public static let launchWaitSeconds: TimeInterval = 30

    /// The app the tool talks to. A running copy is used whatever its build.
    public static let appBundleIdentifier = "com.greenwichsteps.farnsworth"

    public static let launchTimeout = ScriptError(code: .notReady, message: "Farnsworth did not finish opening in time.")

    /// Farnsworth is not running and this tool is not inside Farnsworth.app, so there is nothing to open.
    public static let notInsideApp = ScriptError(
        code: .failed,
        message: "Farnsworth is not running, and this farnsworth tool is not inside Farnsworth.app, so it cannot open it.")

    /// The app found is not Farnsworth. The request may carry a message body; it never goes to another app.
    public static let notFarnsworth = ScriptError(code: .failed, message: "The farnsworth tool could not find Farnsworth.")

    /// Only Farnsworth itself, exactly.
    public static func isFarnsworth(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == appBundleIdentifier
    }

    /// Among running copies of Farnsworth (by their bundle URLs), the one this tool is inside, else the
    /// first. Nil when none is running.
    public static func preferredIndex(bundleURLs: [URL?], containingApp: URL?) -> Int? {
        guard !bundleURLs.isEmpty else { return nil }
        if let containingApp {
            let own = containingApp.resolvingSymlinksInPath().standardizedFileURL.path
            if let i = bundleURLs.firstIndex(where: { $0?.resolvingSymlinksInPath().standardizedFileURL.path == own }) {
                return i
            }
        }
        return 0
    }

    public static let permissionMessage =
        "Allow your terminal to control Farnsworth in System Settings > Privacy & Security > Automation."

    /// `workingDirectory` is the caller's: a relative `--save` folder is made absolute here, because the
    /// app's working directory is not the caller's.
    public static func plan(_ args: [String], workingDirectory: String) throws(ScriptError) -> Plan {
        if args.isEmpty || ["help", "--help", "-h"].contains(args[0]) { return .help }
        let request = try CommandLineParser.parse(args)
        switch request {
        case .version:
            return .version
        case .attachments(let id, let saveTo?):
            guard !saveTo.isEmpty else { throw ScriptError(code: .usage, message: "--save needs a folder.") }
            return .send(.attachments(id, saveTo: absolutePath(saveTo, workingDirectory: workingDirectory)))
        default:
            return .send(request)
        }
    }

    /// `~` expanded, a relative path resolved against `workingDirectory`, `.` and `..` removed. Symlinks
    /// are left alone; the app checks the real folder itself.
    public static func absolutePath(_ path: String, workingDirectory: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded)
            : URL(fileURLWithPath: workingDirectory, isDirectory: true).appendingPathComponent(expanded)
        var result = url.standardizedFileURL.path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// An Apple event that could not be sent or answered. Only the status number is named.
    public static func error(osStatus: Int) -> ScriptError {
        switch osStatus {
        case -1743:   // errAEEventNotPermitted: Automation denied for the calling app
            ScriptError(code: .permission, message: permissionMessage)
        case -1712:   // errAETimeout
            ScriptError(code: .notReady, message: "Farnsworth did not answer in time.")
        default:
            ScriptError(code: .failed, message: "Farnsworth could not be reached (error \(osStatus)).")
        }
    }

    /// The text the app's `perform json` returned. Anything that is not a `ScriptWire` envelope is a
    /// generic failure.
    public static func decodeReply(_ text: String?) -> Result<ScriptResult, ScriptError> {
        guard let text, let outcome = try? ScriptWire.decodeResponse(text) else {
            return .failure(ScriptError(
                code: .failed,
                message: "Farnsworth sent a reply the tool could not read. The tool and the app may be different versions."))
        }
        return outcome
    }

    /// What goes to stdout: the same shape AppleScript sees (`ScriptResult.appleScriptValue`), as pretty
    /// JSON with sorted keys. A plain "ok" becomes `{"ok": true, "message": ...}` so stdout is always an
    /// object or an array.
    public static func output(_ result: ScriptResult) -> String {
        let value: Any
        if case .ok(let text) = result {
            value = ["ok": true, "message": text.map { $0 as Any } ?? NSNull()] as [String: Any]
        } else {
            value = result.appleScriptValue
        }
        return json(value, pretty: true)
            ?? #"{"error":{"code":"failed","message":"The tool could not write the result."}}"#
    }

    /// What goes to stderr: `{"error": {"code": ..., "message": ...}}` on one line.
    public static func output(_ error: ScriptError) -> String {
        json(["error": ["code": error.code.rawValue, "message": error.message]], pretty: false)
            ?? #"{"error":{"code":"failed","message":"The tool could not write the error."}}"#
    }

    private static func json(_ value: Any, pretty: Bool) -> String? {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        if pretty { options.insert(.prettyPrinted) }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The `.app` bundle that holds this executable, found from its real path (symlinks resolved, since
    /// people link the tool into a folder on their PATH). Nil when it is not inside an app.
    public static func containingApp(executable: URL) -> URL? {
        var url = executable.resolvingSymlinksInPath().standardizedFileURL
        while url.path != "/" && !url.path.isEmpty {
            url = url.deletingLastPathComponent()
            if url.pathExtension.lowercased() == "app" { return url.standardizedFileURL }
        }
        return nil
    }

    /// The agent guide inside the app.
    public static func agentsPath(app: URL) -> String {
        app.appendingPathComponent("Contents/Resources/AGENTS.md").path
    }

    /// The help text, with the agent guide's path when the tool is inside the app.
    public static func helpText(app: URL?) -> String {
        guard let app else { return CommandLineParser.help }
        return CommandLineParser.help + "\n\nFor agents: \(agentsPath(app: app))"
    }

    /// The `version` answer, from the app's Info.plist (or the tool's own when it is not in an app).
    public static func versionResult(info: [String: Any]?) -> ScriptResult {
        let short = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String
        return .ok(build.map { "Farnsworth \(short) (\($0))" } ?? "Farnsworth \(short)")
    }
}
