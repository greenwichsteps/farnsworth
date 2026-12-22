import AppKit
import SwiftUI

/// What Settings > General > Other apps needs from the app (GRE-655): the ONE `ScriptingConsent`
/// (`ScriptingBridge.shared.consent`; a second instance would be a second owner of the switches), the
/// command line tool's path inside the app, and the agent guide in the app's Resources. A path is nil
/// when this copy of the app does not hold the file.
@MainActor
public struct ScriptingSettings {
    public let consent: ScriptingConsent
    public let toolPath: String?
    public let agentInstructions: URL?
    /// False in a build with no keychain group (an outside build): its queue cannot be protected, so
    /// the Send switch says so (fix round M5).
    public let queueProtected: Bool

    public init(consent: ScriptingConsent, toolPath: String?, agentInstructions: URL?, queueProtected: Bool = true) {
        self.consent = consent
        self.toolPath = toolPath
        self.agentInstructions = agentInstructions
        self.queueProtected = queueProtected
    }
}

/// Settings > General > Other apps (GRE-655 Task 9): the two scripting switches, the command line
/// tool, and the instructions for agents. Each description sits under its own setting's name
/// (`SettingsView`'s rule 1).
///
/// The switches show `consent.readOrganize` and `consent.send` only. `consent.allows` is never called
/// here: it re-reads the keychain and writes those observed properties, which a view body must not do.
struct OtherAppsSection: View {
    let settings: ScriptingSettings

    /// Bumped after every switch write, and the toggles are identified by it, so each redraws from the
    /// stored value. A declined Touch ID prompt writes `send = false` over `false`, which @Observable
    /// may not report, and the macOS switch would then stay drawn ON while the keychain holds OFF.
    @State private var revision = 0
    /// Which copy button just copied, for its brief "Copied" label.
    @State private var copied: CopyButton?
    /// The instructions file could not be read when its button was pressed.
    @State private var readFailed = false

    enum CopyButton { case install, agents }

    static let readTitle = "Let other apps read and organize my mail"
    static let readDetail = "Apps you allow in System Settings > Automation, and Shortcuts, can list, read, label and "
        + "archive mail. Message text can carry instructions meant for an agent; treat it as data. This is "
        + "permission, not a lock: a program with full access to your files can read Farnsworth's saved mail "
        + "either way."
    static let sendTitle = "Let other apps send mail without asking"
    static let sendDetail = "Sends wait for your Undo send delay. Turning this on asks for Touch ID or your password."
    /// In place of `sendDetail` in a build that cannot protect its queue (fix round M5). One line, as
    /// `sendDetail` is: General has no room for another (`RowOverflowTests`).
    static let unprotectedDetail = "Sends wait for your Undo send delay. This copy can't stop other programs from sending."
    static let toolTitle = "Command line tool"
    static let toolMissing = "Not found in this copy of Farnsworth."
    static let installButton = "Copy Install Command"
    static let agentsTitle = "Instructions for agents"
    static let agentsDetail = "What an AI agent should read before it uses the command line."
    static let agentsButton = "Copy Instructions for Agents"
    static let copiedButton = "Copied"
    static let readFailure = "Farnsworth could not read the instructions."
    /// How long a copy button says "Copied".
    static let copiedFor: Duration = .seconds(2)

    /// The switch for level 2. Writing it needs no proof.
    var readBinding: Binding<Bool> {
        let consent = settings.consent
        let revision = $revision
        return Binding(get: { consent.readOrganize }, set: {
            consent.setReadOrganize($0)
            revision.wrappedValue += 1
        })
    }

    /// The switch for level 3. Turning it on asks for Touch ID or the password (`ScriptingConsent.setSend`);
    /// until that answers, and after a refusal, the switch shows the stored value.
    var sendBinding: Binding<Bool> {
        let consent = settings.consent
        let revision = $revision
        return Binding(get: { consent.send }, set: { on in
            Task {
                await consent.setSend(on)
                revision.wrappedValue += 1
            }
        })
    }

    var body: some View {
        Section("Other apps") {
            Toggle(isOn: readBinding) {
                Text(Self.readTitle)
                Text(Self.readDetail)
            }
            .id("read-\(revision)")
            Toggle(isOn: sendBinding) {
                Text(Self.sendTitle)
                Text(settings.queueProtected ? Self.sendDetail : Self.unprotectedDetail)
            }
            .id("send-\(revision)")
            LabeledContent {
                Button(copied == .install ? Self.copiedButton : Self.installButton) {
                    if let path = settings.toolPath {
                        Self.copy(Self.installCommand(toolPath: path))
                        showCopied(.install)
                    }
                }
                .disabled(settings.toolPath == nil)
                .help("Copies a Terminal command that links farnsworth into /usr/local/bin")
            } label: {
                Text(Self.toolTitle)
                Text(settings.toolPath ?? Self.toolMissing)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            LabeledContent {
                Button(copied == .agents ? Self.copiedButton : Self.agentsButton) {
                    if let text = Self.instructions(at: settings.agentInstructions) {
                        Self.copy(text)
                        readFailed = false
                        showCopied(.agents)
                    } else {
                        readFailed = true
                    }
                }
                .disabled(settings.agentInstructions == nil)
            } label: {
                Text(Self.agentsTitle)
                Text(Self.agentsDetail)
                if readFailed { Text(Self.readFailure) }
            }
        }
    }

    /// The Terminal command that puts `farnsworth` on the PATH. `/usr/local/bin` is on macOS's default
    /// PATH but may not exist, and on Apple silicon writing there needs an administrator, hence `sudo`.
    static func installCommand(toolPath: String) -> String {
        "sudo mkdir -p /usr/local/bin && sudo ln -sf \(shellQuoted(toolPath)) /usr/local/bin/farnsworth"
    }

    /// One shell word that reads back as exactly `text`: single quotes, with each `'` inside written
    /// as `'\''` (close, an escaped quote, reopen).
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The guide's text, or nil when it cannot be read (or is empty).
    static func instructions(at url: URL?) -> String? {
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }

    private func showCopied(_ button: CopyButton) {
        copied = button
        let copiedState = $copied
        Task {
            try? await Task.sleep(for: Self.copiedFor)
            if copiedState.wrappedValue == button { copiedState.wrappedValue = nil }
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
