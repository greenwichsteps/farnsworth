import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// What kind of file an attachment is, for its icon and its spoken name (GRE-516).
///
/// The filename's extension first, because a sender's MIME type is often a vague
/// `application/octet-stream`; then the MIME type, for a file with no extension; then a generic file.
/// A type the system does not know comes back DYNAMIC (`dyn.…`), which is refused, so an unknown
/// extension shows the generic document rather than a made-up type.
enum FileType {
    static func type(filename: String, mimeType: String?) -> UTType {
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let t = UTType(filenameExtension: ext), !t.isDynamic { return t }
        if let mimeType, let t = UTType(mimeType: mimeType), !t.isDynamic { return t }
        return .data
    }

    /// "PDF document", "Microsoft Excel workbook": the system's own name for the type, for VoiceOver.
    static func spokenName(filename: String, mimeType: String?) -> String {
        type(filename: filename, mimeType: mimeType).localizedDescription ?? "File"
    }

    /// The Finder's icon for the type, which is what Mail and another Mac mail app show.
    @MainActor
    static func icon(filename: String, mimeType: String?) -> NSImage {
        NSWorkspace.shared.icon(for: type(filename: filename, mimeType: mimeType))
    }
}

/// An attachment's file-type icon at chip size, named for VoiceOver by its type.
struct FileTypeIcon: View {
    let filename: String
    let mimeType: String?
    var size: CGFloat = 16

    var body: some View {
        Image(nsImage: FileType.icon(filename: filename, mimeType: mimeType))
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityLabel(FileType.spokenName(filename: filename, mimeType: mimeType))
    }
}
