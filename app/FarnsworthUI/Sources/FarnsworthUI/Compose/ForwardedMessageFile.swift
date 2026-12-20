import Foundation

/// Naming the `.eml` when a message is forwarded as an attachment (GRE-201 / GRE-476 follow-up).
///
/// Apple Mail names it after the subject, and so does this. Pure, because the interesting part is
/// what happens to a subject that is not a legal file name, and that is worth testing rather than
/// discovering in a save dialog.
public enum ForwardedMessageFile {
    /// `message/rfc822`: the standard type for one email carried inside another. It is what makes a
    /// recipient's client offer to open it as a message rather than as an unknown blob.
    public static let mimeType = "message/rfc822"

    /// At most this many characters of subject, before the extension. HFS+ and APFS allow 255 bytes,
    /// but a 200-character attachment name is unreadable in every client that shows one.
    static let maxLength = 60

    public static func filename(forSubject subject: String) -> String {
        var name = subject.trimmingCharacters(in: .whitespacesAndNewlines)

        // A colon is a path separator to the Finder and a slash is one to everything else. Both are
        // legal in a Subject header, so both arrive here routinely: "Re: lunch" is the common case,
        // not the edge one.
        let illegal = CharacterSet(charactersIn: "/\\:\u{0}")
            .union(.newlines)
            .union(.controlCharacters)
        name = name.components(separatedBy: illegal).joined(separator: " ")
        name = name.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")

        if name.count > maxLength {
            name = String(name.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
        }
        // A message with no subject still needs a file name, and a bare ".eml" is a hidden file on
        // every Unix system, which is the one outcome that would make it look like nothing attached.
        if name.isEmpty { name = "Forwarded Message" }
        return name + ".eml"
    }
}
