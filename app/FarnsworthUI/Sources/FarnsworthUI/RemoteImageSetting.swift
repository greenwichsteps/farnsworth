/// Settings > General > Load remote images (GRE-188 §7.4): ask per message, or always load.
///
/// Presentation state on this Mac, A-001-clean like the threading preference. Mail in Spam never
/// auto-loads, whatever this says (§7.1).
public enum RemoteImageSetting: String, CaseIterable, Identifiable, Sendable {
    case ask, always

    /// The `@AppStorage` key. Renaming it would silently reset every user's choice, so a test pins it.
    public static let storageKey = "loadRemoteImages"

    /// Blocked by default, with a one-click load (founder decision, spec §2).
    public static let defaultValue = RemoteImageSetting.ask

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: return "Ask"
        case .always: return "Always"
        }
    }
}
