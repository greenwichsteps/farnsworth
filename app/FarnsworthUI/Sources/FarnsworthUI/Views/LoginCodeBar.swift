import SwiftUI

/// "Sign-in code 552019 · Copy" and "Sign-in link from example.com · Open" at the top of an open
/// message (GRE-571). A `NoticeBar`, the family of `SpamBar` and `RemoteImagesBar`. The code is our own text,
/// never the sender's HTML; the link's full host is named in plain text before Open.
struct LoginCodeBar: View {
    @Environment(\.palette) private var palette
    let offer: LoginCode.Offer
    let onCopy: (String) -> Void
    let onOpen: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            if let code = offer.code {
                NoticeBar(systemImage: "key") {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                        // The bars' size, the code one point up so it still reads as the thing to copy
                        // (founder, 2026-11-28: at 16 pt it was too large beside the rest).
                        Text("Sign-in code").font(DSFont.sans(NoticeBar<EmptyView, EmptyView>.textSize))
                            .foregroundStyle(palette.textMuted.color)
                        Text(verbatim: code)
                            .font(.system(size: NoticeBar<EmptyView, EmptyView>.textSize + 1, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.text.color)
                            .textSelection(.enabled)
                    }
                } actions: {
                    Button("Copy") { onCopy(code) }
                        .buttonStyle(NoticeBarButtonStyle())
                        .accessibilityLabel("Copy code \(code)")
                }
            }
            if let link = offer.link, let host = LoginCode.displayHost(link) {
                NoticeBar(systemImage: "link") {
                    NoticeBarText(text: Self.linkCaption(host: host)).lineLimit(2)
                } actions: {
                    Button("Open") { onOpen(link) }
                        .buttonStyle(NoticeBarButtonStyle())
                        .accessibilityLabel(Self.openLabel(host: host))
                        .help(Self.tooltip(link))
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Every place the bar names a host takes `LoginCode.displayHost` (ruling H): ASCII, punycode for an
    /// international name, no control or format characters.
    static func linkCaption(host: String) -> String { "Sign-in link from \(host)" }
    static func openLabel(host: String) -> String { "Open sign-in link from \(host)" }
    static func tooltip(_ link: URL) -> String { LoginCode.displayable(link.absoluteString) }
}
