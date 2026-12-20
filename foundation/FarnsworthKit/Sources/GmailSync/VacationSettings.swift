import Foundation
import GmailAPI

/// Domain representation of Gmail's vacation auto-responder, decoupled from the wire model.
/// On the wire startTime/endTime are epoch-millis strings; here they are `Date?`.
public struct VacationSettings: Sendable, Equatable {
    public var enabled: Bool
    public var subject: String?
    public var bodyPlainText: String?
    public var bodyHtml: String?
    /// Send the auto-reply only to people in the user's Contacts.
    public var restrictToContacts: Bool
    /// Send the auto-reply only to people in the user's own domain.
    public var restrictToDomain: Bool
    /// Optional active window. When set, Gmail only auto-replies between start and end.
    public var start: Date?
    public var end: Date?

    public init(enabled: Bool = false, subject: String? = nil, bodyPlainText: String? = nil,
                bodyHtml: String? = nil, restrictToContacts: Bool = false,
                restrictToDomain: Bool = false, start: Date? = nil, end: Date? = nil) {
        self.enabled = enabled; self.subject = subject
        self.bodyPlainText = bodyPlainText; self.bodyHtml = bodyHtml
        self.restrictToContacts = restrictToContacts; self.restrictToDomain = restrictToDomain
        self.start = start; self.end = end
    }
}

extension VacationSettings {
    init(wire: GmailVacation) {
        self.init(
            enabled: wire.enableAutoReply ?? false,
            subject: wire.responseSubject,
            bodyPlainText: wire.responseBodyPlainText,
            bodyHtml: wire.responseBodyHtml,
            restrictToContacts: wire.restrictToContacts ?? false,
            restrictToDomain: wire.restrictToDomain ?? false,
            start: wire.startTime.flatMap(Self.date(fromEpochMillis:)),   // nil if absent/malformed
            end: wire.endTime.flatMap(Self.date(fromEpochMillis:)))
    }

    var wire: GmailVacation {
        GmailVacation(
            enableAutoReply: enabled,
            responseSubject: subject,
            responseBodyPlainText: bodyPlainText,
            responseBodyHtml: bodyHtml,
            restrictToContacts: restrictToContacts,
            restrictToDomain: restrictToDomain,
            startTime: start.map(Self.epochMillisString(from:)),
            endTime: end.map(Self.epochMillisString(from:)))
    }

    // Gmail's startTime/endTime are int64 epoch millis serialized as strings (same convention as
    // GmailMessageMeta.internalDate). A non-numeric string maps to nil rather than crashing.
    private static func date(fromEpochMillis s: String) -> Date? {
        Int64(s).map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
    private static func epochMillisString(from date: Date) -> String {
        String(Int64((date.timeIntervalSince1970 * 1000).rounded()))
    }
}
