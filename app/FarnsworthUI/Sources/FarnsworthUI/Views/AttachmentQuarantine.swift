import Foundation
import CoreServices

/// The quarantine mark every received-attachment file Farnsworth writes carries: Quick Look's staging
/// copy (GRE-576) and a file the user saves (GRE-583). It makes Gatekeeper treat the file as downloaded
/// mail when it is opened, with Farnsworth named as the agent. Set per file rather than with
/// `LSFileQuarantineEnabled`, which would mark every file the app writes (the store, caches, logs).
enum AttachmentQuarantine {
    static func mark(_ url: URL) throws {
        var marked = url
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Farnsworth",
                                       kLSQuarantineTypeKey as String: kLSQuarantineTypeEmailAttachment as String]
        try marked.setResourceValues(values)
    }
}

/// Writes a received attachment where the user chose to save it (GRE-583).
enum AttachmentFile {
    /// Fails closed, as the Quick Look stage does: a file that cannot be marked is removed and the save
    /// reported as failed, rather than left on disk looking like any other file.
    static func save(_ data: Data, to url: URL) throws {
        try data.write(to: url)
        do { try AttachmentQuarantine.mark(url) } catch { try? FileManager.default.removeItem(at: url); throw error }
    }
}
