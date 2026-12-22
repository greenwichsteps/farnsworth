import XCTest
@testable import FarnsworthUI

/// Decision 3, second design (2026-12-21): one running copy per mail store, enforced by an exclusive
/// `flock` the kernel drops when the process exits or crashes.
final class InstanceLockTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("instance-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testTheFirstCopyGetsTheLock() {
        guard case .acquired(let lock) = InstanceLock.acquire(in: dir) else { return XCTFail("not acquired") }
        lock.release()
    }

    /// A second holder is refused while the first holds it (flock is per open file, so a second open
    /// in this process stands in for a second copy of the app).
    func testASecondCopyIsRefusedWhileTheFirstRuns() {
        guard case .acquired(let first) = InstanceLock.acquire(in: dir) else { return XCTFail("not acquired") }
        XCTAssertEqual(InstanceLock.acquire(in: dir), .heldElsewhere)
        first.release()
    }

    /// Released (as the kernel does at exit), the next copy gets it: the lock never goes stale.
    func testTheLockComesBackWhenTheFirstCopyEnds() {
        guard case .acquired(let first) = InstanceLock.acquire(in: dir) else { return XCTFail("not acquired") }
        first.release()
        guard case .acquired(let next) = InstanceLock.acquire(in: dir) else { return XCTFail("not reacquired") }
        next.release()
    }

    /// A link planted where the lock goes is not followed, and the launch is told it failed.
    func testALinkInPlaceOfTheLockIsRefused() throws {
        let elsewhere = dir.appendingPathComponent("elsewhere")
        FileManager.default.createFile(atPath: elsewhere.path, contents: Data())
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(InstanceLock.fileName),
                                                   withDestinationURL: elsewhere)
        guard case .failed = InstanceLock.acquire(in: dir) else { return XCTFail("a link must not be followed") }
    }

    func testAFolderThatCannotBeWrittenFails() {
        let missing = dir.appendingPathComponent("no/such/folder")
        guard case .failed = InstanceLock.acquire(in: missing) else { return XCTFail("expected failed") }
    }
}
