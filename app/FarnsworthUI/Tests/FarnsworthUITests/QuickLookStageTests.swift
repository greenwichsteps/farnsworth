import XCTest
import CoreServices
@testable import FarnsworthUI

final class QuickLookStageTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func perms(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
    }

    func testStagesBytesInPrivateDirectory() throws {
        let stage = QuickLookStage(base: base)
        let url = try stage.stage(filename: "report.pdf", data: Data([1, 2, 3]))
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
        XCTAssertEqual(url.lastPathComponent, "report.pdf")
        XCTAssertEqual(try perms(url), 0o600)
        XCTAssertEqual(try perms(url.deletingLastPathComponent()), 0o700)
        XCTAssertTrue(url.path.hasPrefix(base.path))
    }

    func testStagedFileIsQuarantinedAsAnEmailAttachment() throws {
        let url = try QuickLookStage(base: base).stage(filename: "a.exe", data: Data([1]))
        // A fresh URL: the staged one could only echo back values cached on it (GRE-583 found this).
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        let props = try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        XCTAssertEqual(props?[kLSQuarantineAgentNameKey as String] as? String, "Farnsworth")
        XCTAssertEqual(props?[kLSQuarantineTypeKey as String] as? String,
                       kLSQuarantineTypeEmailAttachment as String)
    }

    func testHostileNamesStayInsideTheDirectory() throws {
        let stage = QuickLookStage(base: base)
        for name in ["../../etc/passwd", "/abs/path.txt", ".hidden", "", "a/b/c.txt", "..", "x\0y.txt"] {
            let url = try stage.stage(filename: name, data: Data([9]))
            XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().path,
                           base.path, "escaped for \(name.debugDescription)")
            XCTAssertFalse(url.lastPathComponent.hasPrefix("."))
            XCTAssertFalse(url.lastPathComponent.isEmpty)
        }
    }

    func testLongNameIsCapped() throws {
        let url = try QuickLookStage(base: base).stage(filename: String(repeating: "a", count: 400) + ".pdf",
                                                       data: Data())
        XCTAssertLessThanOrEqual(url.lastPathComponent.utf8.count, 120)
        XCTAssertEqual(url.pathExtension, "pdf")
    }

    func testSecondStageReplacesFirst() throws {
        let stage = QuickLookStage(base: base)
        let first = try stage.stage(filename: "a.txt", data: Data([1]))
        let second = try stage.stage(filename: "b.txt", data: Data([2]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testCleanupRemovesFileAndDirectory() throws {
        let stage = QuickLookStage(base: base)
        let url = try stage.stage(filename: "a.txt", data: Data([1]))
        stage.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: url.deletingLastPathComponent().path))
    }

    func testSweepRemovesOtherLaunchesButNotOwnOrUnrelated() throws {
        let old = QuickLookStage(base: base)
        let oldURL = try old.stage(filename: "old.txt", data: Data([1]))
        let unrelated = base.appendingPathComponent("keep-me")
        try Data([1]).write(to: unrelated)
        let current = QuickLookStage(base: base)
        let cur = try current.stage(filename: "cur.txt", data: Data([2]))
        current.sweepStaleSiblings()
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cur.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }
}

final class AttachmentPreviewPreparerTests: XCTestCase {
    private actor Recorder { var calls: [[String]] = []; func add(_ c: [String]) { calls.append(c) } }
    private struct Fake: AttachmentFetching {
        let data: Data?
        let rec: Recorder
        func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? {
            await rec.add([messageID, accountId, attachmentID]); return data
        }
    }
    private let att = ReadingAttachment(id: "att1", messageID: "m1", filename: "x.png", mimeType: "image/png", size: 3)
    private func makeStage() -> (QuickLookStage, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ql-prep-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return (QuickLookStage(base: base), base)
    }

    func testFetchesWithTheMessagesAccountAndStagesBytes() async throws {
        let (stage, base) = makeStage(); defer { try? FileManager.default.removeItem(at: base) }
        let rec = Recorder()
        let url = await AttachmentPreviewPreparer.prepare(attachment: att, accountId: "acct2",
                                                          fetch: Fake(data: Data([7, 8]), rec: rec), stage: stage)
        let calls = await rec.calls
        XCTAssertEqual(calls, [["m1", "acct2", "att1"]])
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(url)), Data([7, 8]))
        XCTAssertEqual(url?.lastPathComponent, "x.png")
    }

    func testFailedFetchStagesNothing() async throws {
        let (stage, base) = makeStage(); defer { try? FileManager.default.removeItem(at: base) }
        let url = await AttachmentPreviewPreparer.prepare(attachment: att, accountId: "a",
                                                          fetch: Fake(data: nil, rec: Recorder()), stage: stage)
        XCTAssertNil(url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path), [])
    }

    func testAStaleCompletionStagesNothingAndKeepsTheFileOnScreen() async throws {
        let (stage, base) = makeStage(); defer { try? FileManager.default.removeItem(at: base) }
        let b = ReadingAttachment(id: "b", messageID: "m", filename: "b.png", mimeType: "image/png", size: 1)
        let shown = await AttachmentPreviewPreparer.prepare(attachment: b, accountId: "a",
                            fetch: Fake(data: Data([2]), rec: Recorder()), stage: stage)
        let latest = try XCTUnwrap(shown)
        // The older request finishes last and is no longer current.
        let stale = await AttachmentPreviewPreparer.prepare(attachment: att, accountId: "a",
                            fetch: Fake(data: Data([1]), rec: Recorder()), stage: stage, shouldStage: { false })
        XCTAssertNil(stale)
        XCTAssertEqual(try Data(contentsOf: latest), Data([2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: latest.deletingLastPathComponent().path),
                       ["b.png"])
    }
}

/// GRE-591: Quick Look's HTML and SVG previewers fetch remote content, so those are previewed as text.
final class QuickLookPreviewNameTests: XCTestCase {
    func testWebTypesArePreviewedAsText() {
        XCTAssertEqual(QuickLookStage.previewName(filename: "invite.html", mimeType: "text/html"), "invite.html.txt")
        XCTAssertEqual(QuickLookStage.previewName(filename: "page.HTM", mimeType: "application/octet-stream"), "page.HTM.txt")
        XCTAssertEqual(QuickLookStage.previewName(filename: "logo.svg", mimeType: "image/svg+xml"), "logo.svg.txt")
        XCTAssertEqual(QuickLookStage.previewName(filename: "noextension", mimeType: "text/html"), "noextension.txt",
                       "the declared type alone is enough")
        XCTAssertEqual(QuickLookStage.previewName(filename: "saved.webarchive", mimeType: ""), "saved.webarchive.txt")
    }

    func testOtherTypesKeepTheirNames() {
        XCTAssertEqual(QuickLookStage.previewName(filename: "report.pdf", mimeType: "application/pdf"), "report.pdf")
        XCTAssertEqual(QuickLookStage.previewName(filename: "photo.jpg", mimeType: "image/jpeg"), "photo.jpg")
        XCTAssertEqual(QuickLookStage.previewName(filename: "notes.md", mimeType: "text/markdown"), "notes.md")
    }

    /// The rule runs on the name actually written: a hidden scalar cannot hide the type and then be cleaned away.
    func testTheStagedFileIsJudgedAfterCleaning() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let stage = QuickLookStage(base: base)
        defer { stage.cleanup(); try? FileManager.default.removeItem(at: base) }
        for raw in ["a.html\u{200B}", "b.svg\n", "c.ht\u{202E}ml"] {
            let url = try stage.stage(filename: raw, data: Data("<p>x</p>".utf8))
            XCTAssertEqual(url.pathExtension, "txt", "\(raw.debugDescription) was staged as \(url.lastPathComponent)")
        }
        XCTAssertEqual(try stage.stage(filename: "page.xhtml", data: Data()).pathExtension, "txt")
        XCTAssertEqual(try stage.stage(filename: "photo.jpg", mimeType: "image/jpeg", data: Data()).lastPathComponent, "photo.jpg")
    }

    func testTheTextNameSurvivesALongName() {
        let long = String(repeating: "a", count: 200) + ".html"
        XCTAssertTrue(QuickLookStage.safeName(QuickLookStage.previewName(filename: long, mimeType: "")).hasSuffix(".txt"))
    }
}
