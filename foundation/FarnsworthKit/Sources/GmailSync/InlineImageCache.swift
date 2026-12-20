import Foundation
import MailStore

/// Keeps the inline-image cache from outliving the mail it belongs to (GRE-465).
///
/// GRE-188 writes each embedded `cid:` image into a cache directory, named by a SHA-256 of message id
/// plus Content-ID, and records the path in `inline_image`. Deleting a message cascades that row away
/// through the foreign key but never touched the file, so the directory only ever grew.
///
/// A sweep rather than a delete-on-cascade, for the reason the issue gives: it is self-healing. Any
/// file that has lost its row goes, whatever removed the row and whether or not the app was running at
/// the time, so a missed delete repairs itself on the next launch instead of leaking forever.
public enum InlineImageCache {
    /// Which files on disk no longer have a row. Pure, so the decision is testable without a
    /// filesystem; the caller does the listing and the deleting.
    ///
    /// Compared by exact path, because `InlineImage.filePath` stores the very string `BodyFetcher`
    /// built the file at. Normalising here would invent a difference between the two sides.
    public static func orphans(filesOnDisk: [URL], knownPaths: Set<String>) -> [URL] {
        filesOnDisk.filter { !knownPaths.contains($0.path) }
    }

    /// Delete every cached image whose row is gone.
    ///
    /// Call at LAUNCH, before any body fetch can start. The sweep reads the table and the directory at
    /// two different moments, so a fetch writing a file in between would look like an orphan and be
    /// deleted out from under itself. At launch there is nothing in flight to race.
    ///
    /// Best-effort throughout: a directory that does not exist yet is not an error (nothing has been
    /// cached), and a file that will not delete is skipped rather than aborting the sweep, since the
    /// next launch will try again.
    @discardableResult
    public static func sweep(directory: URL, store: MailStore) async -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return 0 }
        guard let known = try? await store.inlineImagePaths() else { return 0 }

        var deleted = 0
        for file in orphans(filesOnDisk: files, knownPaths: known) where (try? fm.removeItem(at: file)) != nil {
            deleted += 1
        }
        return deleted
    }
}
