import Foundation

/// The colours Gmail will accept for a label (GRE-217's write half).
///
/// **This is not a palette we chose; it is the only one the API allows.** `users.labels.update`
/// rejects any `backgroundColor` outside Gmail's own set with a 400, so a colour well or a hex field
/// would offer the user something that cannot be saved. The UI shows these swatches for that reason
/// rather than as a stylistic simplification.
///
/// Each entry carries the `textColor` Gmail pairs with the background. That pairing is Gmail's, not
/// ours — `bgColor` is a BACKGROUND colour and the readable foreground for it is a separate value, a
/// distinction this project has already been bitten by (GRE-407: forcing a background to clear a
/// foreground ratio turned orange into brown).
///
/// It lives in `MailStore` rather than `GmailSync` because `FarnsworthUI` links only the MailStore
/// product and needs to draw the swatches. `AddressParser` moved here for exactly the same reason.
public enum LabelPalette {
    public struct Entry: Sendable, Equatable, Identifiable {
        public var id: String { background }
        /// What Gmail stores as the label's `backgroundColor`, and what we draw the chip with.
        public let background: String
        /// The foreground Gmail pairs with it.
        public let text: String
        /// Gmail's own name for the colour in its picker, for the swatch's accessibility label. Not
        /// every entry in Gmail's set is named in its UI; those carry the hex instead.
        public let name: String

        public init(background: String, text: String, name: String) {
            self.background = background
            self.text = text
            self.name = name
        }
    }

    /// Gmail's picker, in its own order: the greys first, then the colours.
    public static let all: [Entry] = [
        Entry(background: "#000000", text: "#ffffff", name: "Black"),
        Entry(background: "#434343", text: "#ffffff", name: "Dark grey"),
        Entry(background: "#666666", text: "#ffffff", name: "Grey"),
        Entry(background: "#999999", text: "#000000", name: "Light grey"),
        Entry(background: "#cccccc", text: "#000000", name: "Pale grey"),
        Entry(background: "#efefef", text: "#000000", name: "Near white"),
        Entry(background: "#ffffff", text: "#000000", name: "White"),
        Entry(background: "#fb4c2f", text: "#ffffff", name: "Red"),
        Entry(background: "#ffad47", text: "#000000", name: "Orange"),
        Entry(background: "#fad165", text: "#000000", name: "Yellow"),
        Entry(background: "#16a766", text: "#ffffff", name: "Green"),
        Entry(background: "#43d692", text: "#000000", name: "Mint"),
        Entry(background: "#4a86e8", text: "#ffffff", name: "Blue"),
        Entry(background: "#a479e2", text: "#ffffff", name: "Lilac"),
        Entry(background: "#f691b3", text: "#000000", name: "Pink"),
        Entry(background: "#8e63ce", text: "#ffffff", name: "Purple"),
        Entry(background: "#3d4592", text: "#ffffff", name: "Indigo"),
        Entry(background: "#285bac", text: "#ffffff", name: "Denim"),
        Entry(background: "#0d3472", text: "#ffffff", name: "Navy"),
        Entry(background: "#076239", text: "#ffffff", name: "Forest"),
        Entry(background: "#83334c", text: "#ffffff", name: "Wine"),
    ]

    /// The entry for a stored `bgColor`, or nil for a label with no colour — and also for a colour
    /// Gmail accepted through some other client but this table does not list.
    ///
    /// Nil rather than a nearest match on purpose. A silent substitution would show one colour and
    /// save a different one, and the user would only find out by looking in Gmail.
    public static func entry(forBackground hex: String?) -> Entry? {
        guard let hex else { return nil }
        let wanted = hex.lowercased()
        return all.first { $0.background == wanted }
    }

    /// Whether Gmail will accept this as a label background.
    public static func accepts(_ hex: String?) -> Bool { entry(forBackground: hex) != nil }
}

/// How prominently a label appears, as Gmail's two independent visibility settings (GRE-217).
///
/// Two settings rather than one, because Gmail really does separate them: a label can be hidden from
/// the sidebar while still marking its messages in the list, and vice versa.
public enum LabelVisibility {
    /// `labelListVisibility`: whether the label appears in the sidebar.
    public enum InLabelList: String, Sendable, CaseIterable, Identifiable {
        case show = "labelShow"
        case showIfUnread = "labelShowIfUnread"
        case hide = "labelHide"

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .show: return "Show"
            case .showIfUnread: return "Show if unread"
            case .hide: return "Hide"
            }
        }
    }

    /// `messageListVisibility`: whether the label is shown on a message in the list.
    public enum InMessageList: String, Sendable, CaseIterable, Identifiable {
        case show = "show"
        case hide = "hide"

        public var id: String { rawValue }
        public var title: String { self == .show ? "Show" : "Hide" }
    }
}
