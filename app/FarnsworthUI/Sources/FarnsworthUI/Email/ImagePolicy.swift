/// Whether one message may load remote images (GRE-188 §6.2), decided per message (§7.1) and passed to the
/// web view. Embedded images, `data:` URIs including the `cid:` parts rewritten to them, show under both.
public enum ImagePolicy: Sendable {
    case embeddedOnly
    case remoteAllowed
}
