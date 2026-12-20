import XCTest
@testable import FarnsworthUI

/// The message list's participant column and how it gives way (GRE-475, founder decision 2026-09-21).
final class ParticipantListTests: XCTestCase {
    private func p(_ name: String, _ address: String) -> Person {
        Person(name: name, address: address)
    }

    // MARK: names

    func testTheUsersOwnAddressReadsAsMe() {
        let names = ParticipantList.names([p("Morgan", "morgan@x.com"),
                                           p("Lee Wang", "lee@greystoneco.example"),
                                           p("Riley", "riley@x.com")],
                                          selfAddress: "lee@greystoneco.example")
        XCTAssertEqual(names, ["Morgan", "me", "Riley"])
    }

    /// Addresses are case-insensitive for this comparison, and the store aggregates on the RAW header,
    /// so replying from two spellings of your own address produces two participants. They must read as
    /// one "me", which is what Gmail shows.
    func testTwoSpellingsOfYourOwnAddressCollapseToOneMe() {
        let names = ParticipantList.names([p("Morgan", "morgan@x.com"),
                                           p("Lee Wang", "Lee@Greystoneco.example"),
                                           p("lee", "lee@greystoneco.example")],
                                          selfAddress: "lee@greystoneco.example")
        XCTAssertEqual(names, ["Morgan", "me"])
    }

    /// Nil until the session resolves it (`FarnsworthApp` fetches the profile after sign-in). Until
    /// then the row shows the user's own display name, which is true, rather than mislabelling somebody.
    func testWithNoSelfAddressNobodyIsMe() {
        let people = [p("Morgan", "morgan@x.com"), p("Lee Wang", "lee@greystoneco.example")]
        XCTAssertEqual(ParticipantList.names(people, selfAddress: nil), ["Morgan", "Lee Wang"])
        XCTAssertEqual(ParticipantList.names(people, selfAddress: ""), ["Morgan", "Lee Wang"],
                       "an empty address must not match an empty one")
    }

    /// Deduplication is by ADDRESS. Two people can share a display name, and collapsing them would
    /// hide one of them from the row entirely.
    func testTwoPeopleSharingADisplayNameBothShow() {
        let names = ParticipantList.names([p("Chris", "chris@a.com"), p("Chris", "chris@b.com")],
                                          selfAddress: nil)
        XCTAssertEqual(names, ["Chris", "Chris"])
    }

    // MARK: the ladder

    /// The founder's worked example, and its floor spelled out: `Morgan, …, Draft`.
    func testTheLadderRunsFromEveryoneToFirstParticipantPlusOneMarker() {
        let rungs = ParticipantList.ladder(names: ["Morgan", "me", "Riley"], draftCount: 2)
        XCTAssertEqual(rungs, [
            [.name("Morgan"), .name("me"), .name("Riley"), .draft, .draft],
            [.name("Morgan"), .elision, .name("Riley"), .draft, .draft],
            [.name("Morgan"), .elision, .draft, .draft],
            [.name("Morgan"), .elision, .draft],
        ])
    }

    /// The reason the ladder exists. Tail truncation drops the rightmost thing first, and the marker
    /// is rightmost, so a narrow row would lose the one hint it most needed. Every rung keeps it.
    func testAMarkerSurvivesEveryRung() {
        for names in [["A"], ["A", "B"], ["A", "B", "C"], ["A", "B", "C", "D"]] {
            for drafts in 1...3 {
                for rung in ParticipantList.ladder(names: names, draftCount: drafts) {
                    XCTAssertTrue(rung.contains(.draft),
                                  "a rung of \(names.count) names and \(drafts) drafts lost the marker")
                }
            }
        }
    }

    /// Names give way BEFORE markers: no rung sheds a marker while it still has more than one name to
    /// shed. Fails if the two concessions are ever reordered.
    func testNamesGiveWayBeforeMarkers() {
        let rungs = ParticipantList.ladder(names: ["A", "B", "C"], draftCount: 3)
        let firstCollapsed = rungs.firstIndex { $0.filter { $0 == .draft }.count == 1 }
        let namesThen = rungs[try! XCTUnwrap(firstCollapsed)].filter { if case .name = $0 { return true }; return false }
        XCTAssertEqual(namesThen.count, 1, "markers collapsed while names were still there to give")
    }

    func testOneMarkerNeverCollapsesFurther() {
        let rungs = ParticipantList.ladder(names: ["A", "B", "C"], draftCount: 1)
        XCTAssertEqual(rungs.map { $0.filter { $0 == .draft }.count }, [1, 1, 1],
                       "there is nothing to collapse, so no rung is spent on it")
    }

    /// A rung identical to the one above it buys nothing and would waste one of the view's four slots.
    func testARowWithNothingToGiveHasOneRung() {
        XCTAssertEqual(ParticipantList.ladder(names: ["Morgan"], draftCount: 0),
                       [[.name("Morgan")]])
        XCTAssertEqual(ParticipantList.ladder(names: ["Morgan"], draftCount: 1),
                       [[.name("Morgan"), .draft]])
    }

    func testAThreadWithNoDraftsHasNoMarkers() {
        for rung in ParticipantList.ladder(names: ["A", "B", "C"], draftCount: 0) {
            XCTAssertFalse(rung.contains(.draft))
        }
    }

    /// Guards the view, which indexes `rungs[0]` and `rungs[rungs.count - 1]` directly.
    func testTheLadderIsNeverEmpty() {
        XCTAssertFalse(ParticipantList.ladder(names: [], draftCount: 0).isEmpty)
        XCTAssertFalse(ParticipantList.ladder(names: [], draftCount: 2).isEmpty)
    }
}
