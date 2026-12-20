import Foundation

/// Links into Gmail's web client for one message (GRE-476: Open in Gmail, Copy Gmail Link, Send Link
/// to).
enum GmailLink {
    /// `#all/<messageID>`, not `#inbox/<threadID>`.
    ///
    /// Three forms are plausible and this one is chosen deliberately. `#inbox/...` breaks the moment
    /// the conversation is archived, which is most of a Gmail mailbox. `#search/rfc822msgid:...` is
    /// the most portable but needs the RFC 5322 `Message-ID` header, which the sync does not store.
    /// `#all/` addresses the message wherever it currently lives, and the hex id is exactly what we
    /// do store.
    ///
    /// **`u/0` is the account index, and it is the known weak spot.** It means "the first Google
    /// account signed into this browser", so someone signed into several may land in the wrong
    /// mailbox. Gmail also accepts an address in that position, which would be exact, but that syntax
    /// is not something this project has verified and a wrong guess fails silently by opening
    /// somebody else's inbox. `u/0` is certainly valid; if the live check shows it picking the wrong
    /// account, the fix is this one line.
    static func url(messageID: String) -> URL? {
        guard !messageID.isEmpty,
              let id = messageID.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        return URL(string: "https://mail.google.com/mail/u/0/#all/\(id)")
    }
}
