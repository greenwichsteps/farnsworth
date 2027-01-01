import XCTest
@testable import FarnsworthUI

/// The arithmetic of the open probe (`OpenTimeline`): which marks count for which open, and what
/// one open's line reports. Times are seconds on one clock, as `CACurrentMediaTime` and an event's
/// `timestamp` are.
final class OpenTimelineTests: XCTestCase {
    private let a = MailTarget.thread(account: "acct", id: "a")
    private let b = MailTarget.thread(account: "acct", id: "b")

    private func shown(_ t: inout OpenTimeline, _ target: MailTarget, at: Double, fetched: Int = 0,
                       webBody: Bool = true) {
        t.shown(target, at: at, kind: "INBOX", messages: 3, fetched: fetched, webBody: webBody)
    }

    func testAFullOpenMeasuresEveryStageFromTheEvent() {
        var t = OpenTimeline()
        t.begin(a, event: 10.000, now: 10.004)
        shown(&t, a, at: 10.012)
        t.framePresented(.conversation, at: 10.030)
        t.bodyLaidOut(at: 10.040)
        t.framePresented(.body, at: 10.050)
        XCTAssertEqual(t.result, OpenTimeline.Result(
            kind: "INBOX", messages: 3, fetched: 0, fromEvent: true, toSelection: 4,
            toData: 12, toFirstFrame: 30, toBodyLaidOut: 40, toBodyFrame: 50))
    }

    func testWithNoEventTheClockStartsAtTheSelectionAndSaysSo() {
        var t = OpenTimeline()
        t.begin(a, event: nil, now: 5.000)
        shown(&t, a, at: 5.010)
        t.framePresented(.conversation, at: 5.020)
        t.bodyLaidOut(at: 5.025)
        t.framePresented(.body, at: 5.030)
        XCTAssertEqual(t.result?.fromEvent, false)
        XCTAssertEqual(t.result?.toFirstFrame, 20)
    }

    func testAStaleEventIsNotTakenForTheInput() {
        // An event from a second ago did not cause this selection (a programmatic one, or a sync).
        var t = OpenTimeline()
        t.begin(a, event: 3.000, now: 4.000)
        XCTAssertEqual(t.start, 4.000)
        XCTAssertFalse(t.fromEvent)
    }

    func testNoResultUntilBothFramesArePresented() {
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        shown(&t, a, at: 1.01)
        XCTAssertNil(t.result)
        t.framePresented(.conversation, at: 1.02)
        XCTAssertNil(t.result, "the body has not been drawn yet")
    }

    func testANewerOpenDiscardsTheOlderOnesMarks() {
        var t = OpenTimeline()
        t.begin(a, event: 1.0, now: 1.0)
        t.begin(b, event: 1.1, now: 1.1)
        shown(&t, a, at: 1.15)   // the older open's data landing late
        XCTAssertNil(t.dataAt, "a mark for a target that is no longer being timed is ignored")
        shown(&t, b, at: 1.12)
        XCTAssertEqual(t.dataAt, 1.12)
    }

    func testABodyLaidOutBeforeTheConversationIsCommittedIsNotThisOpensBody() {
        // The last conversation's web view reporting a height.
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        t.bodyLaidOut(at: 1.005)
        XCTAssertNil(t.bodyAt)
    }

    /// A warmed web view can lay the email out before the open's last reads finish (Pro walk,
    /// 2026-12-30: 16 of 50 bodies dropped). Once the conversation is committed the pane holds only its
    /// email views, so their height counts.
    func testABodyLaidOutAfterTheCommitButBeforeTheDataCounts() {
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1.005)
        t.step("commit", a, at: 1.006)
        t.bodyLaidOut(at: 1.090)
        XCTAssertEqual(t.bodyAt, 1.090)
        t.framePresented(.body, at: 1.100)
        shown(&t, a, at: 1.120)
        t.framePresented(.conversation, at: 1.130)
        XCTAssertEqual(t.result?.toBodyLaidOut, 90)
        XCTAssertEqual(t.result?.toBodyFrame, 100)
        XCTAssertEqual(t.result?.toFirstFrame, 130)
    }

    func testAFrameIsCountedOnceForItsStage() {
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        shown(&t, a, at: 1.01)
        t.framePresented(.conversation, at: 1.02)
        t.framePresented(.conversation, at: 1.04)
        XCTAssertEqual(t.firstFrameAt, 1.02)
    }

    func testAnOpenWhoseBodyNeverDrawsEndsWithoutABody() {
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        shown(&t, a, at: 1.01)
        t.framePresented(.conversation, at: 1.02)
        XCTAssertEqual(t.finishWithoutBody(), OpenTimeline.Result(
            kind: "INBOX", messages: 3, fetched: 0, fromEvent: true, toSelection: 0,
            toData: 10, toFirstFrame: 20, toBodyLaidOut: nil, toBodyFrame: nil))
        XCTAssertNil(t.target, "finished: nothing is being timed")
    }

    func testTheLineCarriesNoIdentifiers() {
        let r = OpenTimeline.Result(kind: "INBOX", messages: 3, fetched: 1, fromEvent: true, toSelection: 4,
                                    toData: 12, toFirstFrame: 30, toBodyLaidOut: 40, toBodyFrame: 50)
        XCTAssertEqual(r.line, "open-probe kind=INBOX messages=3 fetched=1 input=event select=4 data=12 frame=30 body=40 bodyframe=50")
        let none = OpenTimeline.Result(kind: "allMail", messages: 1, fetched: 0, fromEvent: false, toSelection: 0,
                                       toData: 9, toFirstFrame: 17, toBodyLaidOut: nil, toBodyFrame: nil)
        XCTAssertEqual(none.line, "open-probe kind=allMail messages=1 fetched=0 input=selection select=0 data=9 frame=17 body=- bodyframe=-")
    }

    func testSelectingTheRowAlreadyBeingTimedAgainIsNotANewOpen() {
        // The List hands the same selection back while the open is under way (rows updating as bodies
        // arrive). Starting over then threw away the open being timed, so it never logged.
        var t = OpenTimeline()
        t.begin(a, event: 1.000, now: 1.004)
        shown(&t, a, at: 1.012)
        t.begin(a, event: nil, now: 1.050)
        XCTAssertEqual(t.start, 1.000)
        XCTAssertEqual(t.dataAt, 1.012)
    }

    func testTheSameRowAfterItsOpenFinishedIsANewOpen() {
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        shown(&t, a, at: 1.01)
        t.framePresented(.conversation, at: 1.02)
        _ = t.finishWithoutBody()
        t.begin(a, event: 5, now: 5)
        XCTAssertEqual(t.start, 5)
        XCTAssertNil(t.dataAt)
    }

    func testAnOpenThatNeverReachedAFrameSaysWhichMarksItHad() {
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        shown(&t, a, at: 1.01)
        XCTAssertEqual(t.incompleteLine, "open-probe incomplete kind=INBOX data=yes frame=no body=no bodyframe=no")
        var none = OpenTimeline()
        none.begin(a, event: 1, now: 1)
        XCTAssertEqual(none.incompleteLine, "open-probe incomplete kind=none data=no frame=no body=no bodyframe=no")
    }

    func testAPlainTextBodyIsDrawnInTheFirstFrame() {
        // Plain text is native text, drawn with the conversation: no web view reports it.
        var t = OpenTimeline()
        t.begin(a, event: 1.000, now: 1.002)
        shown(&t, a, at: 1.010, webBody: false)
        t.framePresented(.conversation, at: 1.025)
        XCTAssertEqual(t.result?.line,
                       "open-probe kind=INBOX messages=3 fetched=0 input=event select=2 data=10 frame=25 body=text bodyframe=25")
    }

    func testANewOpenHandsBackTheOneItReplaced() {
        // The walk moves on before an unfinished open's timeout: it must be logged, not dropped.
        var t = OpenTimeline()
        t.begin(a, event: 1, now: 1)
        shown(&t, a, at: 1.01)
        t.framePresented(.conversation, at: 1.02)
        let replaced = t.begin(b, event: 2, now: 2)
        XCTAssertEqual(replaced, "open-probe kind=INBOX messages=3 fetched=0 input=event select=0 data=10 frame=20 body=- bodyframe=-")
        XCTAssertEqual(t.target, b)
        let unreached = t.begin(a, event: 3, now: 3)
        XCTAssertEqual(unreached, "open-probe incomplete kind=none data=no frame=no body=no bodyframe=no")
    }
    func testStepsBetweenTheSelectionAndTheDataAreReportedInOrder() {
        var t = OpenTimeline()
        t.begin(a, event: 2.000, now: 2.003)
        t.step("task", a, at: 2.045)
        t.step("plan", a, at: 2.060)
        t.step("build", a, at: 2.130)
        shown(&t, a, at: 2.150)
        t.framePresented(.conversation, at: 2.170)
        t.bodyLaidOut(at: 2.180)
        t.framePresented(.body, at: 2.190)
        XCTAssertEqual(t.result?.steps, "task:45,plan:60,build:130")
        XCTAssertTrue(t.result?.line.hasSuffix(" steps=task:45,plan:60,build:130") == true)
    }

    func testAStepForAnotherRowOrAfterTheDataIsIgnored() {
        var t = OpenTimeline()
        t.begin(a, event: 2.000, now: 2.000)
        t.step("task", b, at: 2.010)        // another open's step
        shown(&t, a, at: 2.020)
        t.step("late", a, at: 2.030)        // after the data: not part of reaching it
        t.framePresented(.conversation, at: 2.040)
        XCTAssertEqual(t.finishWithoutBody()?.steps, "")
    }
    func testTheFirstFrameAfterTheCommitIsWhenThePaneWasPainted() {
        var t = OpenTimeline()
        t.begin(a, event: 3.000, now: 3.002)
        t.framePresented(.paint, at: 3.010)     // before the commit: the previous conversation's frame
        t.step("commit", a, at: 3.080)
        t.framePresented(.paint, at: 3.110)
        t.framePresented(.paint, at: 3.127)     // only the first counts
        shown(&t, a, at: 3.150)
        t.framePresented(.conversation, at: 3.170)
        t.bodyLaidOut(at: 3.175)
        t.framePresented(.body, at: 3.180)
        XCTAssertEqual(t.result?.toPaint, 110)
        XCTAssertTrue(t.result?.line.contains(" paint=110 steps=commit:80") == true)
    }
}
