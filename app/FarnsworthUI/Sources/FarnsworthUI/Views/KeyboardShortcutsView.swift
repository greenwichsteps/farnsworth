import SwiftUI

/// Help > Keyboard Shortcuts, and `?` in the Gmail preset (GRE-404). Bare keys cannot appear in the
/// menus (they would fire while typing; see the design doc), so this is where they are listed. Built
/// from `GmailKeymap.helpRows`, the table the router matches against, so the two cannot disagree. Menu
/// shortcuts are not repeated here: the menus show them, and a second list would drift.
public struct KeyboardShortcutsView: View {
    public static let windowID = "keyboard-shortcuts"
    @AppStorage(KeyboardPreset.storageKey) private var preset = KeyboardPreset.defaultValue

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(preset == .gmail
                 ? "Gmail shortcuts are on."
                 : "Gmail shortcuts are off. Turn them on in Settings > General > Keyboard shortcuts.")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                ForEach(GmailKeymap.helpRows, id: \.self) { row in
                    GridRow {
                        Text(row.keys).font(.body.monospaced()).bold()
                        Text(row.action.title)
                    }
                }
            }
            Text("Single keys work while the message list or an email has focus. Every other shortcut is shown next to its menu item.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 380, alignment: .leading)
    }
}
