import Foundation

/// An event on the user's primary calendar, reduced to what an invitation banner needs (GRE-382).
public struct CalendarEvent: Equatable, Sendable {
    public let id: String
    /// "confirmed", "cancelled"
    public let status: String?
    public let attendees: [Attendee]
    public let htmlLink: String?
    /// The organizer's address: a banner refuses to answer an event whose organizer is not the invitation's.
    public let organizerEmail: String?
    public let summary: String?
    /// `start.dateTime`, else the all-day `start.date`.
    public let start: String?
    /// `end.dateTime`, else the all-day `end.date` (exclusive).
    public let end: String?
    public let location: String?
    /// Google's SEQUENCE for the event: the only revision number the banner may trust (the file's is forgeable).
    public let sequence: Int?
    /// The event's Google Meet address (`hangoutLink`), as Google gives it; the banner validates it.
    public let meetLink: String?
    /// RRULE/EXDATE/RDATE lines of a series (empty for a single event and for one occurrence).
    public let recurrence: [String]
    /// True for one occurrence of a series (`recurringEventId` is set).
    public let isOccurrence: Bool

    public struct Attendee: Equatable, Sendable {
        public let email: String
        public let isSelf: Bool
        /// needsAction, accepted, tentative, declined
        public let responseStatus: String
        /// Google's `displayName` (organizer- or contact-authored text).
        public let name: String?
        public let isOrganizer: Bool

        public init(email: String, isSelf: Bool, responseStatus: String, name: String? = nil,
                    isOrganizer: Bool = false) {
            self.email = email
            self.isSelf = isSelf
            self.responseStatus = responseStatus
            self.name = name
            self.isOrganizer = isOrganizer
        }
    }

    /// The user's own entry. Google lets a token answer only as its own attendee (any other entry fails
    /// 400 omittedAttendeesSpecified), so reads and writes both use this and never match by address.
    public var selfAttendee: Attendee? { attendees.first { $0.isSelf } }

    /// Whether this event's organizer is `email` (trimmed, case-insensitive). Nil on either side is no match:
    /// a forged invitation can carry a real event's UID, so an unknown organizer is never trusted.
    public func organizerMatches(_ email: String?) -> Bool {
        guard let a = Self.normalizedAddress(organizerEmail), let b = Self.normalizedAddress(email) else { return false }
        return a == b
    }

    /// The one address normalization: trimmed, lowercased, nil when empty.
    public static func normalizedAddress(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !t.isEmpty else { return nil }
        return t
    }

    /// Why this account cannot answer the invitation from `organizer` (the file's ORGANIZER address), or nil.
    /// ONE predicate for the read (what the banner offers) and the write (what is sent), so buttons are never
    /// shown that can only fail. Order: a forged UID first, then a cancelled event, then no self attendee.
    public enum AnswerRefusal: String, Equatable, Sendable { case organizerMismatch, cancelled, noSelfAttendee }

    public func answerRefusal(forOrganizer organizer: String?) -> AnswerRefusal? {
        if !organizerMatches(organizer) { return .organizerMismatch }
        if status == "cancelled" { return .cancelled }
        if selfAttendee == nil { return .noSelfAttendee }
        return nil
    }

    public init(id: String, status: String?, attendees: [Attendee], htmlLink: String?,
                organizerEmail: String? = nil, summary: String? = nil, start: String? = nil,
                end: String? = nil, location: String? = nil, sequence: Int? = nil, meetLink: String? = nil,
                recurrence: [String] = [], isOccurrence: Bool = false) {
        self.sequence = sequence
        self.meetLink = meetLink
        self.recurrence = recurrence
        self.isOccurrence = isOccurrence
        self.end = end
        self.location = location
        self.organizerEmail = organizerEmail
        self.summary = summary
        self.start = start
        self.id = id
        self.status = status
        self.attendees = attendees
        self.htmlLink = htmlLink
    }
}

public enum CalendarAnswer: String, Sendable { case accepted, tentative, declined }

/// The write refused before sending anything. Distinct from `CalendarError.http`, so a log line never claims
/// an HTTP status that no request returned.
public struct CalendarAnswerRefused: Error, Equatable, Sendable {
    public enum Reason: String, Sendable { case eventNotFound, organizerMismatch, cancelled, noSelfAttendee }
    public let reason: Reason
}

public extension CalendarAPIClient {
    /// Re-reads the event and answers it as the token's own attendee, only if `answerRefusal` allows it.
    /// The write is the last line of defense against a forged invitation that carries a real event's UID.
    func answerInvitation(iCalUID: String, recurrenceId: String?, organizer: String?, answer: CalendarAnswer,
                          sendUpdates: String) async throws {
        guard let event = try await event(iCalUID: iCalUID, recurrenceId: recurrenceId) else {
            throw CalendarAnswerRefused(reason: .eventNotFound)
        }
        if let refusal = event.answerRefusal(forOrganizer: organizer) {
            throw CalendarAnswerRefused(reason: Self.reason(refusal))
        }
        guard let me = event.selfAttendee else { throw CalendarAnswerRefused(reason: .noSelfAttendee) }
        _ = try await respond(eventId: event.id, email: me.email, answer: answer, sendUpdates: sendUpdates)
    }

    private static func reason(_ r: CalendarEvent.AnswerRefusal) -> CalendarAnswerRefused.Reason {
        switch r {
        case .organizerMismatch: .organizerMismatch
        case .cancelled: .cancelled
        case .noSelfAttendee: .noSelfAttendee
        }
    }
}

public enum CalendarError: Error, Equatable {
    case http(status: Int, body: String)
}

public protocol CalendarAPIClient: Sendable {
    /// The event on the primary calendar with this iCalUID; with `recurrenceId`, that instance. Nil if none.
    func event(iCalUID: String, recurrenceId: String?) async throws -> CalendarEvent?
    /// Sets the attendee `email`'s response; `sendUpdates` is "all", "externalOnly" or "none" (live check C3).
    func respond(eventId: String, email: String, answer: CalendarAnswer, sendUpdates: String) async throws -> CalendarEvent
}

public struct LiveCalendarAPI: CalendarAPIClient {
    private let tokenProvider: any GmailTokenProvider
    private let session: URLSession
    private static let base = "https://www.googleapis.com/calendar/v3/calendars/primary"

    public init(tokenProvider: any GmailTokenProvider, session: URLSession? = nil) {
        self.tokenProvider = tokenProvider
        self.session = session ?? Self.session
    }

    public func event(iCalUID: String, recurrenceId: String?) async throws -> CalendarEvent? {
        let found = try Self.parseWire(try await send(URLRequest(url: Self.findURL(iCalUID: iCalUID)), retrying: true))
        let originalStart = recurrenceId.flatMap(Self.rfc3339)
        switch Self.pick(found, recurrenceId: recurrenceId) {
        case .none:
            return nil
        case .event(let e):
            return e
        case .needsInstances(let seriesId):
            guard let originalStart else { return nil }
            let data = try await send(URLRequest(url: Self.instancesURL(seriesId: seriesId, originalStart: originalStart)), retrying: true)
            return try Self.parseEvents(data).first
        }
    }

    public func respond(eventId: String, email: String, answer: CalendarAnswer, sendUpdates: String) async throws -> CalendarEvent {
        let req = Self.respondRequest(eventId: eventId, email: email, answer: answer, sendUpdates: sendUpdates)
        // Never retried: a 503 after Google applied the change would mail the organizer a second time.
        return try Self.parseEvent(try await send(req, retrying: false))
    }

    // MARK: request

    /// Calendar data is personal. An ephemeral configuration with no `urlCache` stores nothing on disk.
    /// Its own session: People's is not shared.
    static let sessionConfiguration: URLSessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }()

    private static let session = URLSession(configuration: sessionConfiguration)

    private func send(_ request: URLRequest, retrying: Bool) async throws -> Data {
        var req = request
        req.setValue("Bearer \(try await tokenProvider.accessToken())", forHTTPHeaderField: "Authorization")
        let session = self.session
        let op: () async throws -> Data = {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                throw CalendarError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
            }
            return data
        }
        return retrying ? try await withBackoff(op) : try await op()
    }

    private func withBackoff(_ op: () async throws -> Data) async throws -> Data {
        var attempt = 0
        while true {
            do { return try await op() }
            catch CalendarError.http(let status, _) where Self.retryable(status) && attempt < 5 {
                let delay = min(pow(2.0, Double(attempt)), 30) + Double.random(in: 0...0.5)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                attempt += 1
            }
        }
    }

    private static func retryable(_ status: Int) -> Bool {
        status == 429 || status == 500 || status == 502 || status == 503
    }

    /// ASCII letters and digits plus `-._~`: `@`, `+` and `/` in a UID or event id must all be escaped.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    static func findURL(iCalUID: String) -> URL {
        URL(string: "\(base)/events?iCalUID=\(encode(iCalUID))&showDeleted=true&maxResults=250")!
    }

    static func instancesURL(seriesId: String, originalStart: String) -> URL {
        URL(string: "\(base)/events/\(encode(seriesId))/instances?originalStart=\(encode(originalStart))&showDeleted=true")!
    }

    static func respondRequest(eventId: String, email: String, answer: CalendarAnswer, sendUpdates: String) -> URLRequest {
        var req = URLRequest(url: URL(string: "\(base)/events/\(encode(eventId))?sendUpdates=\(encode(sendUpdates))")!)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // attendeesOmitted lets one attendee answer without sending (and so overwriting) the guest list.
        let body: [String: Any] = [
            "attendeesOmitted": true,
            "attendees": [["email": email, "responseStatus": answer.rawValue]],
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// The ICS `RECURRENCE-ID` (`20261113T180000Z` or `20261113`) as RFC 3339; nil for any other shape.
    static func rfc3339(_ ics: String) -> String? {
        let chars = Array(ics)
        func digits(_ range: Range<Int>) -> Bool { chars[range].allSatisfy { $0.isASCII && $0.isNumber } }
        func s(_ range: Range<Int>) -> String { String(chars[range]) }
        if chars.count == 8, digits(0..<8) {
            return "\(s(0..<4))-\(s(4..<6))-\(s(6..<8))"
        }
        if chars.count == 16, digits(0..<8), chars[8] == "T", digits(9..<15), chars[15] == "Z" {
            return "\(s(0..<4))-\(s(4..<6))-\(s(6..<8))T\(s(9..<11)):\(s(11..<13)):\(s(13..<15))Z"
        }
        return nil
    }

    // MARK: selection

    enum Pick: Equatable {
        case none
        case event(CalendarEvent)
        /// Ask the series' `instances` endpoint for the occurrence.
        case needsInstances(seriesId: String)
    }

    /// Which of the events sharing an iCalUID is the invitation. Pure, so it is testable without a network.
    static func pick(_ items: [WireEvent], recurrenceId: String?) -> Pick {
        guard let first = items.first else { return .none }
        let series = items.first { $0.recurringEventId == nil }
        guard let recurrenceId else { return .event((series ?? first).event) }
        guard let target = rfc3339(recurrenceId) else { return .none }
        if let match = items.first(where: { $0.startMatches(target) }) { return .event(match.event) }
        if let series { return .needsInstances(seriesId: series.id) }
        return .needsInstances(seriesId: first.recurringEventId ?? first.id)
    }

    // MARK: response

    static func parseWire(_ data: Data) throws -> [WireEvent] {
        try JSONDecoder().decode(WireList.self, from: data).items ?? []
    }

    static func parseEvents(_ data: Data) throws -> [CalendarEvent] {
        try parseWire(data).map(\.event)
    }

    static func parseEvent(_ data: Data) throws -> CalendarEvent {
        try JSONDecoder().decode(WireEvent.self, from: data).event
    }

    struct WireList: Decodable { let items: [WireEvent]? }
    struct WireTime: Decodable { let dateTime: String?; let date: String? }
    struct WireOrganizer: Decodable { let email: String? }
    struct WireAttendee: Decodable {
        let email: String?; let `self`: Bool?; let responseStatus: String?; let displayName: String?
        let organizer: Bool?
    }
    struct WireEvent: Decodable {
        let id: String
        let status: String?
        let htmlLink: String?
        let recurringEventId: String?
        let originalStartTime: WireTime?
        let attendees: [WireAttendee]?
        let summary: String?
        let organizer: WireOrganizer?
        let start: WireTime?
        let end: WireTime?
        let location: String?
        let sequence: Int?
        let hangoutLink: String?
        let recurrence: [String]?

        var event: CalendarEvent {
            CalendarEvent(
                id: id, status: status,
                attendees: (attendees ?? []).compactMap { a in
                    guard let email = a.email else { return nil }
                    return CalendarEvent.Attendee(email: email, isSelf: a.`self` ?? false,
                                                  responseStatus: a.responseStatus ?? "needsAction",
                                                  name: a.displayName, isOrganizer: a.organizer ?? false)
                },
                htmlLink: htmlLink, organizerEmail: organizer?.email, summary: summary,
                start: start?.dateTime ?? start?.date,
                end: end?.dateTime ?? end?.date, location: location, sequence: sequence,
                meetLink: hangoutLink, recurrence: recurrence ?? [], isOccurrence: recurringEventId != nil)
        }

        /// `target` is RFC 3339 (`...Z`) or a bare date. Google writes offsets like `-08:00`, so compare instants.
        func startMatches(_ target: String) -> Bool {
            guard let start = originalStartTime else { return false }
            if let date = start.date { return date == target }
            guard let dateTime = start.dateTime else { return false }
            let f = ISO8601DateFormatter()
            guard let a = f.date(from: dateTime), let b = f.date(from: target) else { return false }
            return a == b
        }
    }
}
