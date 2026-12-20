import SwiftUI
import MailStore

/// Settings > Signatures (GRE-508).
///
/// Two things, and the split between them is the architecture showing through. **Gmail's signatures
/// are read-only here**, because the API only exposes the one set as the default for new mail and
/// offers no way to write it; the pane says so and says where it CAN be changed, rather than
/// presenting an editor that would silently fail. **When a signature is used** is ours, because it is
/// presentation state and Gmail has no opinion on it. That rule lives in Settings > Composing since
/// 2026-12-01; this tab lists the signatures.
///
/// Signatures kept only on this Mac are not built: they need an A-001 ruling, since
/// extra signatures cannot live in Gmail's data model. The section is deliberately absent rather than
/// present-and-empty, because an empty list invites the question of how to fill it.
struct SignatureSettingsPane: View {
    let sendAs: any SendAsListing
    /// Where the account list comes from (GRE-512: `SendAsListing` is per account). Nil until the
    /// mailbox window has opened the store, and the pane reads as signed out until then.
    let store: MailStore?

    /// One account at a time, chosen on the left as in Labels and Filters (founder, 2026-12-01: one
    /// way to pick an account across Settings). Was one stacked section per account.
    @State private var accounts: [Account] = []
    @State private var selection: String?
    /// The chosen account's addresses, read fresh from Gmail; nil while reading.
    @State private var identities: [SendAsIdentity]?
    /// Gmail refused the read (2026-11-10 product review: during a first sync it did, and the pane
    /// said "Sign in" to a signed-in account). Try Again reads again.
    @State private var failed = false
    @State private var attempt = 0
    /// Bumped on each checkbox write so the rows re-read `SignatureUse.forAddress`.
    @State private var useEdits = 0

    static var height: CGFloat { AccountsSettingsPane.height }

    /// `accounts` and `identities` are for a headless render, which cannot wait for Gmail's answer.
    init(sendAs: any SendAsListing, store: MailStore?, accounts: [Account] = [], identities: [SendAsIdentity]? = nil) {
        self.sendAs = sendAs
        self.store = store
        _accounts = State(initialValue: accounts)
        _selection = State(initialValue: accounts.first?.id)
        _identities = State(initialValue: identities)
    }

    /// What the pane says with nothing to list: a failed read is never "sign in".
    static func emptyText(failed: Bool) -> String {
        failed ? "Couldn't read your signatures from Gmail." : "Sign in to see the signatures Gmail holds for your addresses."
    }

    var body: some View {
        SettingsAccountColumns(accounts: accounts, selection: $selection) { detail }
            .task(id: store == nil) {
                guard let store else { return }
                accounts = (try? await store.accounts()) ?? []
                if selection == nil || !accounts.contains(where: { $0.id == selection }) {
                    selection = accounts.first?.id
                }
            }
            // Fresh, not the session cache: this pane exists to show what Gmail has now.
            .task(id: "\(selection ?? "") \(attempt)") {
                guard let selection, store != nil else { return }
                identities = nil
                failed = false
                do { identities = try await sendAs.freshAddresses(accountId: selection) }
                catch { failed = true; identities = [] }
            }
    }

    private var detail: some View {
        Form {
            if selection == nil {
                Text(Self.emptyText(failed: false)).foregroundStyle(.secondary)
            } else if failed {
                LabeledContent {
                    Button("Try Again") { attempt += 1 }
                } label: {
                    Text(Self.emptyText(failed: true))
                }
            } else if let identities {
                Section {
                    // By position, not by address: within one account two aliases can still share an
                    // address in theory, and position is what distinguishes them either way.
                    ForEach(Array(identities.enumerated()), id: \.offset) { _, identity in
                        LabeledContent {
                            // When this address signs (founder, 2026-12-01). A
                            // forward counts as a reply. Off for an address with no signature to add.
                            HStack(spacing: Space.s3) {
                                Toggle("New messages", isOn: use(identity.email, \.newMessages))
                                Toggle("Replies", isOn: use(identity.email, \.replies))
                            }
                            .toggleStyle(.checkbox)
                            .disabled(SignatureChoice.previewText(identity.signatureHTML) == nil)
                        } label: {
                            // One line: wrapped, macOS hyphenated an address into one that does not exist.
                            Text(identity.email)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            // At most three lines, so one long signature cannot push the list down.
                            Text(SignatureChoice.previewText(identity.signatureHTML)
                                 ?? "No signature set in Gmail for this address.")
                                .lineLimit(3)
                        }
                    }
                }
                Section {
                    // Said plainly rather than shown as a disabled text box: Gmail's API has no write for
                    // signatures, so an editor here could only ever pretend.
                    LabeledContent {
                        Button("Open Gmail Settings") { openGmailSettings() }
                    } label: {
                        Text("Edit signatures")
                        Text("Gmail keeps these, and shares only the one set as the default for new mail. Change them in Gmail.")
                    }
                }
            } else {
                HStack(spacing: Space.s2) {
                    ProgressView().controlSize(.small)
                    Text("Reading your signatures from Gmail…").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// One of an address's two checkboxes, written through to its own `SignatureUse`.
    private func use(_ email: String, _ part: KeyPath<SignatureUse, Bool>) -> Binding<Bool> {
        Binding(get: { _ = useEdits; return SignatureUse.forAddress(email)[keyPath: part] },
                set: { on in
                    let now = SignatureUse.forAddress(email)
                    let next = part == \SignatureUse.newMessages
                        ? SignatureUse(newMessages: on, replies: now.replies)
                        : SignatureUse(newMessages: now.newMessages, replies: on)
                    SignatureUse.set(next, for: email)
                    useEdits += 1
                })
    }

    /// Gmail's General settings, where signatures are edited, for the chosen account.
    private func openGmailSettings() {
        let email = accounts.first(where: { $0.id == selection })?.email ?? ""
        var components = URLComponents(string: "https://mail.google.com/mail/u/")!
        if !email.isEmpty { components.queryItems = [URLQueryItem(name: "authuser", value: email)] }
        components.fragment = "settings/general"
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}
