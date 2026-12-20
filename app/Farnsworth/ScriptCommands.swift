// GRE-655: the `NSScriptCommand` classes `Farnsworth.sdef` names. Each one only turns the Apple event
// into a `ScriptRequest`, hands it to `ScriptingBridge.shared.run` (the engine, which checks the
// permission switches), and turns the outcome back into an Apple event reply. The mapping both ways is
// `AppleScriptCommands` and `ScriptResult.appleScriptValue` in FarnsworthScripting, tested headless.
//
// Cocoa Scripting calls `performDefaultImplementation` on the main thread. The work is async, so each
// command suspends the event and resumes it from a main-actor task when the engine answers.

import AppKit
import FarnsworthScripting

/// Every friendly command (`open inbox`, `list messages`, `send message` and the rest), told apart by
/// the dictionary's command name. A failure becomes an AppleScript error with the engine's message.
@objc(FarnsworthScriptCommand)
final class FarnsworthScriptCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let request: ScriptRequest
        do {
            let name = AppleScriptCommands.name(eventCode: commandDescription.appleEventCode) ?? ""
            request = try AppleScriptCommands.request(name: name,
                                                      direct: directParameter,
                                                      arguments: evaluatedArguments ?? [:])
        } catch {
            report(error as? ScriptError ?? ScriptError(code: .usage, message: "Farnsworth could not read the command."))
            return nil
        }
        suspendExecution()
        nonisolated(unsafe) let command = self
        Task { @MainActor in
            switch await ScriptingBridge.shared.run(request) {
            case .success(let result):
                command.resumeExecution(withResult: AppleEventValue.descriptor(result.appleScriptValue))
            case .failure(let error):
                command.report(error)
                command.resumeExecution(withResult: nil)
            }
        }
        return nil
    }

    private func report(_ error: ScriptError) {
        scriptErrorNumber = error.code.appleScriptErrorNumber
        scriptErrorString = error.message
    }
}

/// The hidden `perform json` the command line tool sends: a `ScriptWire` request in, a `ScriptWire`
/// envelope out. Errors travel inside the envelope, so the tool reads one format whatever happened.
@objc(FarnsworthJSONCommand)
final class FarnsworthJSONCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let request: ScriptRequest
        do {
            request = try ScriptWire.decodeRequest(directParameter as? String ?? "")
        } catch {
            return Self.envelope(.failure(ScriptError(
                code: .usage,
                message: "Farnsworth could not read the request. The farnsworth tool and the app may be different versions.")))
        }
        suspendExecution()
        nonisolated(unsafe) let command = self
        Task { @MainActor in
            let outcome = await ScriptingBridge.shared.run(request)
            command.resumeExecution(withResult: Self.envelope(outcome))
        }
        return nil
    }

    /// The JSON reply. Encoding cannot fail for these types; if it ever did, the fallback is still JSON.
    private static func envelope(_ outcome: Result<ScriptResult, ScriptError>) -> String {
        (try? ScriptWire.encode(outcome))
            ?? #"{"error":{"code":"failed","message":"Farnsworth could not encode the reply."}}"#
    }
}

/// `ScriptResult.appleScriptValue` as an Apple event descriptor. Records carry their keys as user
/// fields, so a script reads `subject of r` (and `|from| of r`, `from` being an AppleScript word)
/// exactly as the JSON names them. A missing value at the top is no result at all.
enum AppleEventValue {
    private static let userRecordFields: AEKeyword = 0x7573_7266   // 'usrf'
    private static let missingValue: OSType = 0x6D73_6E67          // 'msng'

    static func descriptor(_ value: Any) -> NSAppleEventDescriptor? {
        value is NSNull ? nil : element(value)
    }

    private static func element(_ value: Any) -> NSAppleEventDescriptor {
        switch value {
        case let text as String:
            return NSAppleEventDescriptor(string: text)
        case let flag as Bool:
            return NSAppleEventDescriptor(boolean: flag)
        case let number as Int:
            if let small = Int32(exactly: number) { return NSAppleEventDescriptor(int32: small) }
            return NSAppleEventDescriptor(double: Double(number))
        case let record as [String: Any]:
            let fields = NSAppleEventDescriptor.list()
            for key in record.keys.sorted() {
                fields.insert(NSAppleEventDescriptor(string: key), at: fields.numberOfItems + 1)
                fields.insert(element(record[key] as Any), at: fields.numberOfItems + 1)
            }
            let descriptor = NSAppleEventDescriptor.record()
            descriptor.setDescriptor(fields, forKeyword: userRecordFields)
            return descriptor
        case let items as [Any]:
            let list = NSAppleEventDescriptor.list()
            for item in items { list.insert(element(item), at: list.numberOfItems + 1) }
            return list
        default:
            return NSAppleEventDescriptor(typeCode: missingValue)
        }
    }
}
