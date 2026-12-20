import SwiftUI
import MailStore

/// Settings > Accounts > Vacation (founder, 2026-12-01, after another Mac mail app; a top-level tab until then).
/// Gmail's auto-responder for ONE account, the one selected in the Accounts list (GRE-207 / GRE-184).
///
/// Every affordance here is shaped by one fact: `updateVacation` is a full PUT. The form cannot save
/// until the load lands, cannot save what it has not changed, and cannot save a responder that is on
/// with nothing to send. `VacationModel` owns all three and is tested; this is the placement.
///
/// Moving to another account throws unsaved edits away, so `AccountsSettingsPane` asks first
/// (`UnsavedChangesPrompt`) before its list selection moves; this view only follows it.
struct VacationEditor: View {
    /// Nil until the account is signed in, because the responder lives on Gmail and not in the store.
    let vacation: (any VacationResponding)?
    /// Owned by `SettingsView`, not by this view, so a trip to another tab keeps unsaved edits.
    ///
    /// `@Bindable` rather than a plain `let` because the form still writes through `$model.draft`.
    @Bindable var model: VacationModel
    /// Who is signed in. Nil until the mailbox window has opened it.
    let store: MailStore?
    /// The account selected in the Accounts list.
    let accountId: String

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let vacation {
                    content(vacation)
                } else {
                    Text("Sign in to manage your vacation responder.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            // Restoring this after it was lost in a rewrite left the pane reading "Reading your
            // responder from Gmail…" for ever, because nothing ever started the read (founder,
            // 2026-09-23). `loadIfNeeded`, not `load`, when the account is unchanged: this fires on
            // every return to the tab and must not refetch over unsaved edits.
            .task(id: accountId) {
                guard let vacation else { return }
                if let accounts = try? await store?.accounts() { model.adopt(accounts: accounts) }
                if model.accountId != accountId {
                    await model.selectAccount(accountId, from: vacation)
                } else {
                    await model.loadIfNeeded(from: vacation)
                }
            }

            // The footer sits OUTSIDE the Form on purpose. Inside it, a `Section` wraps its row in the
            // grouped style's filled capsule, which put a grey pill behind the Save button
            // (founder, 2026-09-23). A form's action row is chrome, not one of its fields.
            if vacation != nil, model.accountId == accountId, case .ready = model.phase {
                Divider()
                footer
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: Space.s2) {
            // Said out loud rather than left as a disabled button, which explains nothing. Nil while
            // there is simply nothing to save: "make a change first" is not news.
            switch model.footerNote {
            case .blocked(let blocker):
                Text(blocker).foregroundStyle(.secondary)
            case .failed(let error):
                Text(error).foregroundStyle(.red)
            case .unsaved:
                // Said rather than implied. This form does not autosave (see the Save button below),
                // so the one thing it owes the user is never letting them believe it did.
                Label("Unsaved changes", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            case .saved:
                Label("Saved", systemImage: "checkmark").foregroundStyle(.secondary)
            case nil:
                EmptyView()
            }
            Spacer()
            if model.isSaving { ProgressView().controlSize(.small) }
            // "Save Changes", Gmail's own wording for this form.
            //
            // Kept as an explicit save rather than applying each toggle as it is flipped, and that is a
            // judgement worth recording because it is unusual for a Settings pane. `updateVacation` is a
            // full PUT to the live account, so autosaving would write the whole responder on every
            // keystroke in the message; and an accidental flip of "Vacation responder on" would start
            // replying to real mail with no confirmation. Gmail's own UI has Save Changes for the same
            // reason. The rest of this Settings window stays autosaving, because nothing else in it
            // leaves the machine.
            Button("Save Changes") { Task { await model.save(to: vacation!) } }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
        }
        .padding(.horizontal, Space.s4)
        .padding(.vertical, Space.s3)
    }

    @ViewBuilder
    private func content(_ vacation: any VacationResponding) -> some View {
        switch model.phase {
        case .loading:
            HStack(spacing: Space.s2) {
                ProgressView().controlSize(.small)
                Text("Reading your responder from Gmail…").foregroundStyle(.secondary)
            }
        case .failed(let why):
            Section {
                LabeledContent {
                    EmptyView()
                } label: {
                    Text("Couldn't read your vacation responder.")
                    Text(why)
                }
                Button("Try Again") { Task { await model.load(from: vacation) } }
            }
        case .ready:
            editor
        }
    }

    @ViewBuilder
    private var editor: some View {
        // Gmail's order (founder, 2026-09-23): on or off, then the dates, the subject, the message, and
        // the two restrictions. A switch with Gmail's explanation under it since 2026-12-01 (founder:
        // every description sits under its own setting); it
        // was an off/on radio pair with the explanation in a row of its own. Turning it on still sends
        // nothing until Save Changes.
        Section {
            Toggle(isOn: $model.draft.enabled) {
                Text("Vacation responder")
                // Gmail's own explanation: what "on" does, and whether it replies to the same person
                // over and over.
                Text("Sends an automated reply to incoming messages. If a contact sends you several "
                     + "messages, this automated reply will be sent at most once every 4 days.")
            }
        }
        // Turning it ON gives the schedule a start, so the date shown is the date that will be saved
        // rather than a placeholder standing in for nil.
        .onChange(of: model.draft.enabled) { _, on in
            if on, model.draft.start == nil {
                model.draft.setFirstDay(Date())
            }
        }

        Section {
            DateField(label: "First day", date: firstDay)
            Toggle("Last day", isOn: hasLastDay)
            if model.draft.end != nil {
                DateField(label: "Last day", date: lastDay)
            }
        }

        Section {
            TextField("Subject", text: $model.draft.subject)
            message
        }

        Section {
            Toggle("Only send a response to people in my contacts", isOn: $model.draft.restrictToContacts)
            Toggle("Only send a response to people in my organization", isOn: $model.draft.restrictToDomain)
        }
        // ONE place clears the confirmation, keyed on the whole draft, so a new field added to the form
        // cannot forget to do it.
        .onChange(of: model.draft) { _, _ in model.edited() }
    }

    /// The message box, or the notice that we will not touch it.
    @ViewBuilder
    private var message: some View {
        if model.canEditMessage {
            TextEditor(text: $model.draft.body)
                .font(.body)
                .frame(minHeight: 120)
                .accessibilityLabel("Message")
        } else {
            // The same bargain a draft carrying attachments strikes in compose (GRE-296): we cannot
            // round-trip it, so we keep it rather than replace it with what we can show. Everything
            // else on this pane stays editable, including the switch that turns it off.
            LabeledContent {
                EmptyView()
            } label: {
                Text("Message")
                Text("Written in Gmail with formatting Farnsworth cannot edit yet, so it is left exactly as it is. "
                     + "Every other setting here still applies.")
            }
        }
    }

    /// Gmail's "Last day" is OPTIONAL and has its own checkbox; the first day is not. Modelled that way
    /// rather than as one "between two dates" switch, which forced an end date on someone who only
    /// wanted a start (founder, 2026-09-23).
    private var hasLastDay: Binding<Bool> {
        Binding(get: { model.draft.end != nil },
                set: { on in
                    model.draft.setLastDay(on ? model.draft.suggestedLastDay() : nil)
                })
    }

    /// A `DatePicker` needs a non-optional date. Both pickers speak DAYS; `VacationAutoReply` turns a day
    /// into the instant Gmail wants, and leaves an instant alone when its day was not changed.
    private var firstDay: Binding<Date> {
        Binding(get: { model.draft.firstDay() ?? Date() }, set: { model.draft.setFirstDay($0) })
    }

    /// Writing through never clears: `hasLastDay` owns whether the end date exists at all.
    private var lastDay: Binding<Date> {
        Binding(get: { model.draft.lastDay() ?? Date() }, set: { model.draft.setLastDay($0) })
    }
}

/// A date control that reads as a POPUP BUTTON (founder, 2026-09-23).
///
/// macOS defaults `DatePicker` to `.stepperField`, which asks the user to nudge one component at a
/// time; nobody sets a vacation end date that way. `.field` removes the stepper but leaves a bare text
/// field with a chevron bolted beside it, which is what the first cut shipped and what the founder
/// flagged as still looking off.
///
/// This is the shape the rest of the platform uses for "pick a value": one bordered control showing
/// the current value with the chevron INSIDE it, opening the calendar that actually sets it.
private struct DateField: View {
    let label: String
    @Binding var date: Date
    @State private var showingCalendar = false

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        // Locale-derived, never a literal pattern: `RelativeDate` learned that the hard way (GRE-475).
        f.setLocalizedDateFormatFromTemplate("MMMMdyyyy")
        return f
    }()

    var body: some View {
        LabeledContent(label) {
            Button { showingCalendar.toggle() } label: {
                HStack(spacing: Space.s2) {
                    Text(Self.formatter.string(from: date))
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("\(label): \(Self.formatter.string(from: date))")
            .popover(isPresented: $showingCalendar, arrowEdge: .bottom) {
                DatePicker("", selection: $date, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .padding(Space.s3)
            }
        }
    }
}
