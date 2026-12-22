import XCTest
@testable import FarnsworthUI
import MailStore

/// Review 2026-12-18, 5 #3: a closed-app banner plays the "New mail sound" chosen in Settings, once per
/// burst, and not right after the app's own banner.
@MainActor
final class PushSoundTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testTheChosenSoundReachesTheExtension() {
        let state = PushState(store: InMemoryPushStore())
        state.setNewMailSound("Glass")
        XCTAssertEqual(state.claimSound(at: t0), .named("Glass"))
    }

    func testNoneStaysSilentAndNothingStoredIsTheDefault() {
        let silent = PushState(store: InMemoryPushStore())
        silent.setNewMailSound(NewMailSound.none)
        XCTAssertEqual(silent.claimSound(at: t0), .none)
        XCTAssertEqual(PushState(store: InMemoryPushStore()).claimSound(at: t0), .systemDefault)
    }

    /// Each banner starts the quiet again, as in the app: a steady trickle chimes on its first only.
    func testABurstChimesOnce() {
        let state = PushState(store: InMemoryPushStore())
        XCTAssertEqual(state.claimSound(at: t0), .systemDefault)
        XCTAssertEqual(state.claimSound(at: t0.addingTimeInterval(20)), .none)
        XCTAssertEqual(state.claimSound(at: t0.addingTimeInterval(40)), .none)
        XCTAssertEqual(state.claimSound(at: t0.addingTimeInterval(70)), .systemDefault)
    }

    /// The clock moved back an hour: the old time must not silence an hour of mail.
    func testATimeFromTheFutureDoesNotSilence() {
        let state = PushState(store: InMemoryPushStore())
        state.setBannerPosted(at: t0.addingTimeInterval(3600))
        XCTAssertEqual(state.claimSound(at: t0), .systemDefault)
    }

    func testTheExtensionDoesNotChimeRightAfterTheAppsBanner() async {
        let state = PushState(store: InMemoryPushStore())
        let t0 = self.t0
        let pacer = PacedNotifications(wrapping: NoNotifications(), now: { .zero }, sleep: { _ in },
                                       stillUnread: { $0.id != "read" }, posted: { state.setBannerPosted(at: t0) })
        await pacer.notify([NewMailAlert(accountId: "a", messageID: "read", title: "Ana", body: "x")])
        XCTAssertEqual(state.claimSound(at: t0.addingTimeInterval(-60)), .systemDefault, "a dropped banner counted")
        await pacer.notify([NewMailAlert(accountId: "a", messageID: "m", title: "Ana", body: "x")])
        XCTAssertEqual(state.claimSound(at: t0.addingTimeInterval(5)), .none)
    }

    // MARK: the mirror

    func testTheMirrorFollowsTheSetting() async throws {
        let suite = "PushSoundTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Glass", forKey: NewMailSound.storageKey)
        let store = InMemoryPushStore()
        let mirror = PushSoundMirror(defaults: defaults, state: PushState(store: store))
        mirror.start()
        XCTAssertEqual(store.get("push_sound"), "Glass", "the sound chosen before this build never reached the extension")

        defaults.set(NewMailSound.none, forKey: NewMailSound.storageKey)
        for _ in 0..<2000 where store.get("push_sound") != "none" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.get("push_sound"), "none")

        defaults.removeObject(forKey: NewMailSound.storageKey)
        for _ in 0..<2000 where store.get("push_sound") != "default" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.get("push_sound"), "default")
    }
}
