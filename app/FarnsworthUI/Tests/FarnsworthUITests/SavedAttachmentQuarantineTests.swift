import XCTest
import Darwin
import CoreServices
@testable import FarnsworthUI

/// GRE-583: a received attachment the user saves is marked as downloaded mail, the same mark Quick
/// Look's staging copies carry (GRE-576), so Gatekeeper checks it when it is opened.
///
/// Two layers, both checked. `getxattr` proves the `com.apple.quarantine` attribute is on the file.
/// The agent is NOT read from the attribute's third field: LaunchServices fills that from the writing
/// process's bundle name (empty under xctest, measured 2026-11-10) and records the agent we pass in its
/// quarantine events database, keyed by the attribute's UUID. So the agent is read back through a FRESH
/// URL (a URL caches the values set on it, which would make the read vacuous), which consults that
/// database, the same source Gatekeeper's "downloaded by" prompt uses.
final class SavedAttachmentQuarantineTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("save-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func quarantine(_ url: URL) -> String? {
        let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, "com.apple.quarantine", &buffer, size, 0, 0) == size else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }

    func testASavedAttachmentIsQuarantinedWithFarnsworthAsTheAgent() throws {
        let url = dir.appendingPathComponent("invoice.pdf")
        try AttachmentFile.save(Data([1, 2, 3]), to: url)

        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
        let mark = try XCTUnwrap(quarantine(url), "a saved attachment carries no quarantine attribute")
        // "flags;hex time;agent;event uuid"
        let event = String(mark.split(separator: ";", omittingEmptySubsequences: false).last ?? "")
        XCTAssertNotNil(UUID(uuidString: event), "the attribute names no quarantine event: \(mark)")

        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        let props = try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertEqual(props?[kLSQuarantineAgentNameKey as String] as? String, "Farnsworth")
        XCTAssertEqual(props?[kLSQuarantineTypeKey as String] as? String,
                       kLSQuarantineTypeEmailAttachment as String)
    }

    /// Saving over a file the user chose to replace marks the new bytes too.
    func testSavingOverAnExistingFileStillMarksIt() throws {
        let url = dir.appendingPathComponent("a.zip")
        try Data([9]).write(to: url)
        XCTAssertNil(quarantine(url), "sanity: the fixture starts unmarked")

        try AttachmentFile.save(Data([1]), to: url)

        XCTAssertNotNil(quarantine(url))
    }
}
