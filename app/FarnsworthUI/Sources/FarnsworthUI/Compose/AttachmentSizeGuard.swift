import Foundation

/// GRE-293: whether a message would be over Gmail's size limit AS SENT, so the compose window can say
/// so while attaching and Send can refuse up front, instead of a doomed send failing later in the
/// durable outbox.
///
/// **The limit.** Google says 25 MB (support.google.com/mail/answer/6584) and counts it after
/// encoding. Probed live 2026-11-26 (`FarnsworthSyncLive uploadprobe ... send|sendjson`, Workspace
/// account to itself): Gmail answered 200 to every send, delivered files of 19 to 26 MB (messages up to
/// 35.6 MB) and then BOUNCED 28 and 30 MB (38.3 and 41.1 MB) with "Your message was not sent". So the
/// API never refuses an oversized send; only this check stands before a bounce. 35,000,000 bytes of
/// message holds 25 MB of files beside an ordinary text and stays under what was delivered (founder:
/// up it to 25). Personal Gmail was not probed; Google states the same 25 MB for it.
///
/// **One owner.** `estimatedMessageBytes` is the only place the size of a message is worked out;
/// `ComposeModel.attachmentSizeNotice` feeds it, and `ComposeModel.canSend` reads that.
public enum AttachmentSizeGuard {
    /// The whole message as sent, files encoded: room for 25 MB of files (see above).
    public static let gmailLimitBytes = 35_000_000

    /// A part as `MIMEBuilder` writes it: base64 (4 characters for every 3 bytes, padded up), 76
    /// characters a line, CRLF after every line. The last line's CRLF is counted even where it is not
    /// written, which errs toward a larger estimate.
    public static func encodedSize(rawBytes: Int) -> Int {
        guard rawBytes > 0 else { return 0 }
        let chars = 4 * ((rawBytes + 2) / 3)
        return chars + 2 * ((chars + 75) / 76)
    }

    /// A file's part headers and boundary: Content-Type, Content-Disposition and Transfer-Encoding
    /// (about 150 bytes), the boundary line (about 52), plus its name written twice (RFC 2231
    /// percent-encoding can triple a non-ASCII one, so 3 bytes a byte for both is an upper bound).
    static let perFileOverhead = 512
    /// The message's own fixed headers, the alternative/related/mixed wrappers and their boundaries.
    static let perMessageOverhead = 4_096

    /// The estimated size of the message as sent: each file encoded plus its part overhead, the body
    /// (every alternative's raw bytes, encoded), the headers' raw bytes (at most doubled by RFC 2047
    /// encoding and folding), and a fixed allowance. Checked against `MIMEBuilder`'s real output in
    /// `AttachmentSizeGuardTests`: never under it, and within 1% plus 8 KB.
    public static func estimatedMessageBytes(files: [(size: Int, filename: String)], bodyBytes: Int, headerBytes: Int) -> Int {
        let parts = files.reduce(0) { $0 + encodedSize(rawBytes: $1.size) + perFileOverhead + 3 * $1.filename.utf8.count }
        return parts + encodedSize(rawBytes: bodyBytes) + 2 * headerBytes + perMessageOverhead
    }

    public static func exceedsGmailLimit(estimatedBytes: Int) -> Bool { estimatedBytes > gmailLimitBytes }

    /// What the compose window says while the message is over (GRE-293), and what Send says if it is
    /// reached anyway. Nil within the limit. When the files alone would fit and the text takes the message over,
    /// it says that instead (fix round 1): "remove some" files would be advice that may not be needed.
    public static func notice(files: [(size: Int, filename: String)], estimatedBytes: Int) -> String? {
        guard exceedsGmailLimit(estimatedBytes: estimatedBytes) else { return nil }
        let why = "Gmail's limit is 25 MB."
        if !exceedsGmailLimit(estimatedBytes: estimatedMessageBytes(files: files, bodyBytes: 0, headerBytes: 0)) {
            return "With the text, this message is too large to send. \(why) Shorten the text or remove an attachment."
        }
        let fileBytes = files.reduce(0) { $0 + $1.size }
        let total = ByteCountFormatter.string(fromByteCount: Int64(fileBytes), countStyle: .file)
        return "The attachments come to \(total), too large to send. \(why) Remove some to send."
    }
}
