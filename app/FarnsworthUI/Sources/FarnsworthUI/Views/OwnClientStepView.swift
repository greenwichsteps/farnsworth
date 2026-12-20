import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The client step (`app/own-client-design.md`): the user's own Google client, by the file Google
/// Cloud downloads (dropped or chosen) or by its two values pasted. In a build with a client of ours it
/// sits behind a link; in one without, it is always shown.
struct OwnClientStepView: View {
    @Bindable var step: OwnClientStepModel
    /// "Sign in through Farnsworth instead" inside the step. Off on the welcome screen's free way, where Back
    /// returns to the choice.
    var showsBuiltInLink = true
    @Environment(\.palette) private var palette

    var body: some View {
        if step.isOn {
            fields
        } else {
            Button("Sign in through your personal Google Cloud project…") { step.isOn = true }
                .buttonStyle(.link)
                .font(DSFont.sans(FontSize.sm))
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: Space.s2) {
            Text("Your personal Google Cloud project")
                .font(DSFont.sans(FontSize.sm, weight: .semibold))
                .foregroundStyle(palette.text.color)
            Text(Self.explanation)
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(palette.textMuted.color)
                .fixedSize(horizontal: false, vertical: true)
            Link(Self.setupGuideTitle, destination: Self.setupGuideURL)
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(palette.accent.color)
            HStack {
                Button("Choose Client File…") { chooseFile() }
                Spacer()
                if step.canUseBuiltIn && showsBuiltInLink {
                    Button("Sign in through Farnsworth instead") { step.reset() }
                        .buttonStyle(.link)
                        .font(DSFont.sans(FontSize.xs))
                }
            }
            TextField("Client ID", text: $step.clientID)
                .textFieldStyle(.roundedBorder)
            SecureField("Client secret", text: $step.clientSecret)
                .textFieldStyle(.roundedBorder)
            if let problem = step.problem {
                Text(problem)
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in step.load(fileAt: url) }
            }
            return true
        }
    }

    static let explanation = "Drop the JSON file you downloaded for your project's client, or paste its client ID and secret. The project must be in Personal mode and made by the account you sign in."

    /// Where the project and its client file come from: the site's guide (`app/own-client-setup.md`, published
    /// at /setup), in the site's own words for the link (founder, 2026-12-11: the step asked for a file and never
    /// said where one comes from).
    static let setupGuideTitle = "How to set it up"
    static let setupGuideURL = URL(string: "https://farnsworthsteps.com/setup/")!

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        step.load(fileAt: url)
    }
}
