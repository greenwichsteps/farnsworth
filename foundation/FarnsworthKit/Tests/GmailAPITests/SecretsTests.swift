import XCTest
@testable import GmailAPI

/// Where our Google client's values come from (`Secrets`): the source holds none, so a public checkout
/// builds as it is and signs in through personal Google Cloud projects only.
final class SecretsTests: XCTestCase {
    func testTheInfoPlistWins() {
        XCTAssertEqual(Secrets.value(plist: "K", environment: "E", info: ["K": "plist"], env: ["E": "env"]), "plist")
    }

    /// Xcode writes "" for an unset build setting (no Secrets.xcconfig); a plist not processed by Xcode
    /// would still read "$(…)". Neither is a value.
    func testAnEmptyOrUnexpandedPlistValueFallsThroughToTheEnvironment() {
        XCTAssertEqual(Secrets.value(plist: "K", environment: "E", info: ["K": ""], env: ["E": "env"]), "env")
        XCTAssertEqual(Secrets.value(plist: "K", environment: "E", info: ["K": "$(X)"], env: ["E": "env"]), "env")
        XCTAssertEqual(Secrets.value(plist: "K", environment: "E", info: nil, env: ["E": "env"]), "env")
    }

    func testWithNeitherThereIsNoClientOfOurs() {
        let id = Secrets.value(plist: "K", environment: "E", info: [:], env: [:])
        XCTAssertEqual(id, "")
        XCTAssertFalse(OAuthClient.isReal(id: id, secret: ""))
    }
}
