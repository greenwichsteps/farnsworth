import Foundation
import CryptoKit

/// The full-size original of each photo inserted here and sent shrunk (GRE-546 live check, founder
/// 2026-11-03: a reopened draft's photo would not get bigger, because Gmail's copy holds only the
/// shrunk one). Kept on this Mac by Content-ID, so a reopened draft of ours can be resized up again.
///
/// A cache, nothing more (A-001): lose it and the photo is still in the draft, at the size it was
/// saved, and simply cannot be made larger. Swept of anything not touched for `keep`.
enum PhotoOriginals {
    nonisolated(unsafe) static var directory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Farnsworth/PhotoOriginals", isDirectory: true)
    static let keep: TimeInterval = 60 * 24 * 60 * 60

    /// A file name for a Content-ID: hashed, so nothing in the id reaches the path.
    private static func file(for contentID: String) -> URL {
        let digest = SHA256.hash(data: Data(contentID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }

    nonisolated(unsafe) private static var swept = false

    static func save(_ original: Data, for contentID: String) {
        if !swept { swept = true; sweep() }
        let url = file(for: contentID)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? original.write(to: url, options: .atomic)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func sentList(for contentID: String) -> URL { file(for: contentID).appendingPathExtension("sent") }

    /// Records `sent` as a copy this app made FROM the kept original of `contentID` (security review,
    /// 2026-11-03): `load` hands the original only to a draft whose photo is one of these, so a draft
    /// from elsewhere that reuses a Content-ID can never be given someone else's picture.
    static func noteSent(_ sent: Data, for contentID: String) {
        guard FileManager.default.fileExists(atPath: file(for: contentID).path) else { return }
        let line = digest(sent) + "\n"
        let url = sentList(for: contentID)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url, options: .atomic)
        }
    }

    /// The original of `contentID`, only when `sent` (the photo the draft holds) was made from it; and
    /// a touch so the sweep keeps it while drafts still use it.
    static func load(_ contentID: String, matching sent: Data) -> Data? {
        let url = file(for: contentID)
        guard let made = try? String(contentsOf: sentList(for: contentID), encoding: .utf8),
              made.split(separator: "\n").contains(Substring(digest(sent))),
              let data = try? Data(contentsOf: url) else { return nil }
        for touched in [url, sentList(for: contentID)] {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: touched.path)
        }
        return data
    }

    /// The original by id alone, for tests of what was kept.
    static func stored(_ contentID: String) -> Data? { try? Data(contentsOf: file(for: contentID)) }

    /// Removes originals untouched for `keep`. Cheap: one directory listing.
    static func sweep(now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in files {
            let touched = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(touched) > keep { try? fm.removeItem(at: url) }
        }
    }
}

extension InlinePhoto {
    /// A photo the user is putting into the text now: its original is kept when what is sent is not
    /// the original itself, so its size can still go up later.
    static func inserted(data: Data, filename: String) -> InlinePhoto? {
        guard let photo = InlinePhoto(data: data, filename: filename) else { return nil }
        if photo.data != photo.original {
            PhotoOriginals.save(photo.original, for: photo.contentID)
            PhotoOriginals.noteSent(photo.data, for: photo.contentID)
        }
        return photo
    }

    /// `resized(to:)`, recording the new copy as made from the kept original, when there is one.
    func resizedNoting(to newSize: PhotoSize) -> InlinePhoto? {
        guard let photo = resized(to: newSize) else { return nil }
        if photo.data != photo.original { PhotoOriginals.noteSent(photo.data, for: photo.contentID) }
        return photo
    }

    /// The size a photo of this many pixels was sent at: the smallest whose limit it fits.
    static func size(fitting longest: Int) -> PhotoSize {
        PhotoSize.allCases.first { ($0.maxPixels ?? .max) >= longest } ?? .actual
    }

    /// Whether choosing `size` would change this photo: not when the bytes on hand are already
    /// no larger than it (a draft from elsewhere holds only its shrunk copy).
    func canResize(to newSize: PhotoSize) -> Bool {
        guard newSize != size else { return false }
        let longest = max(originalPixelWidth, originalPixelHeight)
        let target = newSize.maxPixels.map { min($0, longest) } ?? longest
        return target != max(pixelWidth, pixelHeight)
    }
}
