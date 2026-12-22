import XCTest
@testable import GmailAPI

/// Decision 3, second design (2026-12-21): the keychain items move once from the group every build
/// through 6 could read to a group only builds that check the signed queue are entitled to, so a
/// published older build finds no sign-in and cannot send a row planted in the store.
final class GroupMoveTests: XCTestCase {
    private func stores() -> (old: InMemorySecretStore, new: InMemorySecretStore) {
        (InMemorySecretStore(), InMemorySecretStore())
    }

    func testEveryItemMovesAndTheOldGroupIsEmptied() {
        let (old, new) = stores()
        old.set("tok-a", account: "refresh_token_compose")
        old.set("tok-b", account: "refresh_token_account_b")
        old.set("1", account: "scripting.send")
        let out = Keychain.moveFromRetiredGroup(from: old, to: new)
        XCTAssertEqual(out, .moved(3))
        XCTAssertEqual(new.get("refresh_token_compose"), "tok-a")
        XCTAssertEqual(new.get("refresh_token_account_b"), "tok-b")
        XCTAssertEqual(new.get("scripting.send"), "1")
        XCTAssertEqual(old.accounts(withPrefix: ""), [], "an older build must find nothing")
    }

    /// An item already in the new group is newer than any copy left in the old one.
    func testAnItemAlreadyInTheNewGroupIsNotOverwritten() {
        let (old, new) = stores()
        old.set("stale", account: "refresh_token_compose")
        new.set("current", account: "refresh_token_compose")
        _ = Keychain.moveFromRetiredGroup(from: old, to: new)
        XCTAssertEqual(new.get("refresh_token_compose"), "current")
    }

    /// A copy that does not land keeps every old item: the user's only sign-in is never deleted
    /// before it is proven in the new group.
    func testAFailedCopyDeletesNothing() {
        let (old, new) = stores()
        old.set("tok-a", account: "refresh_token_compose")
        new.failsWrites = true
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .incomplete)
        XCTAssertEqual(old.get("refresh_token_compose"), "tok-a")
    }

    func testAnUnreadableOldGroupIsLeftAlone() {
        let (old, new) = stores()
        old.set("tok-a", account: "refresh_token_compose")
        old.failsReads = true
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .unreadable)
        old.failsReads = false
        XCTAssertEqual(old.get("refresh_token_compose"), "tok-a")
    }

    /// Once moved, the move never imports again: anything an older build writes to the old group
    /// later (someone signing in on it) is deleted, never copied over what the new group holds.
    func testAfterTheMoveTheOldGroupIsOnlyEverEmptied() {
        let (old, new) = stores()
        old.set("tok-a", account: "refresh_token_compose")
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .moved(1))
        new.delete("refresh_token_compose")   // signed out since
        old.set("from-build-6", account: "refresh_token_compose")
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .emptied(1))
        XCTAssertNil(new.get("refresh_token_compose"))
        XCTAssertEqual(old.accounts(withPrefix: ""), [])
    }

    func testNothingToMove() {
        let (old, new) = stores()
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .moved(0))
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .emptied(0))
    }

    /// Security review of 51a7d6ec, 1: a move cut short leaves items in the old group that the next
    /// launch would copy again, so an item deleted from the new group meanwhile (a scripting switch
    /// turned off, an account removed) must leave the old group too, or it comes back.
    func testADeleteInTheNewGroupAlsoReachesTheOldOne() {
        XCTAssertEqual(KeychainStore.shared.deleteGroups,
                       [KeychainStore.sharedAccessGroup, KeychainStore.retiredAccessGroup])
        XCTAssertEqual(KeychainStore.login.deleteGroups, [nil])
    }

    /// Security review of 51a7d6ec, 2: older builds also read the login keychain. Once the new group
    /// holds an item, any login copy of it goes, even one that differs.
    func testAfterTheMoveLoginCopiesOfMovedItemsGo() {
        let (old, new) = stores()
        let login = InMemorySecretStore()
        old.set("tok-a", account: "refresh_token_compose")
        login.set("stale", account: "refresh_token_compose")
        login.set("only-here", account: "refresh_token_account_z")
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new, login: login), .moved(1))
        XCTAssertNil(login.get("refresh_token_compose"))
        XCTAssertEqual(login.get("refresh_token_account_z"), "only-here", "an only copy waits for its own move")
        new.set("tok-z", account: "refresh_token_account_z")
        _ = Keychain.moveFromRetiredGroup(from: old, to: new, login: login)
        XCTAssertNil(login.get("refresh_token_account_z"))
    }

    /// Live check, 2026-12-21: on a locked Mac the old group cannot be listed as a whole (an item
    /// an older build wrote WhenUnlocked seals the search: errSecInteractionNotAllowed), and a move
    /// that did nothing left every account looking signed out. What a locked Mac can read moves now,
    /// so the app and its extension find the sign-ins; nothing is deleted and no marker is set until
    /// a launch can list everything.
    func testALockedMacMovesWhatItCanReadAndDeletesNothing() {
        let (old, new) = stores()
        old.set("tok-a", account: "refresh_token_compose")
        old.set("1", account: "scripting.send")
        old.sealedWhileLocked = ["scripting.send"]
        old.isLocked = true
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .partial(1))
        XCTAssertEqual(new.get("refresh_token_compose"), "tok-a", "the sign-in is usable at once")
        XCTAssertNil(new.get(Keychain.groupMovedMarker), "the move is not finished")
        old.isLocked = false
        XCTAssertEqual(old.get("refresh_token_compose"), "tok-a", "nothing deleted before the move is whole")
        XCTAssertEqual(old.get("scripting.send"), "1")
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .moved(1))
        XCTAssertEqual(new.get("scripting.send"), "1")
        XCTAssertEqual(old.accounts(withPrefix: ""), [])
    }

    /// After the move, a locked launch empties what it can see and leaves the rest for the next.
    func testALockedMacAfterTheMoveEmptiesWhatItCanSee() {
        let (old, new) = stores()
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .moved(0))
        old.set("from-build-6", account: "refresh_token_compose")
        old.set("1", account: "scripting.send")
        old.sealedWhileLocked = ["scripting.send"]
        old.isLocked = true
        XCTAssertEqual(Keychain.moveFromRetiredGroup(from: old, to: new), .emptied(1))
        XCTAssertNil(new.get("refresh_token_compose"), "never imported after the move")
        old.isLocked = false
        XCTAssertEqual(old.accounts(withPrefix: ""), ["scripting.send"])
    }

    /// The two groups must differ, or the move would delete what it just wrote.
    func testTheGroupsDiffer() {
        XCTAssertNotEqual(KeychainStore.sharedAccessGroup, KeychainStore.retiredAccessGroup)
        XCTAssertEqual(KeychainStore.retiredAccessGroup, "T8FBT334MV.com.greenwichsteps.farnsworth.shared")
    }
}
