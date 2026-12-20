import Foundation
import CoreServices
import UniformTypeIdentifiers

/// GRE-576: private staging for a Quick Look preview. One directory per launch (0700) under a base
/// (`NSTemporaryDirectory()` in the app), holding at most one file (0600) at a time. The file name comes
/// from the sender, so it is reduced to a safe last path component before it touches the disk.
final class QuickLookStage: @unchecked Sendable {
    private static let prefix = "farnsworth-quicklook-"
    private let base: URL
    private let directory: URL
    private let lock = NSLock()
    private var current: URL?

    init(base: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)) {
        self.base = base
        self.directory = base.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
    }

    /// Writes `data` as the one staged file, replacing (deleting) the previous one.
    func stage(filename: String, mimeType: String = "", data: Data) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        if let current { try? fm.removeItem(at: current); self.current = nil }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        // Judged on the exact name written (security hook, 2026-11-11): judged before cleaning,
        // "a.html" plus a hidden scalar escaped the rule and was then written as "a.html".
        let written = Self.safeName(Self.previewName(filename: Self.safeName(filename), mimeType: mimeType))
        let url = directory.appendingPathComponent(written, isDirectory: false)
        guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Mark the file as an email attachment so Gatekeeper treats it as downloaded if it is ever
        // opened outside Quick Look. Fails closed: a file we cannot mark is not handed out.
        do { try AttachmentQuarantine.mark(url) } catch { try? fm.removeItem(at: url); throw error }
        current = url
        return url
    }

    /// Deletes the staged file and this launch's directory.
    func cleanup() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: directory)
        current = nil
    }

    /// Deletes the staging directories of earlier launches (a crash skips `cleanup`). Never touches this
    /// launch's directory or anything not named like one.
    func sweepStaleSiblings() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: base.path) else { return }
        for name in names where name.hasPrefix(Self.prefix) && name != directory.lastPathComponent {
            try? fm.removeItem(at: base.appendingPathComponent(name))
        }
    }

    /// The name a preview is staged under (GRE-591). Quick Look's HTML and SVG previewers load remote
    /// stylesheets, images and frames (probed live on the mini, 2026-11-11: an `.html` fetched its
    /// stylesheet, image and iframe, an `.svg` its image and `@import`), which would tell the sender
    /// the attachment was opened, past Farnsworth's image blocking. Those types, and web archives,
    /// are staged with ".txt" added, so Quick Look shows their source and fetches nothing (probed the
    /// same day). Judged by the name's type and by the declared MIME type, either one enough.
    static func previewName(filename: String, mimeType: String) -> String {
        // XML too, which covers XHTML: probed, neither fetched, but showing either as text loses nothing.
        let web: [UTType] = [.html, .svg, .webArchive, .xml]
        let byName = UTType(filenameExtension: (filename as NSString).pathExtension)
        let byMIME = UTType(mimeType: mimeType.lowercased())
        let isWeb = [byName, byMIME].contains { t in t.map { t in web.contains { t.conforms(to: $0) } } ?? false }
        return isWeb ? filename + ".txt" : filename
    }

    static func safeName(_ raw: String) -> String {
        // Control (Cc) and format (Cf) scalars out: NUL, newlines, and bidi overrides such as U+202E
        // that make "fdp.exe" read as "exe.pdf".
        var name = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        }))
        name = (name as NSString).lastPathComponent
        name = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { return "attachment" }
        if name.utf8.count > 120 {
            let ext = (name as NSString).pathExtension
            let keepExt = ext.utf8.count <= 16 && !ext.isEmpty ? "." + ext : ""
            var stem = String(name.dropLast(keepExt.count))
            while (stem + keepExt).utf8.count > 120 { stem.removeLast() }
            name = stem + keepExt
        }
        return name
    }
}

/// Fetches an attachment through the existing seam and stages it for Quick Look.
enum AttachmentPreviewPreparer {
    static func prepare(attachment: ReadingAttachment, accountId: String,
                        fetch: any AttachmentFetching, stage: QuickLookStage,
                        shouldStage: @MainActor @Sendable () -> Bool = { true }) async -> URL? {
        guard let data = await fetch.fetchAttachment(messageID: attachment.messageID, accountId: accountId,
                                                     attachmentID: attachment.id) else { return nil }
        // A newer request or a close ran while fetching: stage nothing, so the file on screen stays.
        guard await shouldStage() else { return nil }
        return try? stage.stage(filename: attachment.filename, mimeType: attachment.mimeType, data: data)
    }
}
