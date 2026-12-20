import SwiftUI
import AppKit

/// GRE-291: the received-attachment strip under an expanded message. One chip per attachment; the
/// bytes are fetched on demand via the injected `AttachmentFetching` seam (never held in the store),
/// then handed to an NSSavePanel. In tests/previews the seam is `NoAttachmentFetch` (returns nil), so
/// a tap is a harmless no-op.
struct AttachmentList: View {
    let attachments: [ReadingAttachment]
    /// The owning message's account (GRE-205, Task 6), read off `ReadingMessage.accountId` by the
    /// caller: every attachment in the strip belongs to the one message it was built from.
    let accountId: String
    /// Reports the download-failed alert going up and down, so it can join `isModalPresented`
    /// (GRE-443). The chip is several levels below anything holding the coordinator.
    let onModalChange: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            ForEach(attachments) { AttachmentChip(attachment: $0, accountId: accountId, onModalChange: onModalChange) }
        }
        .padding(.top, Space.s2)
    }
}

private struct AttachmentChip: View {
    @Environment(\.palette) private var palette
    @Environment(\.attachmentFetch) private var attachmentFetch
    let attachment: ReadingAttachment
    let accountId: String
    let onModalChange: (Bool) -> Void
    @State private var windowBox = WindowBox()
    @State private var isDownloading = false
    /// A Quick Look fetch is running (GRE-576 follow-up): the chip says so in place of its size.
    @State private var isLoadingPreview = false
    @State private var errorMessage: String?
    @State private var errorTitle = "Download failed"

    private var sizeText: String? {
        attachment.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
    }

    private func download() {
        guard !isDownloading else { return }
        isDownloading = true
        Task {
            defer { isDownloading = false }
            // Surface a failure on this explicit user action rather than swallowing it; a plain
            // cancel of the save panel stays silent.
            guard let data = await attachmentFetch.fetchAttachment(messageID: attachment.messageID,
                                                                   accountId: accountId,
                                                                   attachmentID: attachment.id) else {
                errorTitle = "Download failed"
                errorMessage = "Couldn't download \(attachment.filename)."
                return
            }
            if AttachmentSaver.save(filename: attachment.filename, data: data) == .failed {
                errorTitle = "Download failed"
                errorMessage = "Couldn't save \(attachment.filename)."
            }
        }
    }

    /// GRE-576: Quick Look. Space on the focused chip, or the context menu. The bytes go to a private
    /// staging file and only the system Quick Look panel opens them.
    private func quickLook() {
        guard !isDownloading else { return }
        isDownloading = true
        Task {
            defer { isDownloading = false }
            let shown = await PreviewLoading.run(setLoading: { isLoadingPreview = $0 }) {
                await QuickLookPresenter.shared.toggle(attachment: attachment, accountId: accountId,
                                                       fetch: attachmentFetch, window: windowBox.window)
            }
            if !shown {
                errorTitle = "Couldn't preview this attachment"
                errorMessage = "Couldn't download \(attachment.filename)."
            }
        }
    }

    var body: some View {
        chip
            .background(WindowCapture(box: windowBox))
            .contentShape(Rectangle())
            .onTapGesture { download() }
            // Space-preview needs keyboard focus on the chip, which exists only with Full Keyboard
            // Access on (Keyboard navigation is off by default, so default-settings users preview
            // through the context menu). A mouse click saves and does not leave the chip focused, so
            // Gmail keys and Space-to-scroll keep working after it.
            .focusable(interactions: .activate)
            .onKeyPress(.space) { quickLook(); return .handled }
            .contextMenu {
                Button("Quick Look") { quickLook() }
                Button("Save As…") { download() }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) { download() }
            .accessibilityHint("Saves the file. Quick Look is in the actions menu.")
            .accessibilityAction(named: "Quick Look") { quickLook() }
            .disabled(isDownloading)
            .help("Click to save \(attachment.filename). Right-click for Quick Look.")
            .alert(errorTitle,
                   isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onChange(of: errorMessage != nil) { _, presented in onModalChange(presented) }
    }

    private var chip: some View {
        Group {
            HStack(spacing: Space.s2) {
                // The file's own type icon (GRE-516), the download arrow while it downloads.
                if isDownloading {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(palette.textMuted.color)
                        .frame(width: 16, height: 16)
                } else {
                    FileTypeIcon(filename: attachment.filename, mimeType: attachment.mimeType)
                }
                Text(attachment.filename)
                    .font(DSFont.sans(FontSize.sm, weight: .medium))
                    .foregroundStyle(palette.text.color)
                    .lineLimit(1)
                if let detail = PreviewLoading.detail(size: sizeText, loading: isLoadingPreview) {
                    Text(detail)
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(palette.textMuted.color)
                        .lineLimit(1)
                }
                Spacer(minLength: Space.s2)
                Image(systemName: "arrow.down.to.line")
                    .foregroundStyle(palette.textMuted.color)
            }
            .padding(.horizontal, Space.s3)
            .padding(.vertical, Space.s2)
            .background(RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(palette.surfaceRaised.color)
                    .overlay(RoundedRectangle(cornerRadius: Radius.sm).stroke(palette.border.color, lineWidth: 1)))
            .contentShape(Rectangle())
        }
    }
}

/// "Loading preview…" on the chip while Quick Look fetches an attachment that is not downloaded yet
/// (GRE-576 follow-up): it took ~8 s with only the icon changing. On from the request until `toggle`
/// returns, which is when the panel has opened or the fetch has failed (its alert follows).
@MainActor
enum PreviewLoading {
    static func run(setLoading: (Bool) -> Void, _ work: () async -> Bool) async -> Bool {
        setLoading(true)
        let shown = await work()
        setLoading(false)
        return shown
    }

    /// What the chip shows after the name: the loading line in place of the size while loading.
    static func detail(size: String?, loading: Bool) -> String? {
        loading ? "Loading preview…" : size
    }
}

@MainActor
private enum AttachmentSaver {
    enum Outcome { case saved, cancelled, failed }
    static func save(filename: String, data: Data) -> Outcome {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return .cancelled }
        // Quarantined like a Quick Look copy (GRE-583): the bytes came from a stranger's email.
        do { try AttachmentFile.save(data, to: url); return .saved }
        catch { return .failed }
    }
}

/// The chip's window, for making it key before a preview (Quick Look's panel goes to the key window).
final class WindowBox { weak var window: NSWindow? }

struct WindowCapture: NSViewRepresentable {
    let box: WindowBox
    func makeNSView(context: Context) -> NSView { Capture(box: box) }
    func updateNSView(_ view: NSView, context: Context) {}
    final class Capture: NSView {
        let box: WindowBox
        init(box: WindowBox) { self.box = box; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); box.window = window }
    }
}
