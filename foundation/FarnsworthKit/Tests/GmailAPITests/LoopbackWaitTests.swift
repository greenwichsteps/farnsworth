import XCTest
@testable import GmailAPI

/// The cancel and timeout paths of `waitForCode` are the substance of GRE-270, and they had no tests —
/// which is how that issue shipped half-built twice. The `?error=` half was testable (via the pure
/// `LoopbackRoute.classify`) and got built; the half locked inside a `private` class did not.
///
/// None of this needs the network: `listener` is nil until `start()`, so `listener?.cancel()` no-ops.
final class LoopbackWaitTests: XCTestCase {
    /// Race `body` against a deadline and fail if the deadline wins.
    ///
    /// Every test here would otherwise fail by HANGING when its production mechanism is removed —
    /// verified by mutation on both the backstop timeout and the pre-install `cancelled` check. That is
    /// precisely the trap this branch fixed on the `SessionModel` side, and then reproduced over here.
    private func bounded(_ seconds: Double = 5,
                         _ body: @escaping @Sendable () async -> Void) async {
        let finished = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask { await body(); return true }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(finished, "timed out after \(seconds)s — the wait never resolved")
    }

    func testTimesOutInsteadOfWaitingForever() async {
        // The original bug: closing the consent tab sends NOTHING, so nothing ever resumed the wait.
        await bounded {
            let l = LoopbackListener()
            do {
                _ = try await l.waitForCode(expectedState: "s", timeout: .milliseconds(20))
                XCTFail("expected the backstop timeout to fire")
            } catch {
                XCTAssertEqual(error as? OAuthError, .timedOut)
            }
        }
    }

    func testCancellationResolvesAsOAuthCanceledNotCancellationError() async {
        // Load-bearing: the app decides whether a cancel is a user choice or a failure. Matching on
        // `CancellationError` there sent every user-initiated cancel to the `.failed` error card.
        //
        // This is deterministic only because the timeout child rethrows its cancelled `Task.sleep` as
        // `.canceled` too. Without that both children disagree, `group.next()` returns whichever
        // finishes first, and this very assertion failed ~11% of runs.
        await bounded {
            let l = LoopbackListener()
            let t = Task { try await l.waitForCode(expectedState: "s", timeout: .seconds(300)) }
            try? await Task.sleep(for: .milliseconds(20))   // let the continuation install
            t.cancel()

            do {
                _ = try await t.value
                XCTFail("expected a throw on cancellation")
            } catch {
                XCTAssertEqual(error as? OAuthError, .canceled)
                XCTAssertFalse(error is CancellationError,
                               "callers must not have to key off CancellationError here")
            }
        }
    }

    func testCancellationBeforeTheContinuationInstallsStillResolves() async {
        // The `cancelled` flag exists for this ordering: cancel can land before the continuation is
        // stored, and without the flag the installer would park forever on a torn-down listener.
        // Same deterministic `.canceled` as the case above, by the same mechanism.
        await bounded {
            let l = LoopbackListener()
            let t = Task { try await l.waitForCode(expectedState: "s", timeout: .seconds(300)) }
            t.cancel()   // immediately, racing the install

            do {
                _ = try await t.value
                XCTFail("expected a throw rather than a hang")
            } catch {
                XCTAssertEqual(error as? OAuthError, .canceled)
            }
        }
    }

    func testARedirectResolvesImmediatelyDespiteTheLongTimeout() async {
        await bounded {
            let l = LoopbackListener()
            let t = Task { try await l.waitForCode(expectedState: "s", timeout: .seconds(300)) }
            l.finish(.success("auth-code"))   // before or after the wait installs: both must resolve

            let code = try? await t.value
            XCTAssertEqual(code, "auth-code")   // did not wait out the 300s sibling
        }
    }

    // MARK: Late arrivals (founder, 2026-12-16)
    //
    // Google's pages can outlast the wait (two-step verification, a tab left open). The browser then
    // came back to a CLOSED port and Chrome showed "127.0.0.1 refused to connect". These start a real
    // listener on 127.0.0.1, because the defect is precisely what the socket does after the wait.

    /// One GET to the listener; nil when nothing answers (connection refused).
    private func get(_ port: Int) async -> (status: Int, body: String)? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "http://127.0.0.1:\(port)/?state=s&code=late-code"),
              let (data, resp) = try? await session.data(from: url) else { return nil }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    func testTheBackstopGivesGooglesPagesFifteenMinutes() {
        XCTAssertEqual(LoopbackListener.defaultTimeout, .seconds(900))
    }

    func testARedirectAfterTheTimeoutGetsAPageInsteadOfARefusedConnection() async throws {
        let l = LoopbackListener()
        let port = try await l.start()
        do {
            _ = try await l.waitForCode(expectedState: "s", timeout: .milliseconds(20))
            XCTFail("expected the backstop timeout")
        } catch { XCTAssertEqual(error as? OAuthError, .timedOut) }

        let reply = await get(port)
        XCTAssertNotNil(reply, "the browser must reach a page, not 'refused to connect'")
        XCTAssertEqual(reply?.status, 200)
        XCTAssertTrue(reply?.body.contains(LoopbackPage.expiredHeading) ?? false)
        XCTAssertFalse(reply?.body.contains(LoopbackPage.successHeading) ?? true,
                       "a late code must never read as a finished sign-in")
    }

    func testARedirectAfterCancelGetsTheSamePage() async throws {
        let l = LoopbackListener()
        let port = try await l.start()
        let t = Task { try await l.waitForCode(expectedState: "s", timeout: .seconds(300)) }
        try? await Task.sleep(for: .milliseconds(20))
        t.cancel()
        _ = try? await t.value

        let reply = await get(port)
        XCTAssertTrue(reply?.body.contains(LoopbackPage.expiredHeading) ?? false)
    }

    /// The port is open before `waitForCode` sets the state. A request then with an EMPTY state (which
    /// would equal the unset one) must be ignored, not kept as the answer for the wait that follows.
    func testARequestBeforeTheWaitWithAnEmptyStateIsIgnored() async throws {
        XCTAssertEqual(LoopbackRoute.classify(query: ["state": "", "code": "x"], expectedState: ""), .keepWaiting)
        let l = LoopbackListener()
        let port = try await l.start()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/?state=&code=planted"))
        _ = try? await session.data(from: url)
        let t = Task { try await l.waitForCode(expectedState: "s", timeout: .milliseconds(300)) }
        do {
            let code = try await t.value
            XCTFail("a code planted before the wait was taken: \(code)")
        } catch { XCTAssertEqual(error as? OAuthError, .timedOut) }
    }

    func testTheLateListenerClosesAfterItsWindow() async throws {
        let l = LoopbackListener()
        l.lateWindow = .milliseconds(100)
        let port = try await l.start()
        _ = try? await l.waitForCode(expectedState: "s", timeout: .milliseconds(20))

        let closed = await eventually { await self.get(port) == nil }
        XCTAssertTrue(closed, "nothing may listen on the port once the late window ends")
    }

    func testASuccessfulRedirectStillClosesTheListenerAtOnce() async throws {
        let l = LoopbackListener()
        let port = try await l.start()
        let t = Task { try await l.waitForCode(expectedState: "s", timeout: .seconds(300)) }
        let waiting = await eventually { l.isWaiting }   // a request before this has no state to match
        XCTAssertTrue(waiting)
        let first = await get(port)
        XCTAssertTrue(first?.body.contains(LoopbackPage.successHeading) ?? false)
        let code = try? await t.value
        XCTAssertEqual(code, "late-code")
        let closed = await eventually { await self.get(port) == nil }
        XCTAssertTrue(closed, "a finished sign-in leaves nothing listening")
    }

    /// Polls for up to 10 s; returns whether the condition came true. Fast when it does.
    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
