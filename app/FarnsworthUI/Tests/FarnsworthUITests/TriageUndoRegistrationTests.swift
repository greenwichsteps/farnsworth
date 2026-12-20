import XCTest
@testable import FarnsworthUI
import MailStore

/// The window's undo manager mirrors the coordinator's single pending record (GRE-414, review I4).
///
/// This lived inside a SwiftUI `.onChange`, where nothing could see it: deleting the clear restored
/// the defect with all 626 tests green. `UndoManager` needs no window, so extracting the decision is
/// all it took to make it assertable.
@MainActor
final class TriageUndoRegistrationTests: XCTestCase {
    /// Counts what the manager actually invoked. See `apply(_:to:target:performing:)` for why the
    /// count is the assertion and `canUndo` is not.
    final class Counter { var runs = 0 }

    private func record(_ name: String) -> TriageUndo {
        TriageUndo(action: .labels([TriageUndo.MessageUndo(accountId: Account.migratedID, messageID: "m1",
                                                            add: ["INBOX"], remove: [])]),
                   name: name)!
    }

    func testASecondActionReplacesTheFirstsRegistrationRatherThanStackingOnIt() {
        let counter = Counter()
        let manager = UndoManager()

        TriageUndoRegistration.apply(record("Archive"), to: manager, target: counter) { $0.runs += 1 }
        TriageUndoRegistration.apply(record("Move to Trash"), to: manager, target: counter) { $0.runs += 1 }
        XCTAssertEqual(manager.undoActionName, "Move to Trash")

        manager.undo()

        XCTAssertEqual(counter.runs, 1,
                       "both registrations were still on the stack, so one ⌘Z reversed two actions")
    }

    func testClearingTheRecordLeavesNothingToInvoke() {
        let counter = Counter()
        let manager = UndoManager()
        TriageUndoRegistration.apply(record("Archive"), to: manager, target: counter) { $0.runs += 1 }

        TriageUndoRegistration.apply(nil, to: manager, target: counter) { $0.runs += 1 }
        manager.undo()

        XCTAssertEqual(counter.runs, 0, "the undo survived the record it was offering")
    }

    /// Scoped to the target, so the compose sheet's typing undo is not swept up with it.
    func testAnotherTargetsUndoSurvives() {
        let counter = Counter()
        let other = Counter()
        let manager = UndoManager()
        manager.registerUndo(withTarget: other) { $0.runs += 1 }

        TriageUndoRegistration.apply(record("Archive"), to: manager, target: counter) { $0.runs += 1 }
        TriageUndoRegistration.apply(nil, to: manager, target: counter) { $0.runs += 1 }
        manager.undo()

        XCTAssertEqual(other.runs, 1, "clearing the triage undo took another target's undo with it")
    }

    /// The production entry point wires the coordinator's own `undo()`, which the three tests above
    /// deliberately do not exercise: they hand in a counter instead.
    func testTheCoordinatorEntryPointRegistersAndNamesTheAction() throws {
        let c = MailboxCoordinator(store: try MailStore())
        let manager = UndoManager()

        TriageUndoRegistration.apply(record("Archive"), to: manager, target: c)

        XCTAssertTrue(manager.canUndo)
        XCTAssertEqual(manager.undoActionName, "Archive")
    }
}
