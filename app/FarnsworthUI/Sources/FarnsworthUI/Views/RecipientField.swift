import SwiftUI
import AppKit

/// A To, Cc or Bcc field with the app's own suggestion list under it (GRE-532). The platform's list
/// (`textInputSuggestions`) sets its own width, so long addresses ran past its edge (founder,
/// 2026-09-30); this one is as wide as its longest row. The list is a borderless child panel that
/// never becomes key, so typing stays in the field; the keys are `SuggestionNavigation`'s.
struct RecipientField: View {
    @Environment(\.palette) private var palette
    /// Read here and handed to the list: the panel's hosting view does not inherit the window's environment.
    @Environment(\.contactPhotos) private var photos
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    let disabled: Bool
    /// What VoiceOver calls the field ("To", "Cc", "Bcc"): the row's visible label is a separate
    /// element, so without this it read "edit text, blank" (VoiceOver pass, 2026-11-11).
    var label: String = ""
    /// The suggestions for a field holding the given text (`ComposeModel.suggestions(for:)`).
    let suggestions: (String) -> [RecipientSuggestion]

    @State private var nav = SuggestionNavigation()
    @State private var anchor = AnchorBox()
    @State private var panel = SuggestionPanel()

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .font(DSFont.sans(FontSize.sm))
            .foregroundStyle(palette.text.color)
            .accessibilityLabel(label)
            .disabled(disabled)
            .focused(focus)
            .background(AnchorReader(box: anchor))
            .onChange(of: text) { _, new in refresh(new) }
            .onChange(of: focus.wrappedValue) { _, focused in
                if focused { refresh(text) } else { nav.close(); present() }
            }
            .onKeyPress(.downArrow) { nav.move(1) ? handled() : .ignored }
            .onKeyPress(.upArrow) { nav.move(-1) ? handled() : .ignored }
            .onKeyPress(.return) { take(nav.accept()) }
            // Shift-Tab moves focus back, as in any field; it never takes a suggestion (chain review).
            .onKeyPress(keys: [.tab]) { press in press.modifiers.contains(.shift) ? .ignored : take(nav.accept()) }
            .onKeyPress(.escape) { nav.dismiss(at: text) ? handled() : .ignored }
            .onDisappear { panel.hide() }
    }

    private func refresh(_ value: String) {
        guard focus.wrappedValue else { return }
        nav.update(suggestions(value), for: value)
        present()
    }

    private func handled() -> KeyPress.Result { present(); return .handled }

    private func take(_ completion: String?) -> KeyPress.Result {
        guard let completion else { return .ignored }
        text = completion
        present()
        return .handled
    }

    private func present() {
        guard nav.isShowing, let view = anchor.view else { panel.hide(); return }
        let list = SuggestionList(items: nav.items, highlighted: nav.highlighted, palette: palette, photos: photos) { index in
            if let completion = nav.choose(index) { text = completion }
            present()
        }
        panel.show(AnyView(list), below: view)
    }
}

/// The rows, each as wide as its name and address: nothing is cut short.
struct SuggestionList: View {
    let items: [RecipientSuggestion]
    let highlighted: Int?
    let palette: Palette
    /// Passed in, not read from the environment: see `RecipientField.photos`.
    var photos: ContactPhotos? = nil
    let choose: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, s in
                HStack(spacing: Space.s2) {
                    SenderAvatar(name: s.title, address: s.address, size: 16)
                        .environment(\.contactPhotos, photos)
                    Text(s.title).foregroundStyle(index == highlighted ? palette.onAccent.color : palette.text.color)
                    if let detail = s.detail {
                        Text(detail).foregroundStyle(index == highlighted ? palette.onAccent.color : palette.textMuted.color)
                    }
                }
                .font(DSFont.sans(FontSize.sm))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Space.s3)
                .padding(.vertical, Space.s1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(index == highlighted ? palette.accent.color : Color.clear)
                .contentShape(Rectangle())
                .onTapGesture { choose(index) }
            }
        }
        .padding(.vertical, Space.s1)
        .fixedSize()
        .background(palette.surface.color)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.border.color, lineWidth: 0.5))
    }
}

/// Where the field is on screen, read from an empty AppKit view behind it.
@MainActor final class AnchorBox { weak var view: NSView? }

struct AnchorReader: NSViewRepresentable {
    let box: AnchorBox
    func makeNSView(context: Context) -> NSView { let v = NSView(); box.view = v; return v }
    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}

/// The list's window: borderless, never key or main, a child of the compose window so it moves with it.
@MainActor final class SuggestionPanel {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private var panel: Panel?
    private var host: NSHostingView<AnyView>?

    func show(_ content: AnyView, below anchor: NSView) {
        guard let parent = anchor.window else { hide(); return }
        let panel = self.panel ?? {
            let p = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isReleasedWhenClosed = false
            p.becomesKeyOnlyIfNeeded = true
            self.panel = p
            return p
        }()
        let host = self.host ?? NSHostingView(rootView: content)
        host.rootView = content
        self.host = host
        if panel.contentView !== host { panel.contentView = host }
        let field = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let fitting = host.fittingSize
        // As wide as its longest row, and kept on the screen: moved left before it is ever cut.
        let screen = (parent.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        let width = min(max(fitting.width, field.width), screen.width)
        let x = min(field.minX - Space.s3, screen.maxX - width)
        panel.setFrame(NSRect(x: max(x, screen.minX), y: field.minY - fitting.height - 4, width: width, height: fitting.height),
                       display: true)
        if panel.parent !== parent { parent.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}
