import XCTest
@testable import FarnsworthUI

@MainActor
final class ServiceChoicesTests: XCTestCase {
    final class FakeAccess: MacContactsAccess, @unchecked Sendable {
        var current: MacContactsStatus; let answer: Bool; var requests = 0
        init(_ s: MacContactsStatus, answer: Bool) { current = s; self.answer = answer }
        func status() -> MacContactsStatus { current }
        func request() async -> Bool { requests += 1; current = answer ? .authorized : .denied; return answer }
    }

    private func defaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "ServiceChoicesTests-\(UUID().uuidString)")!
        return d
    }

    func testMacContactsIsOffUntilTurnedOn() {
        let s = MacContactsSetting(access: FakeAccess(.notDetermined, answer: true), defaults: defaults())
        XCTAssertFalse(s.isOn)
    }

    func testTurningOnAsksMacOSAndStaysOnWhenAllowed() async {
        let access = FakeAccess(.notDetermined, answer: true)
        let d = defaults()
        let s = MacContactsSetting(access: access, defaults: d)
        await s.setOn(true)
        XCTAssertTrue(s.isOn); XCTAssertNil(s.note); XCTAssertEqual(access.requests, 1)
        XCTAssertTrue(MacContactsSetting(access: access, defaults: d).isOn, "remembered")
    }

    func testRefusedStaysOffWithANote() async {
        let s = MacContactsSetting(access: FakeAccess(.notDetermined, answer: false), defaults: defaults())
        await s.setOn(true)
        XCTAssertFalse(s.isOn)
        XCTAssertEqual(s.note, "Allow Farnsworth in System Settings > Privacy & Security > Contacts.")
    }

    func testAlreadyDeniedDoesNotAskAgain() async {
        let access = FakeAccess(.denied, answer: true)
        let s = MacContactsSetting(access: access, defaults: defaults())
        await s.setOn(true)
        XCTAssertEqual(access.requests, 0, "macOS asks only once; after that only System Settings can change it")
        XCTAssertFalse(s.isOn)
    }

    func testOnButRevokedInSystemSettingsReadsAsOff() {
        let d = defaults(); d.set(true, forKey: MacContactsSetting.key)
        XCTAssertFalse(MacContactsSetting(access: FakeAccess(.denied, answer: false), defaults: d).isOn)
    }
}
