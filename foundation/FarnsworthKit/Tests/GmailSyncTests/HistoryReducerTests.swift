import XCTest
import GmailAPI
@testable import GmailSync

final class HistoryReducerTests: XCTestCase {
    private func rec(added: [String] = [], deleted: [String] = [],
                     labelChanged: [String] = []) -> GmailHistoryRecord {
        GmailHistoryRecord(
            messagesAdded: added.map { .init(message: .init(id: $0)) },
            messagesDeleted: deleted.map { .init(message: .init(id: $0)) },
            labelsRemoved: labelChanged.map { .init(message: .init(id: $0)) })
    }

    func testReduceAddsAndDeletes() {
        let r = HistoryReducer.reduce([rec(added: ["A", "B"], deleted: []), rec(added: [], deleted: ["A"])])
        XCTAssertEqual(r.added, ["B"])
        XCTAssertEqual(r.deleted, ["A"])
    }

    func testDeleteOfSameBatchAddRemovesFromAdded() {
        // A added then deleted within the window -> not in added, in deleted.
        let r = HistoryReducer.reduce([rec(added: ["A"], deleted: ["A"])])
        XCTAssertFalse(r.added.contains("A"))
        XCTAssertTrue(r.deleted.contains("A"))
    }

    func testLabelChangeSurfacesAsChanged() {
        let (added, deleted, changed) = HistoryReducer.reduce([rec(labelChanged: ["M1"])])
        XCTAssertTrue(added.isEmpty); XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(changed, ["M1"])
    }

    func testDeletedSupersedesChanged() {
        let (_, deleted, changed) = HistoryReducer.reduce([rec(deleted: ["M1"], labelChanged: ["M1"])])
        XCTAssertEqual(deleted, ["M1"])
        XCTAssertTrue(changed.isEmpty)          // a delete supersedes a label change
    }

    func testAddedExcludedFromChanged() {
        let (added, _, changed) = HistoryReducer.reduce([rec(added: ["M1"], labelChanged: ["M1"])])
        XCTAssertEqual(added, ["M1"])
        XCTAssertTrue(changed.isEmpty)          // added re-ingests anyway
    }
}
