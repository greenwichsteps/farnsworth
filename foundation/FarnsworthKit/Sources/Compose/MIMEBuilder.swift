import Foundation

public struct MIMEBuilder: Sendable {
    private let boundaryProvider: @Sendable () -> String

    public init(boundaryProvider: @escaping @Sendable () -> String = { "farnsworth_" + UUID().uuidString }) {
        self.boundaryProvider = boundaryProvider
    }

    /// A MIME entity: its content headers plus its already-encoded body bytes.
    private struct Entity { var headers: [(String, String)]; var body: Data }

    public func build(_ msg: OutgoingMessage) -> Data {
        let root = contentEntity(msg)
        var headers: [(String, String)] = []
        // First, as every mail client writes it. Encoded as an address list, so a display name with
        // non-ASCII or a comma is quoted and RFC 2047-encoded exactly like a recipient's.
        if let from = msg.from, !from.isEmpty { headers.append(("From", HeaderEncoding.encodeAddressList([from]))) }
        if !msg.to.isEmpty { headers.append(("To", HeaderEncoding.encodeAddressList(msg.to))) }
        if !msg.cc.isEmpty { headers.append(("Cc", HeaderEncoding.encodeAddressList(msg.cc))) }
        if !msg.bcc.isEmpty { headers.append(("Bcc", HeaderEncoding.encodeAddressList(msg.bcc))) }
        headers.append(("Subject", HeaderEncoding.encodedWord(msg.subject)))
        if let irt = msg.inReplyTo { headers.append(("In-Reply-To", HeaderEncoding.sanitize(irt))) }
        if !msg.references.isEmpty {
            headers.append(("References", msg.references.map(HeaderEncoding.sanitize).joined(separator: " ")))
        }
        headers.append(("MIME-Version", "1.0"))
        headers.append(contentsOf: root.headers)

        var data = Data((renderHeaders(headers) + "\r\n\r\n").utf8)
        data.append(root.body)
        return data
    }

    /// Renders `Name: value` lines joined by CRLF (no trailing blank line).
    private func renderHeaders(_ headers: [(String, String)]) -> String {
        headers.map { HeaderEncoding.foldHeaderLine(name: $0.0, value: $0.1) }.joined(separator: "\r\n")
    }

    // MARK: structure

    private func contentEntity(_ msg: OutgoingMessage) -> Entity {
        let bodyEntity: Entity
        if let t = msg.text, let h = msg.html {
            bodyEntity = multipart("alternative", [mimeEntity(t, contentType: "text/plain; charset=utf-8"),
                                                    mimeEntity(h, contentType: "text/html; charset=utf-8")])
        } else if let h = msg.html {
            bodyEntity = mimeEntity(h, contentType: "text/html; charset=utf-8")
        } else {
            bodyEntity = mimeEntity(msg.text ?? "", contentType: "text/plain; charset=utf-8")
        }
        // Photos shown in the text go beside the body that shows them, in `multipart/related` (GRE-546,
        // RFC 2387), so a client resolves each `cid:` to its part; ordinary files then wrap the lot in
        // `multipart/mixed`, as before. mixed[ related[ body, photos ], files ].
        let inline = msg.attachments.filter { $0.contentID != nil }
        let files = msg.attachments.filter { $0.contentID == nil }
        let shown = inline.isEmpty ? bodyEntity : multipart("related", [bodyEntity] + inline.map(inlineEntity))
        if files.isEmpty { return shown }
        return multipart("mixed", [shown] + files.map(attachmentEntity))
    }

    private func inlineEntity(_ a: OutgoingAttachment) -> Entity {
        let mimeType = HeaderEncoding.sanitize(a.mimeType)
        let cid = HeaderEncoding.sanitize(a.contentID ?? "")
        return Entity(headers: [("Content-Type", "\(mimeType); \(HeaderEncoding.rfc2231Param("name", a.filename))"),
                                ("Content-Transfer-Encoding", "base64"),
                                ("Content-Disposition", "inline; \(HeaderEncoding.rfc2231Param("filename", a.filename))"),
                                ("Content-ID", "<\(cid)>"),
                                // Gmail writes it beside the Content-ID; some clients key the part on it.
                                ("X-Attachment-Id", cid)],
                      body: base64Wrapped(a.data))
    }

    private func mimeEntity(_ s: String, contentType: String) -> Entity {
        Entity(headers: [("Content-Type", contentType), ("Content-Transfer-Encoding", "base64")],
               body: base64Wrapped(Data(s.utf8)))
    }

    private func attachmentEntity(_ a: OutgoingAttachment) -> Entity {
        let mimeType = HeaderEncoding.sanitize(a.mimeType)
        let nameParam = HeaderEncoding.rfc2231Param("name", a.filename)
        let fileParam = HeaderEncoding.rfc2231Param("filename", a.filename)
        return Entity(headers: [("Content-Type", "\(mimeType); \(nameParam)"),
                         ("Content-Transfer-Encoding", "base64"),
                         ("Content-Disposition", "attachment; \(fileParam)")],
               body: base64Wrapped(a.data))
    }

    private func multipart(_ subtype: String, _ parts: [Entity]) -> Entity {
        let boundary = boundaryProvider()
        var body = Data()
        for p in parts {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data((renderHeaders(p.headers) + "\r\n\r\n").utf8))
            body.append(p.body)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return Entity(headers: [("Content-Type", "multipart/\(subtype); boundary=\"\(boundary)\"")], body: body)
    }

    private func base64Wrapped(_ data: Data) -> Data {
        Data(data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]).utf8)
    }
}
