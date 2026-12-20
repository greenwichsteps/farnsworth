import XCTest
import FarnsworthScripting
@testable import FarnsworthUI

private final class FakeSwitches: ScriptingSwitchStore, @unchecked Sendable {
    private let lock = NSLock()
    private var on: Set<ScriptLevel> = []
    private(set) var writes = 0
    func isOn(_ level: ScriptLevel) -> Bool {
        if level == .open { return true }
        lock.lock(); defer { lock.unlock() }
        return on.contains(level)
    }
    @discardableResult func set(_ level: ScriptLevel, on value: Bool) -> Bool {
        if level == .open { return true }
        lock.lock(); defer { lock.unlock() }
        writes += 1
        if value { on.insert(level) } else { on.remove(level) }
        return true
    }
}

private final class FakeAuth: DeviceOwnerAuthenticating, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    let answer: Bool
    init(answer: Bool) { self.answer = answer }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    func authenticate(reason: String) async -> Bool {
        record()
        return answer
    }
    private func record() { lock.withLock { _calls += 1 } }
}

@MainActor
final class ScriptingConsentTests: XCTestCase {
    func testSendNeedsAuthToTurnOn() async {
        let store = FakeSwitches()
        let auth = FakeAuth(answer: false)
        let consent = ScriptingConsent(store: store, auth: auth)
        await consent.setSend(true)
        XCTAssertFalse(consent.send)
        XCTAssertFalse(consent.allows(.send))
        XCTAssertEqual(store.writes, 0)
        XCTAssertEqual(auth.calls, 1)
    }

    func testSendTurnsOnWhenAuthSucceeds() async {
        let store = FakeSwitches()
        let auth = FakeAuth(answer: true)
        let consent = ScriptingConsent(store: store, auth: auth)
        await consent.setSend(true)
        XCTAssertTrue(consent.send)
        XCTAssertTrue(store.isOn(.send))
        XCTAssertFalse(store.isOn(.readOrganize))
    }

    func testTurningSendOffNeedsNoAuth() async {
        let store = FakeSwitches()
        store.set(.send, on: true)
        let auth = FakeAuth(answer: false)
        let consent = ScriptingConsent(store: store, auth: auth)
        XCTAssertTrue(consent.send)
        await consent.setSend(false)
        XCTAssertFalse(consent.send)
        XCTAssertFalse(store.isOn(.send))
        XCTAssertEqual(auth.calls, 0)
    }

    func testReadOrganizeNeedsNoAuth() {
        let store = FakeSwitches()
        let auth = FakeAuth(answer: false)
        let consent = ScriptingConsent(store: store, auth: auth)
        consent.setReadOrganize(true)
        XCTAssertTrue(consent.readOrganize)
        XCTAssertTrue(store.isOn(.readOrganize))
        XCTAssertEqual(auth.calls, 0)
    }

    func testAllowsReadsStoreEachCall() {
        let store = FakeSwitches()
        let consent = ScriptingConsent(store: store, auth: FakeAuth(answer: true))
        XCTAssertFalse(consent.allows(.readOrganize))
        store.set(.readOrganize, on: true)
        XCTAssertTrue(consent.allows(.readOrganize))
        store.set(.readOrganize, on: false)
        XCTAssertFalse(consent.allows(.readOrganize))
    }

    func testUserDefaultsHaveNoEffect() {
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "scripting.readOrganize")
        defaults.set(true, forKey: "scripting.send")
        defer {
            defaults.removeObject(forKey: "scripting.readOrganize")
            defaults.removeObject(forKey: "scripting.send")
        }
        let consent = ScriptingConsent(store: NoScriptingSwitches(), auth: FakeAuth(answer: true))
        XCTAssertFalse(consent.allows(.readOrganize))
        XCTAssertFalse(consent.allows(.send))
        XCTAssertFalse(consent.readOrganize)
        XCTAssertFalse(consent.send)
    }

    func testOpenAlwaysAllowed() {
        let consent = ScriptingConsent(store: NoScriptingSwitches(), auth: FakeAuth(answer: false))
        XCTAssertTrue(consent.allows(.open))
        XCTAssertTrue(NoScriptingSwitches().isOn(.open))
        XCTAssertTrue(NoScriptingSwitches().set(.open, on: false))
        XCTAssertTrue(NoScriptingSwitches().isOn(.open))
    }
}
