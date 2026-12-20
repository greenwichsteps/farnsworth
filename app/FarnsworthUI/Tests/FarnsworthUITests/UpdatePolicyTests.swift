import XCTest
@testable import FarnsworthUI

/// Release review 2: our feed offers only builds signed by our team, so a copy someone built themselves
/// (app/BUILDING.md: signed for one Mac only, or by their own team) must never check it.
final class UpdatePolicyTests: XCTestCase {
    func testOurReleaseBuildChecksForUpdates() {
        XCTAssertTrue(UpdatePolicy.isEnabled(isDebugBuild: false, signingTeamID: "T8FBT334MV"))
    }

    func testADebugBuildNeverChecks() {
        XCTAssertFalse(UpdatePolicy.isEnabled(isDebugBuild: true, signingTeamID: "T8FBT334MV"))
    }

    /// A Release build signed for one Mac only (`CODE_SIGN_IDENTITY=-`) has no team.
    func testASelfBuiltReleaseSignedForThisMacOnlyNeverChecks() {
        XCTAssertFalse(UpdatePolicy.isEnabled(isDebugBuild: false, signingTeamID: nil))
        XCTAssertFalse(UpdatePolicy.isEnabled(isDebugBuild: false, signingTeamID: ""))
    }

    /// A Release build signed by someone else's Apple team.
    func testASelfBuiltReleaseSignedByAnotherTeamNeverChecks() {
        XCTAssertFalse(UpdatePolicy.isEnabled(isDebugBuild: false, signingTeamID: "ABCDE12345"))
    }
}
