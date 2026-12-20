import XCTest
@testable import FarnsworthUI

/// GRE-552: the new-mail sound setting.
final class NewMailSoundTests: XCTestCase {
    func testTheDefaultIsTheMacOSSound() {
        XCTAssertEqual(NewMailSound.choice(nil), .systemDefault, "never set: what it always was")
        XCTAssertEqual(NewMailSound.choice(NewMailSound.defaultValue), .systemDefault)
    }

    func testAStoredSoundIsThatSound() {
        XCTAssertEqual(NewMailSound.choice("Glass"), .named("Glass"))
        XCTAssertEqual(NewMailSound.choice("none"), .none)
    }

    /// A value it does not know is the default sound, never silence: a missed email is worse.
    func testAnUnknownValueIsTheDefaultNotSilence() {
        XCTAssertEqual(NewMailSound.choice("Gone"), .systemDefault)
    }

    func testEveryStandardSoundIsOnThisMac() {
        for name in NewMailSound.named {
            XCTAssertTrue(FileManager.default.fileExists(atPath: "/System/Library/Sounds/\(name).aiff"), name)
        }
        XCTAssertEqual(NewMailSound.options.prefix(2), ["none", "default"])
        XCTAssertEqual(NewMailSound.title("default"), "macOS Default")
    }
}
