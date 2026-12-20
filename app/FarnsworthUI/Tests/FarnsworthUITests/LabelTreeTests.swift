import XCTest
@testable import FarnsworthUI
import MailStore

/// Nested labels as Gmail's sidebar draws them (founder, 2026-11-24: "just build it like gmail").
/// Gmail nests by "/" in the name: "Travel/2026 Lisbon" sits under "Travel", shown as "2026 Lisbon".
final class LabelTreeTests: XCTestCase {
    private func label(_ name: String, _ account: String = "a", id: String? = nil, suffix: String? = nil) -> UserLabel {
        UserLabel(account: account, labelID: id ?? "L_\(account)_\(name)", name: name, accountSuffix: suffix)
    }

    /// (depth, title) in drawing order, the shape a reader of the sidebar sees.
    private func outline(_ nodes: [LabelNode], depth: Int = 0) -> [String] {
        nodes.flatMap { ["\(String(repeating: "  ", count: depth))\($0.title)"] + outline($0.children, depth: depth + 1) }
    }

    func testAChildSitsUnderItsParentUnderItsLastPart() {
        let tree = LabelTree.build([label("Travel"), label("Travel/2026 Lisbon"), label("Work")])
        XCTAssertEqual(outline(tree), ["Travel", "  2026 Lisbon", "Work"])
    }

    func testNestingGoesAsDeepAsTheNames() {
        let tree = LabelTree.build([label("A"), label("A/B"), label("A/B/C")])
        XCTAssertEqual(outline(tree), ["A", "  B", "    C"])
    }

    /// Siblings sort by what is SHOWN, so "Travel 2" does not land between "Travel" and its children,
    /// which a sort on the full name puts there (" " sorts before "/").
    func testSiblingsSortByTheirOwnNameAndChildrenStayWithTheirParent() {
        let tree = LabelTree.build([label("Travel 2"), label("Travel/b"), label("travel/A"), label("Travel")])
        XCTAssertEqual(outline(tree), ["Travel", "  A", "  b", "Travel 2"])
    }

    /// Gmail matches label names case-insensitively, so "travel/x" belongs to "Travel".
    func testTheParentIsFoundWhateverItsCase() {
        let tree = LabelTree.build([label("Travel"), label("travel/Lisbon")])
        XCTAssertEqual(outline(tree), ["Travel", "  Lisbon"])
    }

    /// A child whose parent label does not exist (made through the API, or the parent deleted) keeps
    /// its full name at the top, so it is never hidden and never misread as something else.
    func testAChildWithNoParentLabelShowsItsFullNameAtTheTop() {
        let tree = LabelTree.build([label("Archive/2019"), label("Work")])
        XCTAssertEqual(outline(tree), ["Archive/2019", "Work"])
    }

    /// With a missing middle level, the child goes under the nearest label that does exist, titled
    /// with the rest of its path.
    func testAMissingMiddleLevelHangsTheChildOffTheNearestAncestor() {
        let tree = LabelTree.build([label("A"), label("A/B/C")])
        XCTAssertEqual(outline(tree), ["A", "  B/C"])
    }

    /// Each account's tree is its own: B's "Travel/Lisbon" never hangs under A's "Travel".
    func testAChildOnlyNestsUnderItsOwnAccountsParent() {
        let tree = LabelTree.build([
            label("Travel", "a", suffix: "a@example.com"), label("Travel", "b", suffix: "b@example.com"),
            label("Travel/Lisbon", "b"),
        ])
        XCTAssertEqual(outline(tree), ["Travel (a@example.com)", "Travel (b@example.com)", "  Lisbon"])
        XCTAssertEqual(tree[1].children.first?.label.account, "b")
    }

    /// Same name in two accounts: the order the input gives (account order), as the flat list had it.
    func testSameNamedSiblingsKeepTheInputOrder() {
        let tree = LabelTree.build([label("Bills", "b", suffix: "b@x"), label("Bills", "a", suffix: "a@x")])
        XCTAssertEqual(tree.map(\.label.account), ["b", "a"])
    }

    /// The flat order every other surface uses (Go menu numbering, Move to) must be the order drawn.
    func testFlattenedIsTheDrawingOrder() {
        let tree = LabelTree.build([label("Work"), label("Travel/Lisbon"), label("Travel")])
        XCTAssertEqual(LabelTree.flattened(tree).map(\.name), ["Travel", "Travel/Lisbon", "Work"])
    }

    func testDescendantsOfALabelAreItsSubtreeOnly() {
        let tree = LabelTree.build([label("A"), label("A/B"), label("A/B/C"), label("AB"), label("Z")])
        let a = tree.first { $0.label.name == "A" }!
        XCTAssertEqual(a.descendants.map(\.name), ["A/B", "A/B/C"])
    }
}
