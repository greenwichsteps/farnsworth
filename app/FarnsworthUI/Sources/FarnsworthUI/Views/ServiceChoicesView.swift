import SwiftUI
import MailStore

/// The services an account connects (GRE-383): at sign-in and before Add Account. Settings > Accounts
/// lays the same rows out in its own grouped form, with the wording from `ServiceCopy`. Gmail and Gmail
/// Settings are required and have no switch.
struct ServiceChoicesView: View {
    @Environment(\.palette) private var palette
    @Binding var services: Set<GoogleService>
    let mac: MacContactsSetting
    /// A line under a service, e.g. "Google did not grant access."
    var notes: [GoogleService: String] = [:]
    /// Services waiting on Google's page (Settings' Connect): shown on and disabled until it answers.
    var pending: Set<GoogleService> = []
    /// Settings' own type (the system font, as General and Vacation use) instead of the sign-in
    /// screen's design-system type, so the Accounts tab matches the other tabs (founder, 2026-11-04).
    var settingsStyle = false

    private var titleFont: Font { settingsStyle ? .body : DSFont.sans(FontSize.sm, weight: .medium) }
    private var detailFont: Font { settingsStyle ? .caption : DSFont.sans(FontSize.xs) }

    var body: some View {
        if settingsStyle { plain } else { grouped }
    }

    /// Settings > Accounts: plain rows in the system font, inside that tab's own grouped form.
    private var plain: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            ForEach(ServiceCopy.required, id: \.title) { required($0.title, $0.detail) }
            toggle(.contacts, ServiceCopy.title(.contacts), ServiceCopy.detail(.contacts))
            toggle(.calendar, ServiceCopy.title(.calendar), ServiceCopy.detail(.calendar))
            Divider()
            Toggle(isOn: Binding(get: { mac.isOn }, set: { on in Task { await mac.setOn(on) } })) {
                row(ServiceCopy.macContactsTitle, ServiceCopy.macContactsDetail, note: mac.note)
            }
            .toggleStyle(.switch)
        }
    }

    /// The sign-in screen (founder, 2026-11-09): the Google services in one rounded panel, an icon on a
    /// tinted tile for each row, dividers edge to edge; Contacts on this Mac in a panel of its own, since it
    /// is not a Google service.
    private var grouped: some View {
        VStack(spacing: Space.s4) {
            panel {
                ForEach(Array(ServiceCopy.required.enumerated()), id: \.offset) { i, r in
                    if i > 0 { divider }
                    tile(ServiceCopy.requiredIcons[i]) {
                        HStack(alignment: .center) {
                            row(r.title, r.detail, note: nil)
                            Text("Required").font(detailFont).foregroundStyle(palette.textMuted.color)
                        }
                    }
                }
                divider
                tile(ServiceCopy.icon(.contacts)) { toggle(.contacts, ServiceCopy.title(.contacts), ServiceCopy.detail(.contacts)) }
                divider
                tile(ServiceCopy.icon(.calendar)) { toggle(.calendar, ServiceCopy.title(.calendar), ServiceCopy.detail(.calendar)) }
            }
            panel {
                tile(ServiceCopy.macContactsIcon) {
                    Toggle(isOn: Binding(get: { mac.isOn }, set: { on in Task { await mac.setOn(on) } })) {
                        row(ServiceCopy.macContactsTitle, ServiceCopy.macContactsDetail, note: mac.note)
                    }
                    .toggleStyle(.switch)
                }
            }
        }
    }

    private var divider: some View { Rectangle().fill(palette.border.color).frame(height: 1) }

    private func panel<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0) { content() }
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface.color))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border.color, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func tile<C: View>(_ symbol: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: Space.s3) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.accent.color)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(palette.accentTint.color))
                .accessibilityHidden(true)
            content()
        }
        .padding(.horizontal, Space.s3)
        .padding(.vertical, 10)
    }

    private func required(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            row(title, detail, note: nil)
            Spacer()
            Text("Required").font(detailFont).foregroundStyle(palette.textMuted.color)
        }
    }

    private func toggle(_ s: GoogleService, _ title: String, _ detail: String) -> some View {
        Toggle(isOn: Binding(get: { services.contains(s) || pending.contains(s) },
                             set: { on in if on { services.insert(s) } else { services.remove(s) } })) {
            row(title, detail, note: notes[s])
        }
        .toggleStyle(.switch)
        .disabled(pending.contains(s))
    }

    private func row(_ title: String, _ detail: String, note: String?) -> some View {
        // Full width, so a switch beside it lands on the trailing edge, under the "Required" column.
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(titleFont).foregroundStyle(palette.text.color)
            // Wrap rather than truncate: a note can run longer than the row (founder, 2026-11-04).
            Text(detail).font(detailFont).foregroundStyle(palette.textMuted.color)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                Text(note).font(detailFont).foregroundStyle(palette.textMuted.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What each service row says, wherever it is drawn: the sign-in screen, the Add Account sheet,
/// Settings > Accounts and (for Contacts on this Mac) Settings > General.
enum ServiceCopy {
    static let required: [(title: String, detail: String)] = [
        ("Gmail", "Send, receive and manage email."),
        ("Gmail Settings", "Filters and vacation replies."),
    ]
    /// Said before every trip to Google that can show permission boxes. They start unticked, and Google
    /// comes back all the same when some are left so (review 2026-12-18, accounts #1). "If", because
    /// Google shows no boxes to someone who already granted them.
    static let gmailBoxes = "If Google shows boxes to tick, tick every one for Gmail. Farnsworth can't open your mail without them."
    static func title(_ s: GoogleService) -> String {
        switch s {
        case .contacts: "Google Contacts"
        case .calendar: "Google Calendar"
        }
    }
    static func detail(_ s: GoogleService) -> String {
        switch s {
        case .contacts: "Photos and address suggestions."
        case .calendar: "Answer invitations in your mail."
        }
    }
    /// SF Symbols for the sign-in screen's rows, not Google's product logos (Google restricts their use).
    static let requiredIcons = ["envelope", "gearshape"]
    static func icon(_ s: GoogleService) -> String {
        switch s {
        case .contacts: "person.crop.circle"
        case .calendar: "calendar"
        }
    }
    static let macContactsIcon = "person.2"
    static let macContactsTitle = "Contacts on this Mac"
    static let macContactsDetail = "Names and photos from the Contacts app."
}
