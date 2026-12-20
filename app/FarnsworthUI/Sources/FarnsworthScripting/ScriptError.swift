import Foundation

/// Stable error codes for every scripting front door. The CLI maps them to exit codes.
public enum ScriptErrorCode: String, Codable, Sendable {
    case usage, notFound, ambiguous, permission, notReady, failed

    /// 0 is success; 1 usage, not found, ambiguous or failed; 2 permission; 3 app not ready.
    public var exitCode: Int32 {
        switch self {
        case .usage, .notFound, .ambiguous, .failed: 1
        case .permission: 2
        case .notReady: 3
        }
    }
}

public struct ScriptError: Error, Codable, Equatable, Sendable {
    public var code: ScriptErrorCode
    public var message: String

    public init(code: ScriptErrorCode, message: String) {
        self.code = code
        self.message = message
    }
}
