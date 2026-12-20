import XCTest
import Security
@testable import FarnsworthScripting

/// Security review H3: the `farnsworth` tool sends its request (a `send` body included) only to a process
/// signed like itself. A same-user process can register Farnsworth's bundle id; it cannot get our team's
/// signature, or, for a build signed for one Mac only, the containing app's own code hash.
final class CommandLineTargetSignatureTests: XCTestCase {
    func testATeamSignedToolRequiresFarnsworthFromTheSameTeam() throws {
        XCTAssertEqual(CommandLineTool.requirementForTarget(teamID: "T8FBT334MV", containingApp: nil),
                       #"identifier "com.greenwichsteps.farnsworth" and anchor apple generic and certificate leaf[subject.OU] = "T8FBT334MV""#)
        var requirement: SecRequirement?
        let text = try XCTUnwrap(CommandLineTool.requirementForTarget(teamID: "T8FBT334MV", containingApp: nil))
        XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess)
    }

    /// Anything that is not a team identifier never reaches the requirement text.
    func testOnlyARealTeamIdentifierIsUsed() {
        for bad: String? in [nil, "", "t8fbt334mv", "T8FBT334M", "T8FBT334MVX", #"T8" or true""#, "T8FBT334M\""] {
            XCTAssertNil(CommandLineTool.requirementForTarget(teamID: bad, containingApp: nil), bad ?? "nil")
        }
    }

    /// No team (a build signed for one Mac only): the target must be the app this tool is inside, exactly
    /// as signed (its designated requirement, for such a build its code hash).
    func testWithoutATeamTheTargetMustBeTheContainingAppItself() throws {
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let text = try XCTUnwrap(CommandLineTool.requirementForTarget(teamID: nil, containingApp: calculator))
        XCTAssertTrue(text.contains(#"identifier "com.apple.calculator""#), text)
        XCTAssertNil(CommandLineTool.requirementForTarget(teamID: nil, containingApp: URL(fileURLWithPath: "/nonexistent/X.app")))
    }

    func testARunningProcessIsCheckedAgainstTheRequirement() throws {
        let me = getpid()
        XCTAssertTrue(CommandLineTool.process(me, satisfies: "always"))
        XCTAssertFalse(CommandLineTool.process(me, satisfies: "never"))
        XCTAssertFalse(CommandLineTool.process(me, satisfies: "not a requirement"))
        let farnsworth = try XCTUnwrap(CommandLineTool.requirementForTarget(teamID: "T8FBT334MV", containingApp: nil))
        XCTAssertFalse(CommandLineTool.process(me, satisfies: farnsworth), "the test runner is not Farnsworth")
        XCTAssertFalse(CommandLineTool.process(-1, satisfies: "always"), "no such process")
    }

    func testTheRefusalSaysWhy() {
        XCTAssertEqual(CommandLineTool.wrongSigner.code.exitCode, 1)
        XCTAssertTrue(CommandLineTool.wrongSigner.message.contains("not signed"), CommandLineTool.wrongSigner.message)
    }
}
