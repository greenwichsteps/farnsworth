import Foundation
import UniformTypeIdentifiers

/// A file the user attached in the compose window, held in memory until send. FarnsworthUI stays
/// `MailStore`-only, so it cannot name the foundation's `OutgoingAttachment`; the app-target
/// `LiveCompose` maps this across the seam. `id` gives the chips `ForEach` a stable identity and
/// lets `ComposeModel.removeAttachment(id:)` target one chip.
public struct ComposeAttachment: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let filename: String
    public let mimeType: String
    public let data: Data
    /// Set for a photo shown inside the text (GRE-546), which the HTML names as `cid:<contentID>`.
    /// Never in `ComposeModel.attachments`: those are built from the text at each write
    /// (`RichTextHTML.inlineImages`), so the chips below the message are always ordinary files.
    public let contentID: String?
    /// The app's own copy of a large attached file, which `data` maps (GRE-293 fix round 1); nil for
    /// everything else. `ComposeModel` deletes it when the file is removed, the window closes or the
    /// send is committed. Deleting it is safe while `data` is still in use: a mapping keeps the bytes
    /// of a file whose name is gone.
    public let stagedCopy: URL?
    public init(id: UUID = UUID(), filename: String, mimeType: String, data: Data, contentID: String? = nil,
                stagedCopy: URL? = nil) {
        self.id = id; self.filename = filename; self.mimeType = mimeType; self.data = data; self.contentID = contentID
        self.stagedCopy = stagedCopy
    }
}

extension ComposeAttachment {
    /// Files from this size up are copied and mapped rather than read (GRE-293).
    static let mapFromBytes = 1 << 20

    /// A file the user attached (the picker or a drop), or nil when it is not a readable file.
    ///
    /// FILE urls only. `URL`'s `Transferable` conformance accepts `public.url`, so dragging a hyperlink
    /// out of a browser delivers an https: URL, and `Data(contentsOf:)` on one is a blocking,
    /// un-timed-out download on the main actor that then attaches the response body (review I4). A
    /// directory throws, so it falls out too.
    ///
    /// A file of a megabyte or more is COPIED into `staging` (the window's own folder) and the copy is
    /// MAPPED (GRE-293), not read: a window holding a 20 MB video no longer holds 20 MB of the app's
    /// memory for as long as it is open. The copy, not the user's file, because a mapping of the
    /// user's file would last the window's whole life and be read by every autosave: a file shortened
    /// in place, an unplugged drive or a dropped network share could then crash the app with every
    /// open compose's unsaved work, and Finder could not eject the disk (fix round 1). `copyItem` is a
    /// clone on the same APFS volume and a disk-to-disk copy otherwise; neither goes through memory.
    /// Smaller files are read whole, as before.
    static func reading(fileAt given: URL, stagingIn staging: URL) -> ComposeAttachment? {
        guard given.isFileURL else { return nil }
        // A symbolic link is read as the file it names, and attached under its own name.
        let url = given.resolvingSymlinksInPath()
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true else { return nil }
        let mime = UTType(filenameExtension: given.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        guard (values?.fileSize ?? 0) >= mapFromBytes else {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return ComposeAttachment(filename: given.lastPathComponent, mimeType: mime, data: data)
        }
        // A folder per file, so two files of the same name never collide and removing one is one call.
        let folder = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let copy = folder.appendingPathComponent(given.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
            let data = try Data(contentsOf: copy, options: .alwaysMapped)
            return ComposeAttachment(filename: given.lastPathComponent, mimeType: mime, data: data, stagedCopy: copy)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    /// Deletes this file's copy, if it has one. Its folder holds nothing else.
    func deleteStagedCopy() {
        guard let stagedCopy else { return }
        try? FileManager.default.removeItem(at: stagedCopy.deletingLastPathComponent())
    }
}

/// Where compose windows keep their copies of large attached files (GRE-293 fix round 1): a folder
/// per window under the app's temporary directory, which macOS also clears on its own.
enum AttachmentStaging {
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ComposeAttachments", isDirectory: true)
    }
}
