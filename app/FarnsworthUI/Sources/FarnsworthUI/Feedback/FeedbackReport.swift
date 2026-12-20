import Foundation

/// One report from Help > Send Feedback (GRE-580), exactly as it goes to the feedback endpoint. Every
/// field is listed here and nothing else is ever attached: no account id, no address of the user's mail,
/// no subject, no message id. `contact` is an address the user TYPED after ticking "You may contact me".
public struct FeedbackReport: Encodable, Equatable, Sendable {
    public struct Screenshot: Encodable, Equatable, Sendable {
        public enum Kind: String, Encodable, Sendable { case png = "image/png", jpeg = "image/jpeg" }
        public var type: Kind
        /// Encoded as base64 by `JSONEncoder`.
        public var data: Data
        public init(type: Kind, data: Data) { self.type = type; self.data = data }
    }

    /// One id per report, kept across Try Again, so a resend after a timeout is stored once (review M7).
    public var reportId: String
    public var token: String
    public var what: String
    public var expected: String
    public var contact: String?
    public var appVersion: String
    public var appBuild: String
    public var macOS: String
    public var accounts: Int
    public var logs: String?
    public var screenshot: Screenshot?

    public init(reportId: String, token: String, what: String, expected: String, contact: String?, appVersion: String,
                appBuild: String, macOS: String, accounts: Int, logs: String?, screenshot: Screenshot?) {
        self.reportId = reportId; self.token = token; self.what = what; self.expected = expected; self.contact = contact
        self.appVersion = appVersion; self.appBuild = appBuild; self.macOS = macOS; self.accounts = accounts
        self.logs = logs; self.screenshot = screenshot
    }

    /// The body as sent. Synthesized `Encodable` leaves a nil optional out (the Worker refuses a null).
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
