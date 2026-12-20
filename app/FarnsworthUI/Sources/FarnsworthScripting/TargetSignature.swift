import Foundation
import Security

/// Security review H3. The `farnsworth` tool finds Farnsworth by bundle id, which any process of the same
/// user can claim, and its request may carry a message body. So before sending, it checks the target's
/// code signature: signed by the same Apple team as the tool itself, or, for a build signed for one Mac
/// only (no team, `app/BUILDING.md`), exactly the app the tool is inside. A check by process id can race
/// the process exiting and its id being reused; Apple events address a process by id anyway.
extension CommandLineTool {
    public static let wrongSigner = ScriptError(
        code: .failed,
        message: "The Farnsworth that is running is not signed like this farnsworth tool, so the tool sent it nothing.")

    /// The code requirement the target must meet, or nil when none can be formed (then nothing is sent).
    /// `teamID` is this tool's own; `containingApp` the app it is inside.
    public static func requirementForTarget(teamID: String?, containingApp: URL?) -> String? {
        if let teamID, isTeamIdentifier(teamID) {
            return #"identifier "\#(appBundleIdentifier)" and anchor apple generic and certificate leaf[subject.OU] = "\#(teamID)""#
        }
        guard let containingApp else { return nil }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecStaticCodeCreateWithPath(containingApp as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { return nil }
        return text as String
    }

    /// Apple's team identifiers: ten characters, A to Z and 0 to 9. Nothing else reaches requirement text.
    static func isTeamIdentifier(_ s: String) -> Bool {
        s.count == 10 && s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    /// This process's signing team, nil when it has none (signed for one Mac only, or unsigned).
    public static func ownTeamID() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Whether the running process `pid` is validly signed and meets `requirement`. False on any error.
    public static func process(_ pid: pid_t, satisfies requirement: String) -> Bool {
        guard pid > 0 else { return false }
        var code: SecCode?
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code
        else { return false }
        return SecCodeCheckValidity(code, [], compiled) == errSecSuccess
    }
}
