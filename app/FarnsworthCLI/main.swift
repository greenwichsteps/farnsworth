// GRE-655: the `farnsworth` command line tool, embedded at Farnsworth.app/Contents/Helpers/farnsworth.
// It parses its arguments, sends ONE hidden Apple event (`perform json`, 'Frns'/'Perf') carrying a
// `ScriptWire` request, and prints the reply as JSON: results on stdout, errors on stderr, exit codes
// 0 ok, 1 usage, not found or failed, 2 permission, 3 not ready. Everything testable (parsing, path
// handling, error mapping, output) is `CommandLineTool` in FarnsworthScripting; this file only finds or
// launches the app and sends the event. It holds no tokens and reads no mail itself.

import AppKit
import FarnsworthScripting

private func fail(_ error: ScriptError) -> Never {
    FileHandle.standardError.write(Data((CommandLineTool.output(error) + "\n").utf8))
    exit(error.code.exitCode)
}

private func succeed(_ result: ScriptResult) -> Never {
    FileHandle.standardOutput.write(Data((CommandLineTool.output(result) + "\n").utf8))
    exit(0)
}

private func fourCharCode(_ s: String) -> FourCharCode {
    s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
}

/// The app this binary lives in, through any symlink on the PATH.
private let app: URL? = {
    let path = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    return CommandLineTool.containingApp(executable: path)
}()

/// Waits, running the run loop so `NSRunningApplication` updates, until `launched` has finished
/// launching. The bound is the same 30 s deadline whether the app was running or just opened.
private func waitUntilLaunched(_ launched: NSRunningApplication, deadline: Date) {
    while !launched.isFinishedLaunching {
        if launched.isTerminated { fail(ScriptError(code: .notReady, message: "Farnsworth quit while opening.")) }
        if Date() > deadline { fail(CommandLineTool.launchTimeout) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
}

/// The process the request goes to, which is always Farnsworth itself (the request may carry a message
/// body). A running copy wins: the one this tool is inside, else any. Otherwise open the app this tool is
/// inside, without bringing it forward, after checking it is Farnsworth.
private func targetProcess() -> pid_t {
    let deadline = Date().addingTimeInterval(CommandLineTool.launchWaitSeconds)
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: CommandLineTool.appBundleIdentifier)
        .filter { !$0.isTerminated }
    if let i = CommandLineTool.preferredIndex(bundleURLs: running.map(\.bundleURL), containingApp: app) {
        let target = running[i]
        guard CommandLineTool.isFarnsworth(bundleIdentifier: target.bundleIdentifier) else {
            fail(CommandLineTool.notFarnsworth)
        }
        waitUntilLaunched(target, deadline: deadline)
        return target.processIdentifier
    }
    guard let app else { fail(CommandLineTool.notInsideApp) }
    guard CommandLineTool.isFarnsworth(bundleIdentifier: Bundle(url: app)?.bundleIdentifier) else {
        fail(CommandLineTool.notFarnsworth)
    }
    final class Box: @unchecked Sendable {
        var launched: NSRunningApplication?
        var failed = false
    }
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    NSWorkspace.shared.openApplication(at: app, configuration: configuration) { launched, error in
        box.launched = launched
        box.failed = launched == nil || error != nil
        done.signal()
    }
    while done.wait(timeout: .now()) == .timedOut {
        if Date() > deadline { fail(CommandLineTool.launchTimeout) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    guard !box.failed, let launched = box.launched else {
        fail(ScriptError(code: .notReady, message: "Farnsworth could not be opened."))
    }
    guard CommandLineTool.isFarnsworth(bundleIdentifier: launched.bundleIdentifier) else {
        fail(CommandLineTool.notFarnsworth)
    }
    waitUntilLaunched(launched, deadline: deadline)
    return launched.processIdentifier
}

private func send(_ request: ScriptRequest) -> Never {
    let json: String
    do { json = try ScriptWire.encode(request) } catch {
        fail(ScriptError(code: .failed, message: "The tool could not write the request."))
    }
    // Security review H3: only to a Farnsworth signed like this tool (same team, or for a build signed
    // for one Mac only, the very app this tool is inside). Another process can claim the bundle id.
    let pid = targetProcess()
    guard let requirement = CommandLineTool.requirementForTarget(teamID: CommandLineTool.ownTeamID(), containingApp: app),
          CommandLineTool.process(pid, satisfies: requirement)
    else { fail(CommandLineTool.wrongSigner) }
    let event = NSAppleEventDescriptor(
        eventClass: fourCharCode("Frns"), eventID: fourCharCode("Perf"),
        targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    event.setParam(NSAppleEventDescriptor(string: json), forKeyword: keyDirectObject)
    let reply: NSAppleEventDescriptor
    do {
        reply = try event.sendEvent(options: [.waitForReply], timeout: CommandLineTool.timeoutSeconds)
    } catch {
        fail(CommandLineTool.error(osStatus: (error as NSError).code))
    }
    if let status = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, status != 0 {
        fail(CommandLineTool.error(osStatus: Int(status)))
    }
    switch CommandLineTool.decodeReply(reply.paramDescriptor(forKeyword: keyDirectObject)?.stringValue) {
    case .success(let result): succeed(result)
    case .failure(let error): fail(error)
    }
}

let plan: CommandLineTool.Plan
do {
    plan = try CommandLineTool.plan(Array(CommandLine.arguments.dropFirst()),
                                    workingDirectory: FileManager.default.currentDirectoryPath)
} catch {
    fail(error)
}

switch plan {
case .help:
    FileHandle.standardOutput.write(Data((CommandLineTool.helpText(app: app) + "\n").utf8))
    exit(0)
case .version:
    let info = app.flatMap { Bundle(url: $0)?.infoDictionary } ?? Bundle.main.infoDictionary
    succeed(CommandLineTool.versionResult(info: info))
case .send(let request):
    send(request)
}
