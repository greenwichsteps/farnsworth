import AppKit
import SwiftUI

/// View Raw Source (GRE-476): one message exactly as it arrived.
///
/// A sheet, not a window. The app is deliberately single-window, which is the same constraint that
/// left "Open in Separate Window" out of this menu entirely (founder decision, 2026-09-21).
struct RawSourceSheet: View {
    @Environment(\.palette) private var palette
    @Environment(\.rawSource) private var fetcher
    @Environment(\.dismiss) private var dismiss
    let messageID: String
    /// GRE-205 bare-id scoping: which account this message belongs to, so the fetch is requested
    /// against ITS credentials rather than the migrated account's. Read off `ReadingMessage.accountId`
    /// at the menu (`ConversationView.menuActions`), not looked up here.
    let accountId: String
    // `Phase`, not `State`. Named `State` this compiled on Swift 6.4 and FAILED on 6.3.3 with
    // "enum 'State' cannot be used as an attribute": the nested type shadowed SwiftUI's `@State`
    // property wrapper, so the attribute resolved to this enum. It only ever worked because the
    // machine it was written on had a newer compiler, and CI found it on its first run. The rest of
    // this project already calls this kind of thing a phase (`VacationModel.Phase`, `SessionModel`).
    @State private var phase: Phase = .loading
    @State private var saveError: String?

    /// How much of the message is RENDERED. `format=raw` returns the whole thing including every
    /// attachment base64-encoded inline, and Gmail accepts messages up to 25 MB, so a message with a
    /// 10 MB PDF is ~13.5 MB of text: one non-wrapping, fully-selectable `Text` whose ideal size
    /// TextKit must compute synchronously on the main actor before the sheet can draw. Copy and Save
    /// still get the WHOLE message; only the view is bounded (whole-branch review, finding 4).
    private static let renderLimit = 256 * 1024

    private enum Phase {
        case loading
        case loaded(String)
        case failed(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Raw Source")
                    .font(DSFont.sans(FontSize.base, weight: .semibold))
                    .foregroundStyle(palette.text.color)
                Spacer()
                if case .loaded(let raw) = phase {
                    Button("Copy") { copy(raw) }
                    Button("Save…") { save(raw) }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Space.s3)
            Divider()
            content
        }
        .frame(width: 720, height: 520)
        .task { await load() }
        // Inside a sheet that is already in `isModalPresented`, so it needs no separate entry.
        .alert("Could not save", isPresented: Binding(get: { saveError != nil },
                                                      set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: { Text(saveError ?? "") }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            // Reported, not swallowed. This is an explicit request with a window open waiting for it,
            // so an empty document would read as "this message has no source", which is never true.
            VStack(spacing: Space.s2) {
                Text("Could not load the raw source.")
                    .font(DSFont.sans(FontSize.base))
                    .foregroundStyle(palette.text.color)
                Text(message)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.textMuted.color)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let raw):
            let shown = String(raw.prefix(Self.renderLimit))
            VStack(alignment: .leading, spacing: 0) {
            if shown.count < raw.count {
                Text("Showing the first \(shown.count) of \(raw.count) characters. Copy and Save give you the whole message.")
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(palette.textMuted.color)
                    .padding(.horizontal, Space.s3)
                    .padding(.vertical, Space.s2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            ScrollView([.vertical, .horizontal]) {
                // Monospaced and selectable, with no wrapping: MIME is column-sensitive, and a
                // folded header rewrapped by the viewer is a different document from the one that
                // arrived, which defeats the point of looking at it.
                // Not wrapped: MIME is column-sensitive, and a folded header rewrapped by the viewer
                // is a different document from the one that arrived. What carries that is the scroll
                // view's HORIZONTAL axis, which proposes unlimited width so the text has no reason to
                // wrap; `.fixedSize` states the same intent directly on the Text. Removing the axis
                // is the change that would break it, and it would look like a simplification.
                //
                // Worth knowing before investigating a report of this: a raw message LOOKS wrapped
                // and is not. Real mail folds its own headers and base64 at 76 to 78 characters, so
                // 1,456 of the 1,963 lines in the message that prompted this were already that
                // length when they arrived (founder report 2026-09-22, checked against the saved
                // .eml, and both modifier orders rendered identically).
                Text(shown)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(palette.text.color)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(Space.s3)
            }
            }
        }
    }

    private func load() async {
        do { phase = .loaded(try await fetcher.rawSource(messageID: messageID, accountId: accountId)) }
        catch { phase = .failed(error.localizedDescription) }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// `.eml`, because that is what every mail client and most analysis tools open.
    ///
    /// A failed write is REPORTED. `try?` here swallowed a read-only volume or a full disk into
    /// nothing at all: the panel closed, no file appeared, and the sheet two lines above says
    /// "reported, not swallowed" (whole-branch review, finding 9).
    private func save(_ raw: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(messageID).eml"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try Data(raw.utf8).write(to: url) }
        catch { saveError = error.localizedDescription }
    }
}
