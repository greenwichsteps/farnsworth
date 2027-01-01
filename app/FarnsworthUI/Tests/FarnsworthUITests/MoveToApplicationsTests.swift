import XCTest
@testable import FarnsworthUI

/// "Move Farnsworth to Applications?" (`MoveToApplications`): asked only where the app cannot stay, and what
/// moving does from each place.
final class MoveToApplicationsTests: XCTestCase {
    private let home = "/Users/nell"

    func testItAsksOnlyWhereTheAppCannotStay() {
        func place(_ path: String) -> MoveToApplications.Place? { MoveToApplications.place(bundlePath: path, home: home) }
        XCTAssertEqual(place("/Users/nell/Downloads/Farnsworth.app"), .downloads)
        XCTAssertEqual(place("/Users/nell/Downloads/Farnsworth 2.app"), .downloads)
        XCTAssertEqual(place("/Volumes/Farnsworth/Farnsworth.app"), .diskImage)
        XCTAssertEqual(place("/private/var/folders/x/T/AppTranslocation/1A2B/d/Farnsworth.app"), .translocated)
        // Where it is meant to be, or where someone put it on purpose (development builds included).
        for path in ["/Applications/Farnsworth.app", "/Users/nell/Applications/Farnsworth.app",
                     "/Users/nell/fw-live/Farnsworth.app",
                     "/Users/nell/Library/Developer/Xcode/DerivedData/F-abc/Build/Products/Debug/Farnsworth.app",
                     "/Users/nell/Downloadsx/Farnsworth.app", "/Users/nell/Desktop/Farnsworth.app"] {
            XCTAssertNil(place(path), path)
        }
    }

    /// The disk image is read-only and the user keeps it: copy. Downloads: move, leaving no second copy.
    func testFromTheDiskImageItCopiesAndFromDownloadsItMoves() {
        XCTAssertEqual(MoveToApplications.Place.diskImage.keepsSource, true)
        XCTAssertEqual(MoveToApplications.Place.downloads.keepsSource, false)
        XCTAssertEqual(MoveToApplications.Place.translocated.keepsSource, false)
    }

    func testTheQuestionSaysWhereItIsRunningFromAndWhy() {
        XCTAssertEqual(MoveToApplications.message(for: .downloads),
                       "Farnsworth is running from your Downloads folder. In Applications it can keep itself up to date.")
        XCTAssertEqual(MoveToApplications.message(for: .translocated), MoveToApplications.message(for: .downloads))
        XCTAssertEqual(MoveToApplications.message(for: .diskImage),
                       "Farnsworth is running from its disk image. In Applications it stays after you eject the image and can keep itself up to date.")
    }

    /// The move itself, on real folders: an older copy goes to the Trash, the source goes or stays.
    func testMovingReplacesAnOlderCopyAndMovesOrCopiesTheSource() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("Downloads/Farnsworth.app/Contents")
        let dest = root.appendingPathComponent("Applications/Farnsworth.app")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try "new".write(to: source.appendingPathComponent("v"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: dest.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try "old".write(to: dest.appendingPathComponent("Contents/v"), atomically: true, encoding: .utf8)
        var trashed: [URL] = []
        let app = source.deletingLastPathComponent()

        try MoveToApplications.install(from: app, to: dest, keepSource: false, staging: root.appendingPathComponent("s1"), validate: { _ in }, build: { _ in nil }) { trashed.append($0); try fm.removeItem(at: $0) }
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("Contents/v"), encoding: .utf8), "new")
        // The older copy (set aside first, so a failed check can put it back), then the source.
        XCTAssertEqual(trashed.count, 2)
        XCTAssertEqual(trashed.first?.lastPathComponent, "Farnsworth.app")
        XCTAssertNotEqual(trashed.first, dest)
        XCTAssertEqual(trashed.last, app)
        XCTAssertFalse(fm.fileExists(atPath: app.path), "moved, not copied")

        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try MoveToApplications.install(from: app, to: dest, keepSource: true, staging: root.appendingPathComponent("s2"), validate: { _ in }, build: { _ in nil }) { try fm.removeItem(at: $0) }
        XCTAssertTrue(fm.fileExists(atPath: app.path), "copied from a disk image")
    }

    /// Security review 2026-12-30: the source sits in a folder anything the user runs can write to, and the
    /// moved copy loses its quarantine flag and is launched. So the copy is checked against this app's own
    /// signature BEFORE it goes anywhere: a swapped bundle is never installed, the old copy stays.
    func testACopyThatFailsTheSignatureCheckIsNeverInstalled() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Downloads/Farnsworth.app")
        let dest = root.appendingPathComponent("Applications/Farnsworth.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dest.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try "old".write(to: dest.appendingPathComponent("Contents/v"), atomically: true, encoding: .utf8)
        struct Refused: Error {}
        var checked: [URL] = []
        var trashed: [URL] = []
        XCTAssertThrowsError(try MoveToApplications.install(
            from: app, to: dest, keepSource: false, staging: root.appendingPathComponent("s"),
            validate: { checked.append($0); throw Refused() }, build: { _ in nil }) { trashed.append($0) })
        XCTAssertEqual(checked.map(\.lastPathComponent), ["Farnsworth.app"])
        XCTAssertNotEqual(checked.first?.deletingLastPathComponent(), app.deletingLastPathComponent(),
                          "the staged copy is checked, not the file in Downloads")
        XCTAssertEqual(trashed, [], "nothing replaced or removed")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("Contents/v"), encoding: .utf8), "old")
        XCTAssertTrue(fm.fileExists(atPath: app.path))
    }

    /// The real check: anything not signed as this running app is refused, an unsigned bundle and an app
    /// signed by someone else (Apple's Calculator) alike.
    func testTheSignatureCheckRefusesAnythingNotSignedAsThisApp() throws {
        let fm = FileManager.default
        let fake = fm.temporaryDirectory.appendingPathComponent("fake-\(UUID().uuidString).app")
        defer { try? fm.removeItem(at: fake) }
        try fm.createDirectory(at: fake.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try MoveToApplications.checkSignedByUs(fake))
        XCTAssertThrowsError(try MoveToApplications.checkSignedByUs(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
    }

    private func tree() throws -> (root: URL, app: URL, dest: URL) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
        let app = root.appendingPathComponent("Downloads/Farnsworth.app")
        let dest = root.appendingPathComponent("Applications/Farnsworth.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try "new".write(to: app.appendingPathComponent("Contents/v"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: dest.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try "old".write(to: dest.appendingPathComponent("Contents/v"), atomically: true, encoding: .utf8)
        return (root, app, dest)
    }
    private func contents(_ app: URL) -> String? { try? String(contentsOf: app.appendingPathComponent("Contents/v"), encoding: .utf8) }

    /// The checked copy is checked again where it lands, before anything is trashed or launched; a failure there
    /// takes it out and puts the older copy back.
    func testACopyThatFailsTheCheckInPlaceIsTakenOutAndTheOldCopyRestored() throws {
        let (root, app, dest) = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        struct Refused: Error {}
        var trashed: [URL] = []
        XCTAssertThrowsError(try MoveToApplications.install(
            from: app, to: dest, keepSource: false, staging: root.appendingPathComponent("s"),
            validate: { if $0 == dest { throw Refused() } }, build: { _ in nil }) { trashed.append($0) })
        XCTAssertEqual(contents(dest), "old")
        XCTAssertEqual(trashed, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
    }

    /// A newer build already in Applications is not replaced by an older download.
    func testANewerCopyInApplicationsIsNotReplaced() throws {
        let (root, app, dest) = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try MoveToApplications.install(
            from: app, to: dest, keepSource: false, staging: root.appendingPathComponent("s"),
            validate: { _ in }, build: { $0 == dest ? 9 : 8 }) { _ in }) { error in
            XCTAssertEqual(error as? MoveToApplications.NewerInstalled, MoveToApplications.NewerInstalled())
        }
        XCTAssertEqual(contents(dest), "old")
    }

    /// A source that is a link to some other bundle is refused before anything is checked or moved.
    func testASymlinkedSourceIsRefused() throws {
        let (root, app, dest) = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.appendingPathComponent("Downloads/Linked.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        var checked = 0
        XCTAssertThrowsError(try MoveToApplications.install(
            from: link, to: dest, keepSource: false, staging: root.appendingPathComponent("s"),
            validate: { _ in checked += 1 }, build: { _ in nil }) { _ in })
        XCTAssertEqual(checked, 0)
        XCTAssertEqual(contents(dest), "old")
    }

    /// The requirement is fixed in the app, not read from the running copy's files: Developer ID, our team, our id.
    func testTheRequirementIsOursAndCompiles() throws {
        XCTAssertTrue(MoveToApplications.requirementText.contains("anchor apple generic"))
        XCTAssertTrue(MoveToApplications.requirementText.contains(#"identifier "com.greenwichsteps.farnsworth""#))
        XCTAssertTrue(MoveToApplications.requirementText.contains(#"certificate leaf[subject.OU] = "T8FBT334MV""#))
        var req: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(MoveToApplications.requirementText as CFString, [], &req), errSecSuccess)
    }

    /// A "newer" copy in Applications only blocks the install when it is really ours: one that fails the
    /// signature check is set aside and replaced like any other old copy.
    func testAnUnsignedHigherBuildInApplicationsDoesNotBlockTheInstall() throws {
        let (root, app, dest) = try tree()
        defer { try? FileManager.default.removeItem(at: root) }
        struct Refused: Error {}
        try MoveToApplications.install(
            from: app, to: dest, keepSource: false, staging: root.appendingPathComponent("s"),
            validate: { if self.contents($0) == "old" { throw Refused() } },
            build: { self.contents($0) == "old" ? 99 : 8 }) { try FileManager.default.removeItem(at: $0) }
        XCTAssertEqual(contents(dest), "new")
    }
}
