import XCTest
@testable import FarnsworthUI
import MailStore

/// New-mail banners get a moment each (founder, 2026-11-24: two emails arriving together showed the
/// first banner for half a second before the second covered it). macOS decides how long a banner
/// stays; what the app controls is when it posts the next one.
final class PacedNotificationsTests: XCTestCase {
    /// Virtual time: `sleep` advances it at once, so a test of seconds-apart banners runs instantly.
    actor Time {
        var now: Duration = .zero
        func advance(_ d: Duration) { now += d }
    }

    actor Posted: Notifying {
        var log: [(at: Duration, alert: NewMailAlert)] = []
        let time: Time
        init(time: Time) { self.time = time }
        func notify(_ alerts: [NewMailAlert]) async {
            let at = await time.now
            for a in alerts { log.append((at, a)) }
        }
        @MainActor func setBadge(_ count: Int) {}
    }

    private func alert(_ id: String, from sender: String = "Someone") -> NewMailAlert {
        NewMailAlert(accountId: "a", messageID: id, title: sender, body: "Subject \(id)")
    }

    private func pacer(read: Set<String> = []) -> (PacedNotifications, Posted, Time) {
        let time = Time()
        let posted = Posted(time: time)
        let pacer = PacedNotifications(wrapping: posted, spacing: .seconds(4), maxWaiting: 3,
                                       now: { await time.now }, sleep: { await time.advance($0) },
                                       stillUnread: { !read.contains($0.id) })
        return (pacer, posted, time)
    }

    /// `NewMailAlerts.build` hands them over newest first; banners go out in arrival order, so the
    /// newest ends up on top, four seconds apart.
    func testTwoAtOnceGoOutOldestFirstFourSecondsApart() async {
        let (pacer, posted, _) = pacer()
        await pacer.notify([alert("new"), alert("old")])
        let log = await posted.log
        XCTAssertEqual(log.map(\.alert.messageID), ["old", "new"])
        XCTAssertEqual(log.map(\.at), [.zero, .seconds(4)])
    }

    func testOneArrivingAfterTheGapGoesOutAtOnce() async {
        let (pacer, posted, time) = pacer()
        await pacer.notify([alert("1")])
        await time.advance(.seconds(10))
        await pacer.notify([alert("2")])
        let got = await posted.log.map(\.at)
        XCTAssertEqual(got, [.zero, .seconds(10)])
    }

    func testOneArrivingInsideTheGapWaitsOutTheRestOfIt() async {
        let (pacer, posted, time) = pacer()
        await pacer.notify([alert("1")])
        await time.advance(.seconds(1))
        await pacer.notify([alert("2")])
        let got = await posted.log.map(\.at)
        XCTAssertEqual(got, [.zero, .seconds(4)])
    }

    /// Six at once would trickle in over twenty seconds. The first goes out, two more wait their turn,
    /// and the rest become one banner that says how many and from whom.
    func testABacklogBeyondThreeBecomesOneSummary() async {
        let (pacer, posted, _) = pacer()
        let six = (1...6).reversed().map { alert("m\($0)", from: "Sender \($0)") }   // newest first
        await pacer.notify(six)
        let log = await posted.log
        XCTAssertEqual(log.count, 4)
        XCTAssertEqual(log.prefix(3).map(\.alert.messageID), ["m1", "m2", "m3"])
        let summary = log[3].alert
        XCTAssertEqual(summary.title, "3 more new messages")
        XCTAssertEqual(summary.body, "From Sender 4, Sender 5 and Sender 6")
        XCTAssertEqual(summary.messageID, "m6", "a click opens the newest of them")
        XCTAssertEqual(summary.messageCount, 3)
        XCTAssertEqual(log.map(\.at), [.zero, .seconds(4), .seconds(8), .seconds(12)])
    }

    func testASummaryOfManyNamesTwoSendersAndCountsTheRest() {
        let alerts = (1...5).map { alert("m\($0)", from: "S\($0)") }
        let s = PacedNotifications.summary(of: alerts)
        XCTAssertEqual(s.title, "5 more new messages")
        XCTAssertEqual(s.body, "From S1, S2 and 3 others")
    }

    /// A summary already counting several (a big sync's "12 new messages") adds its count, not one.
    func testASummaryCountsEveryMessageItStandsFor() {
        let big = NewMailAlert(accountId: "a", messageID: "x", title: "12 new messages", body: "in your Inbox", messageCount: 12)
        let s = PacedNotifications.summary(of: [alert("m1", from: "S1"), big])
        XCTAssertEqual(s.title, "13 more new messages")
    }

    /// Opened before its turn came, a message needs no banner.
    func testAMessageReadWhileWaitingIsDropped() async {
        let (pacer, posted, _) = pacer(read: ["old"])
        await pacer.notify([alert("new"), alert("old")])
        let got = await posted.log.map(\.alert.messageID)
        XCTAssertEqual(got, ["new"])
    }

    // MARK: One chime per burst (founder, 2026-11-25: opening the laptop played the sound for every
    // banner, every four seconds). A banner sounds only if none went out in the last 30 seconds.

    func testABurstChimesOnceOnItsFirstBanner() async {
        let (pacer, posted, _) = pacer()
        let six = (1...6).reversed().map { alert("m\($0)", from: "Sender \($0)") }
        await pacer.notify(six)
        let chimes = await posted.log.map(\.alert.chimes)
        XCTAssertEqual(chimes, [true, false, false, false], "the summary is silent too")
    }

    func testMailJoiningABurstStaysSilent() async {
        let (pacer, posted, time) = pacer()
        await pacer.notify([alert("1")])
        await time.advance(.seconds(20))
        await pacer.notify([alert("2")])
        let chimes = await posted.log.map(\.alert.chimes)
        XCTAssertEqual(chimes, [true, false])
    }

    func testMailAfterAQuietHalfMinuteChimesAgain() async {
        let (pacer, posted, time) = pacer()
        await pacer.notify([alert("2"), alert("1")])          // 1 at 0 s, 2 at 4 s
        await time.advance(.seconds(30))                       // 34 s: 30 s after the last banner
        await pacer.notify([alert("3")])
        let chimes = await posted.log.map(\.alert.chimes)
        XCTAssertEqual(chimes, [true, false, true])
    }

    /// A banner that never shows cannot have chimed, so the first one that does show chimes.
    func testWhenTheFirstIsDroppedAsReadTheNextOneChimes() async {
        let (pacer, posted, _) = pacer(read: ["1"])
        await pacer.notify([alert("2"), alert("1")])
        let log = await posted.log
        XCTAssertEqual(log.map(\.alert.messageID), ["2"])
        XCTAssertEqual(log.map(\.alert.chimes), [true])
    }
}
