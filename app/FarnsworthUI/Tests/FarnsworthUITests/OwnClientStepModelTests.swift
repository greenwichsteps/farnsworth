import XCTest
@testable import FarnsworthUI

/// The client step before Google's page opens (`app/own-client-design.md`).
@MainActor
final class OwnClientStepModelTests: XCTestCase {
    struct Refused: Error, LocalizedError { let text: String; var errorDescription: String? { text } }

    /// Answers as the app's reader does: a file saying `installed` reads, anything else is refused;
    /// fields read when the ID ends as Google's do.
    struct FakeReader: GoogleClientReading {
        var hasBuiltInClient: Bool
        func read(file: Data) throws -> GoogleClientCredentials {
            guard String(decoding: file, as: UTF8.self) == "installed" else { throw Refused(text: "web file") }
            return GoogleClientCredentials(id: "f.apps.googleusercontent.com", secret: "fs")
        }
        func check(id: String, secret: String) throws -> GoogleClientCredentials {
            guard id.hasSuffix(".apps.googleusercontent.com") else { throw Refused(text: "not an id") }
            return GoogleClientCredentials(id: id, secret: secret)
        }
    }

    func testABuildWithOurClientStartsOffAndSignsInThroughOurs() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: true))
        XCTAssertFalse(step.isOn)
        XCTAssertTrue(step.canUseBuiltIn)
        XCTAssertEqual(step.choice(), .builtIn)
    }

    /// The public build has no client of ours: the step is on from the start and cannot be turned off.
    func testABuildWithoutOurClientAlwaysAsksForTheUsersOwn() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: false))
        XCTAssertTrue(step.isOn)
        XCTAssertFalse(step.canUseBuiltIn)
        step.reset()
        XCTAssertTrue(step.isOn, "a new add in the public build still asks")
    }

    func testTheDownloadedFileFillsBothFields() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: true), startOn: true)
        step.load(file: Data("installed".utf8))
        XCTAssertEqual(step.clientID, "f.apps.googleusercontent.com")
        XCTAssertEqual(step.clientSecret, "fs")
        XCTAssertNil(step.problem)
        XCTAssertEqual(step.choice(), .own(GoogleClientCredentials(id: "f.apps.googleusercontent.com", secret: "fs")))
    }

    func testARefusedFileSaysWhyAndKeepsTheFields() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: true), startOn: true)
        step.clientID = "typed.apps.googleusercontent.com"
        step.load(file: Data("web".utf8))
        XCTAssertEqual(step.problem, "web file")
        XCTAssertEqual(step.clientID, "typed.apps.googleusercontent.com")
    }

    /// Bad fields: no client to sign in with, so the caller does not open Google, and the reason shows.
    func testBadFieldsGiveNoChoiceAndSayWhy() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: false))
        step.clientID = "nope"
        XCTAssertNil(step.choice())
        XCTAssertEqual(step.problem, "not an id")
        step.clientID = "ok.apps.googleusercontent.com"; step.clientSecret = "s"
        XCTAssertNotNil(step.choice())
        XCTAssertNil(step.problem, "a good try clears the last problem")
    }

    func testResetClearsTheLastAdd() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: true), startOn: true)
        step.clientID = "x"; step.clientSecret = "y"
        _ = step.choice()
        step.reset()
        XCTAssertFalse(step.isOn)
        XCTAssertEqual(step.clientID, "")
        XCTAssertNil(step.problem)
    }

    // MARK: Google's button waits for the client (founder, 2026-12-11: "shouldnt the sign in with google be greyed
    // out in the run it yourself until the client file, id and secret are filled out")

    func testThroughOursTheButtonIsReadyAtOnce() {
        XCTAssertTrue(OwnClientStepModel(reader: FakeReader(hasBuiltInClient: true)).isReady)
    }

    func testThroughYourOwnItWaitsForBothFields() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: false))
        XCTAssertFalse(step.isReady, "nothing filled in")
        step.clientID = "f.apps.googleusercontent.com"
        XCTAssertFalse(step.isReady, "the ID alone")
        step.clientSecret = "   "
        XCTAssertFalse(step.isReady, "a secret of spaces is not a secret")
        step.clientSecret = "fs"
        XCTAssertTrue(step.isReady)
        step.clientID = ""
        XCTAssertFalse(step.isReady, "the secret alone")
    }

    /// A client file fills both fields, so dropping or choosing one is enough.
    func testAClientFileMakesItReady() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: true), startOn: true)
        XCTAssertFalse(step.isReady)
        step.load(file: Data("installed".utf8))
        XCTAssertTrue(step.isReady)
    }

    /// Filled in is not the same as right: a malformed ID still lets the button be pressed, so the check
    /// on the press can say what is wrong, rather than leaving a grey button with no reason.
    func testAMalformedIDStillLetsTheCheckExplain() {
        let step = OwnClientStepModel(reader: FakeReader(hasBuiltInClient: false))
        step.clientID = "not-an-id"
        step.clientSecret = "fs"
        XCTAssertTrue(step.isReady)
        XCTAssertNil(step.choice())
        XCTAssertEqual(step.problem, "not an id")
    }
}
