import SwiftUI
import MailStore

/// The Add Account sheet, in the welcome screen's steps (founder, 2026-12-11, "Two steps, like welcome"; where it is
/// lives in `AccountsSettingsModel.addStep`): the two ways side by side, that way's services (with the client fields
/// for a personal project), the wait for Google, then Account Added. Before, it was one form whose way to a personal
/// project was a wrapped link between the services and the buttons that said nothing of why, and it closed on
/// Continue to Google, so an account Google turned away left nothing on screen.
struct AddAccountSheet: View {
    @Bindable var model: AccountsSettingsModel
    let mac: MacContactsSetting
    /// What the relay said about selling the subscription, and this Mac's subscription: the paid card and the
    /// refusal follow them, as on the welcome screen.
    let offer: SubscriptionOffer
    let state: SubscriptionState
    /// Asks the relay again while it has never answered, while the two ways show (`refreshUntilAnswered`).
    var keepAsking: () async -> Void = {}
    /// Opens "Google says Access blocked?" from the start, for a picture of it (`SigningInView`'s `revealed`).
    var revealsRefusal = false

    static let title = "Add a Google Account"
    /// The two cards need the welcome screen's 560; the steps after them are as wide as Account Added.
    static let choiceWidth: CGFloat = 600
    static let stepWidth: CGFloat = AccountSetupSheet.width

    var body: some View {
        if let setup = model.setup {
            AccountSetupSheet(model: setup, onConfirm: { Task { await model.finishSetup() } }, onCancel: nil)
        } else {
            switch model.addStep {
            case .choice?: choice
            case .signIn(let way)?: signIn(way)
            case .waiting?: waiting
            case nil: EmptyView()
            }
        }
    }

    private var choice: some View {
        VStack(alignment: .leading, spacing: Space.s4) {
            VStack(alignment: .leading, spacing: Space.s2) {
                titleText
                Text(SignInWayView.title)
                    .font(DSFont.sans(FontSize.base, weight: .medium))
                Text(SignInWayView.subtitle)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SignInWayCards(offer: offer, state: state) { model.chooseAddWay($0) }
            HStack {
                Spacer()
                Button("Cancel") { model.dismissAdd() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Space.s5)
        .frame(width: Self.choiceWidth)
        .task { await keepAsking() }
    }

    private func signIn(_ way: SignInWay) -> some View {
        VStack(alignment: .leading, spacing: Space.s4) {
            VStack(alignment: .leading, spacing: Space.s2) {
                titleText
                Text("Choose what Farnsworth can use.")
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(.secondary)
            }
            ServiceChoicesView(services: $model.addServices, mac: mac, settingsStyle: true)
            if way == .own {
                OwnClientStepView(step: model.addClientStep, showsBuiltInLink: false)
            }
            Text(ServiceCopy.gmailBoxes)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.addCanGoBack {
                    Button("Back") { model.addGoBack() }
                }
                Spacer()
                Button("Cancel") { model.dismissAdd() }
                    .keyboardShortcut(.cancelAction)
                Button("Continue to Google") { Task { await model.continueAdd() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.addClientStep.isReady)
            }
        }
        .padding(Space.s5)
        .frame(width: Self.stepWidth)
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: Space.s4) {
            titleText
            SigningInContent(showsRefusal: model.addShowsRefusal(offered: offer == .onSale), revealed: revealsRefusal,
                             runItYourself: { model.addRunItYourselfInstead() }, onCancel: nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Space.s3)
            // The row step 2 has: Back stops the wait and returns to the services (to try again, say after closing
            // Google's tab); Cancel stops it and closes the sheet.
            HStack {
                Button("Back") { model.cancelAdd() }
                Spacer()
                Button("Cancel") { model.dismissAdd() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Space.s5)
        .frame(width: Self.stepWidth)
    }

    private var titleText: some View {
        Text(Self.title).font(DSFont.sans(FontSize.lg, weight: .semibold))
    }
}
