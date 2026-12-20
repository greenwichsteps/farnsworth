import XCTest
@testable import FarnsworthUI
import MailStore

/// The typed target (GRE-448 §5.3) and its drag-and-drop string, now scoped to the account it belongs to
/// (GRE-205 bare-id scoping).
final class MailTargetTests: XCTestCase {
    func testAThreadRoundTripsThroughItsDragString() {
        // Fails if the prefix or the decoder changes, which would break drag and drop silently.
        let target = MailTarget.thread("t1")
        XCTAssertEqual(target.transferString, "thread:\(Account.migratedID):t1")
        XCTAssertEqual(MailTarget(transferString: target.transferString), target)
    }

    func testAMessageRoundTripsThroughItsDragString() {
        // Fails if a message decodes as a thread, which would archive a whole conversation on drop.
        let target = MailTarget.message("m1")
        XCTAssertEqual(target.transferString, "message:\(Account.migratedID):m1")
        XCTAssertEqual(MailTarget(transferString: target.transferString), target)
    }

    func testAnythingElseDecodesToNil() {
        // Text dragged in from another app, the bare thread id this payload was before GRE-448, and the
        // two-part payload it was before GRE-205's account, must all make the drop do nothing rather
        // than act on a guessed kind or a guessed account.
        for garbage in ["", "t1", "thread:", "message:", "folder:t1", "Thread:t1",
                        "thread:t1", "message:m1"] {
            XCTAssertNil(MailTarget(transferString: garbage), "decoded \(garbage)")
        }
    }

    func testTheSameIDIsADifferentTargetAsAThreadAndAsAMessage() {
        // Fails if the target were ever reduced to its id for equality.
        // Most threads share their id with one of their messages, which is why the target is typed.
        XCTAssertNotEqual(MailTarget.thread("abc"), MailTarget.message("abc"))
    }
}

/// The account-scoped payload (GRE-205 bare-id scoping §3.1): two accounts sharing a Gmail id are two
/// distinct targets, and the drag string carries both.
final class MailTargetPayloadTests: XCTestCase {
    func testPayloadRoundTripsWithItsAccount() {
        for t in [MailTarget.thread(account: "second", id: "18c2a"), .message(account: "primary", id: "18c2b")] {
            XCTAssertEqual(MailTarget(transferString: t.transferString), t)
        }
        XCTAssertEqual(MailTarget.thread(account: "second", id: "18c2a").transferString, "thread:second:18c2a")
    }

    func testTheOldTwoPartPayloadDecodesToNothing() {
        XCTAssertNil(MailTarget(transferString: "thread:18c2a"))
        XCTAssertNil(MailTarget(transferString: "message:18c2b"))
        XCTAssertNil(MailTarget(transferString: "thread:second:"))
        XCTAssertNil(MailTarget(transferString: "thread::18c2a"))
    }

    func testSameIdInTwoAccountsIsTwoTargets() {
        XCTAssertNotEqual(MailTarget.thread(account: "primary", id: "T"), .thread(account: "second", id: "T"))
    }
}

/// The sidebar's drop decoding (GRE-448 §7.5). Rows drag `MailTarget.transferString`.
final class SidebarDropTests: XCTestCase {
    func testDecodesEachPayloadAndIgnoresWhatItCannotRead() {
        // Fails if the sidebar still treats a bare id, or the pre-GRE-205 two-part payload, as a target:
        // "t1" and "thread:t1" must both come back empty-handed.
        XCTAssertEqual(SidebarDrop.targets(["thread:\(Account.migratedID):t1", "t1", "thread:t1",
                                            "message:\(Account.migratedID):m2", ""]),
                       [.thread("t1"), .message("m2")])
    }

    func testAPayloadFromAnotherAccountKeepsIt() {
        // A drop from a second account's row must not silently fall back to the migrated one.
        XCTAssertEqual(SidebarDrop.targets(["thread:second:t9"]), [.thread(account: "second", id: "t9")])
    }
}
